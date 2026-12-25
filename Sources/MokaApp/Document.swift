import AppKit
import MokaCore
import MokaEditor

/// An open file in a worktree: owns its editor view.
@MainActor
final class Document {
    private(set) var path: String
    let language: Language
    let editor: CodeEditorView
    private(set) var isDirty = false
    var diskModificationDate: Date?
    /// What the file said when it was last read or written here, to tell another version from the same one with a new date.
    private var diskHash = 0
    /// Content at git HEAD (nil = untracked / not loaded yet). `headLoaded` distinguishes the two.
    var headContent: String?
    var headLoaded = false
    /// Blame, gutter changes, lint and analysis wait until the file is shown: each starts a program, and a project opens
    /// with all its tabs at once.
    var checksPending = true
    var lineChangesPending = false
    /// Set while the file is open for a code review: the merge base of the request and its content there, so the
    /// gutter shows what the request changed instead of what differs from HEAD.
    var reviewBaseSHA: String?
    var reviewBaseContent: String?
    var diagnostics: [Diagnostic] = []
    var lintDiagnostics: [Diagnostic] = []
    var serverDiagnostics: [Diagnostic] = []
    var analysisDiagnostics: [Diagnostic] = []
    var lspOpened = false
    var onDirtyChange: (() -> Void)?
    /// Set when an agent wrote the file over unsaved edits: the session's title (or "an agent"). The editor shows a bar.
    var diskConflict: String?
    /// The editor pane that shows `editor`; every other pane with this file has a view of its own on the same text.
    var homePane = 0
    var clones: [Int: CodeEditorView] = [:]
    var allEditors: [CodeEditorView] { [editor] + clones.sorted { $0.key < $1.key }.map(\.value) }
    func view(inPane pane: Int) -> CodeEditorView { clones[pane] ?? editor }
    func pane(of view: CodeEditorView) -> Int? { view === editor ? homePane : clones.first { $0.value === view }?.key }
    /// Editor | Split | Preview wrapper, created on first display of a Markdown file.
    private(set) var markdownView: MarkdownDocumentView?
    @MainActor func markdownContainer(onOpen: @escaping (String) -> Void) -> MarkdownDocumentView? {
        guard language == .markdown else { return nil }
        if markdownView == nil {
            let v = MarkdownDocumentView(editor: editor, path: path)
            v.onOpenLocalFile = onOpen
            markdownView = v
        }
        return markdownView
    }

    var name: String { (path as NSString).lastPathComponent }

    /// The text of a file with the date it had before it was read: written meanwhile, it counts as changed since.
    static func load(_ path: String) -> (text: String, date: Date?)? {
        let date = modificationDate(path)
        return read(path).map { ($0, date) }
    }

    init(path: String, text: String, date: Date?, settings: AppSettings) {
        self.path = path
        let lang = Language.detect(path: path)
        self.language = (text as NSString).length > 8_000_000 ? .plain : lang
        self.baseSettings = settings
        self.settings = EditorConfig.rules(forFile: path).applied(to: settings)
        self.editor = CodeEditorView(language: self.language, settings: self.settings)
        self.editor.text = text
        self.diskModificationDate = date
        self.diskHash = text.hashValue
    }

    var text: String { editor.text }

    /// Moka's, with what the project's `.editorconfig` says for this file over them.
    private(set) var settings: AppSettings
    private var baseSettings: AppSettings
    func apply(settings new: AppSettings) {
        baseSettings = new
        settings = EditorConfig.rules(forFile: path).applied(to: new)
        allEditors.forEach { $0.apply(settings: settings) }
    }

    /// The file has another name now: its edits, saved or not, and what can be undone stay.
    func moved(to new: String) {
        path = new
        apply(settings: baseSettings)
        headContent = nil; headLoaded = false
        checksPending = true
        markdownView = nil   // it looks for its images beside the file
    }

    /// While the text changes without the user being in it: the caret that moves with it does not bring the file to the front.
    private(set) var isCatchingUp = false
    func catchUp(_ change: () -> Void) {
        isCatchingUp = true
        change()
        isCatchingUp = false
    }

    /// The user chose not to save these edits. They are here until the file closes, or for longer when the app is not quit
    /// after all; the next edit counts again.
    var isGivenUp = false

    func markDirty() {
        isGivenUp = false
        guard !isDirty else { return }
        isDirty = true
        onDirtyChange?()
    }

