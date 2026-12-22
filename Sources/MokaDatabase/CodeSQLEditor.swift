import AppKit
import MokaCore
import MokaEditor

/// SQL editor backed by MokaEditor's CodeEditorView (syntax highlighting, completion popup, find, ...).
@MainActor
final class CodeSQLEditor: NSView, SQLEditorHost, CodeEditorDelegate {
    private let editor: CodeEditorView
    var completionSource: ((String, Int, Bool, @escaping ([CompletionItem]) -> Void) -> Void)?
    var onTextChange: (() -> Void)?

    var sqlText: String {
        get { editor.text }
        set { editor.text = newValue; textChanged() }
    }
    var sqlSelection: NSRange { editor.selectedRange }
    var sqlTextView: NSTextView { editor.textView }

    init(settings: AppSettings) {
        editor = CodeEditorView(language: .sql, settings: settings)
        super.init(frame: .zero)
        editor.translatesAutoresizingMaskIntoConstraints = false
        addSubview(editor)
        NSLayoutConstraint.activate([
            editor.leadingAnchor.constraint(equalTo: leadingAnchor), editor.trailingAnchor.constraint(equalTo: trailingAnchor),
            editor.topAnchor.constraint(equalTo: topAnchor), editor.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        editor.delegate = self
    }
    required init?(coder: NSCoder) { fatalError() }

    private var lastLength = 0
    /// The editor opens the list by itself after two letters; in SQL a name also follows a dot, FROM and JOIN.
    private func openCompletionWhereANameFollows() {
        let length = (editor.text as NSString).length
        let typed = length == lastLength + 1
        lastLength = length
        guard typed, editor.window?.firstResponder === editor.textView else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, (self.editor.text as NSString).length == length, self.sqlSelection.length == 0,
                  SQLCompleter.opensByItself(text: self.editor.text, cursor: self.sqlSelection.location) else { return }
            self.editor.triggerCompletion()
        }
    }

    // MARK: Marks

    var marksStatement = false { didSet { updateStatementMark() } }
    private var segments: [SQLText.Segment]?
    private(set) var errorMark: NSRange?
    var statementMark: NSRange? { editor.markedRange }
    /// A longer script (a dump) is not read again at each keystroke.
    private static let longestMarked = 400_000

    private func textChanged() {
        segments = nil
        if errorMark != nil { markError(nil) }
        updateStatementMark()
    }

    private func updateStatementMark() {
        guard marksStatement else { editor.markedRange = nil; return }
        let text = editor.text
        guard text.utf16.count <= Self.longestMarked else { editor.markedRange = nil; return }
        let found = segments ?? SQLText.segments(text)
        segments = found
        editor.markedRange = SQLText.statementRange(at: sqlSelection.location, in: text, segments: found)
    }

    func markError(_ error: (range: NSRange, message: String)?) {
        errorMark = error?.range
        editor.setDiagnostics(error.map { [Diagnostic(range: editor.textRange(of: $0.range), severity: .error, message: $0.message)] } ?? [])
    }

    func applySettings(_ settings: AppSettings) { editor.apply(settings: settings) }
    func focusEditor() { editor.focus() }

    nonisolated func editorTextDidChange(_ editor: CodeEditorView) {
        MainActor.assumeIsolated {
            onTextChange?()
            textChanged()
            openCompletionWhereANameFollows()
        }
    }

    nonisolated func editorSelectionDidChange(_ editor: CodeEditorView) {
        MainActor.assumeIsolated { updateStatementMark() }
    }

    nonisolated func editor(_ editor: CodeEditorView, completionsAt offset: Int, explicit: Bool, completion: @escaping ([CompletionItem]) -> Void) {
        MainActor.assumeIsolated {
            guard let source = completionSource else { completion([]); return }
            source(editor.text, offset, explicit, completion)
        }
    }
}
