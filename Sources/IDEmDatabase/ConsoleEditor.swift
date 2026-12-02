import AppKit
import IDEmCore

/// Abstraction over the SQL editor so the console doesn't depend on a specific editor implementation.
@MainActor
protocol SQLEditorHost: NSView {
    var sqlText: String { get set }
    var sqlSelection: NSRange { get }
    var sqlTextView: NSTextView { get }
    /// Called to produce completions at a UTF-16 offset.
    var completionSource: ((_ text: String, _ cursor: Int, _ explicit: Bool, _ done: @escaping ([CompletionItem]) -> Void) -> Void)? { get set }
    var onTextChange: (() -> Void)? { get set }
    func applySettings(_ settings: AppSettings)
    func focusEditor()
}
