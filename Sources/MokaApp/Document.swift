import AppKit
import MokaCore
import MokaEditor

/// An open file in a worktree: owns its editor view.
@MainActor
final class Document {
    let path: String
    let language: Language
    let editor: CodeEditorView
    private(set) var isDirty = false
    var diskModificationDate: Date?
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

    init(path: String, text: String, settings: AppSettings) {
        self.path = path
        let lang = Language.detect(path: path)
        self.language = (text as NSString).length > 8_000_000 ? .plain : lang
        self.editor = CodeEditorView(language: self.language, settings: settings)
        self.editor.text = text
        self.diskModificationDate = Document.modificationDate(path)
    }

    var text: String { editor.text }

    func markDirty() {
        guard !isDirty else { return }
        isDirty = true
        onDirtyChange?()
    }

    func save() throws {
        try editor.text.write(toFile: path, atomically: true, encoding: .utf8)
        diskModificationDate = Document.modificationDate(path)
        diskConflict = nil   // saving over an agent's write is keeping mine
        isDirty = false
        onDirtyChange?()
    }

    /// Reloads from disk if the file changed and the buffer has no unsaved edits. Returns true if reloaded.
    func reloadFromDiskIfClean() -> Bool {
        guard !isDirty, let date = Document.modificationDate(path), date != diskModificationDate,
              let text = Document.read(path) else { return false }
        diskModificationDate = date
        if text != editor.text {
            let sel = editor.selectedRange
            editor.text = text
            let len = (text as NSString).length
            editor.selectedRange = NSRange(location: min(sel.location, len), length: 0)
            return true
        }
        return false
    }

    /// An agent wrote the file while the buffer has unsaved edits that differ from it. Returns true if so (the buffer
    /// is left alone; the date is not taken, so Keep mine or Reload decides).
    func noteAgentWriteIfDirty(by writer: String) -> Bool {
        guard isDirty, let date = Document.modificationDate(path), date != diskModificationDate,
              let disk = Document.read(path) else { return false }
        if disk == editor.text { diskModificationDate = date; return false }
        diskConflict = writer
        return true
    }

    /// Keep mine: the disk version is acknowledged, so the next save writes the buffer and a later write is noticed.
    func keepMine() {
        diskModificationDate = Document.modificationDate(path)
        diskConflict = nil
    }

    /// Reload: the buffer takes the disk text, dropping the unsaved edits.
    func reloadFromDisk() {
        guard let text = Document.read(path) else { return }
        diskModificationDate = Document.modificationDate(path)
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
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        if data.prefix(8000).contains(0) { return nil }
        if let s = String(data: data, encoding: .utf8) { return s }
        return String(data: data, encoding: .isoLatin1)
    }
}