    func save() throws {
        let caret = editor.selectedRange.location, tidy = EditorConfig.rules(forFile: path).saved(editor.text, caret: caret)
        if tidy.text != editor.text {
            change(to: tidy.text)
            editor.selectedRange = NSRange(location: tidy.caret, length: 0)
        }
        let text = editor.text
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        diskModificationDate = Document.modificationDate(path)
        diskHash = text.hashValue
        diskConflict = nil   // saving over an agent's write is keeping mine
        isDirty = false
        onDirtyChange?()
    }

    /// Reloads from disk if the file changed and the buffer has no unsaved edits. Returns true if reloaded.
    func reloadFromDiskIfClean() -> Bool {
        guard !isDirty, let date = Document.modificationDate(path), date != diskModificationDate,
              let text = Document.read(path) else { return false }
        diskModificationDate = date
        diskHash = text.hashValue
        if text != editor.text {
            let sel = editor.selectedRange
            let len = (text as NSString).length
            catchUp {
                editor.text = text
                editor.selectedRange = NSRange(location: min(sel.location, len), length: 0)
            }
            return true
        }
        return false
    }

    /// An agent wrote the file while the buffer has unsaved edits that differ from it. Returns true if so (the buffer
    /// is left alone; the date is not taken, so Keep mine or Reload decides).
    func noteAgentWriteIfDirty(by writer: String) -> Bool {
        guard isDirty, let date = Document.modificationDate(path), date != diskModificationDate,
              let disk = Document.read(path) else { return false }
        if disk == editor.text || disk.hashValue == diskHash { diskModificationDate = date; return false }
        diskConflict = writer
        return true
    }

    /// The version the edits were made on is back on disk (another branch was there for a while): nothing to choose any
    /// more. Returns true if so.
    func settleConflict() -> Bool {
        guard isDirty, diskConflict != nil, let date = Document.modificationDate(path), let disk = Document.read(path),
              disk == editor.text || disk.hashValue == diskHash else { return false }
        diskModificationDate = date
        diskConflict = nil
        return true
    }

    /// Makes the buffer read `new` with one edit over the part that differs, so undo and the caret go on as after typing.
    func change(to new: String) {
        let old = Array(editor.text.utf16), new = Array(new.utf16)
        var start = 0
        while start < min(old.count, new.count), old[start] == new[start] { start += 1 }
        if start > 0, UTF16.isLeadSurrogate(old[start - 1]) { start -= 1 }
        var end = 0
        while end < min(old.count, new.count) - start, old[old.count - 1 - end] == new[new.count - 1 - end] { end += 1 }
        if end > 0, UTF16.isTrailSurrogate(old[old.count - end]) { end -= 1 }
        let range = NSRange(location: start, length: old.count - end - start)
        guard range.length > 0 || new.count > old.count else { return }
        let piece = String(decoding: new[start..<(new.count - end)], as: UTF16.self)
        let caret = editor.selectedRange.location
        let moved = caret >= NSMaxRange(range) ? caret + new.count - old.count : min(caret, new.count - end)
        catchUp {
            editor.replaceText(in: range, with: piece)
            editor.selectedRange = NSRange(location: moved, length: 0)
        }
    }

    /// The file was just written with `text`: the buffer follows, with nothing left to save.
    func follow(_ text: String) {
        change(to: text)
        diskModificationDate = Document.modificationDate(path)
        diskHash = text.hashValue
        if isDirty { isDirty = false; onDirtyChange?() }
    }

    /// Keep mine: the disk version is acknowledged, so the next save writes the buffer and a later write is noticed.
    func keepMine() {
        if let disk = Document.load(path) { (diskModificationDate, diskHash) = (disk.date, disk.text.hashValue) }
        diskConflict = nil
    }

    /// Reload: the buffer takes the disk text, dropping the unsaved edits.
    func reloadFromDisk() {
        guard let (text, date) = Document.load(path) else { return }
        diskModificationDate = date
        diskHash = text.hashValue
        diskConflict = nil
        let sel = editor.selectedRange
        editor.text = text
        editor.selectedRange = NSRange(location: min(sel.location, (text as NSString).length), length: 0)
        if isDirty { isDirty = false; onDirtyChange?() }
    }

    func mergeDiagnostics() {
        diagnostics = serverDiagnostics + lintDiagnostics + analysisDiagnostics
        allEditors.forEach { $0.setDiagnostics(diagnostics) }
    }

    static func modificationDate(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    /// Reads a text file; nil if it looks binary.
    static func read(_ path: String) -> String? {
        FileManager.default.contents(atPath: path).flatMap(decode)
    }

    static func decode(_ data: Data) -> String? {
        if data.prefix(8000).contains(0) { return nil }
        if let s = String(data: data, encoding: .utf8) { return s }
        return String(data: data, encoding: .isoLatin1)
    }
}
