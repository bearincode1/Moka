import AppKit
import MokaCore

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
    /// Marks the lines of the statement at the cursor, the one ⌘↩ runs.
    var marksStatement: Bool { get set }
    var statementMark: NSRange? { get }
    var errorMark: NSRange? { get }
    /// Underlines where a statement failed, until the text changes; nil takes the mark away.
    func markError(_ error: (range: NSRange, message: String)?)
}
