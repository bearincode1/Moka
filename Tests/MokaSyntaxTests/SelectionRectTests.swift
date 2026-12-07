import XCTest
import AppKit
import MokaCore
@testable import MokaEditor

/// Where Ask Agent anchors its popover: the selection, or the caret's line.
@MainActor
final class SelectionRectTests: XCTestCase {
    private func editor(_ text: String, caret: Int) -> CodeEditorView {
        let e = CodeEditorView(language: .php, settings: AppSettings())
        e.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        e.text = text
        e.layoutSubtreeIfNeeded()
        e.textView.layoutManager?.ensureLayout(for: e.textView.textContainer!)
        e.textView.setSelectedRange(NSRange(location: caret, length: 0))
        return e
    }

    /// An empty document has no glyphs: the caret's line is the layout's extra line, not an invalid glyph's.
    func testEmptyEditorAnchorsAtTheFirstLine() throws {
        let rect = try XCTUnwrap(editor("", caret: 0).selectionRect(), "the caret's line, not the bounds fallback")
        XCTAssertGreaterThan(rect.height, 0)
        XCTAssertLessThan(rect.height, 60, "one line, not the whole editor")
    }

    /// The caret after a final newline is on the empty last line, below the previous one.
    func testCaretAfterTheLastNewlineAnchorsOnTheEmptyLastLine() throws {
        let onB = try XCTUnwrap(editor("a\nb\n", caret: 2).selectionRect())
        let atEnd = try XCTUnwrap(editor("a\nb\n", caret: 4).selectionRect())
        XCTAssertGreaterThan(abs(atEnd.midY - onB.midY), onB.height / 2, "a line below b's, not b's own")
    }
}
