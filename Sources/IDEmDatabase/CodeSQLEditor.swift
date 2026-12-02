import AppKit
import IDEmCore
import IDEmEditor

/// SQL editor backed by IDEmEditor's CodeEditorView (syntax highlighting, completion popup, find, ...).
@MainActor
final class CodeSQLEditor: NSView, SQLEditorHost, CodeEditorDelegate {
    private let editor: CodeEditorView
    var completionSource: ((String, Int, Bool, @escaping ([CompletionItem]) -> Void) -> Void)?
    var onTextChange: (() -> Void)?

    var sqlText: String {
        get { editor.text }
        set { editor.text = newValue }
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

    func applySettings(_ settings: AppSettings) { editor.apply(settings: settings) }
    func focusEditor() { editor.focus() }

    nonisolated func editorTextDidChange(_ editor: CodeEditorView) {
        MainActor.assumeIsolated { onTextChange?() }
    }

    nonisolated func editor(_ editor: CodeEditorView, completionsAt offset: Int, explicit: Bool, completion: @escaping ([CompletionItem]) -> Void) {
        MainActor.assumeIsolated {
            guard let source = completionSource else { completion([]); return }
            source(editor.text, offset, explicit, completion)
        }
    }
}
