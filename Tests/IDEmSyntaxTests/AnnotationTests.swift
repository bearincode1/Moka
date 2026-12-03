import XCTest
import AppKit
import IDEmCore
@testable import IDEmEditor

@MainActor
final class AnnotationTests: XCTestCase {
    private func editor(_ text: String) -> CodeEditorView {
        let e = CodeEditorView(language: .php, settings: AppSettings())
        e.frame = NSRect(x: 0, y: 0, width: 700, height: 500)
        e.text = text
        e.layoutSubtreeIfNeeded()
        return e
    }

    private func card(width: CGFloat = 400, height: CGFloat = 60) -> NSView {
        let v = NSView()
        v.wantsLayer = true
        v.widthAnchor.constraint(equalToConstant: width).isActive = true
        v.heightAnchor.constraint(equalToConstant: height).isActive = true
        return v
    }

    /// Where a line's fragment starts in the text container.
    private func lineY(_ editor: CodeEditorView, _ line: Int) -> CGFloat {
        let lm = editor.textView.layoutManager!
        let start = editor.lineTable.lineStart(line)
        lm.ensureLayout(forCharacterRange: NSRange(location: start, length: 1))
        return lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: start), effectiveRange: nil).minY
    }

    func testAnnotationAttachesBelowItsLineAndPushesTextDown() {
        let e = editor("line one\nline two\nline three\n")
        let thirdBefore = lineY(e, 2)
        let view = card()
        e.setAnnotations([EditorAnnotation(line: 1, view: view)])
        e.layoutSubtreeIfNeeded()

        XCTAssertEqual(view.superview, e.textView)
        XCTAssertGreaterThan(view.frame.minY, 0, "the card is not inside the document")
        XCTAssertGreaterThan(lineY(e, 2), thirdBefore + 40, "the text below the card did not move down")
    }

    func testTwoAnnotationsDoNotOverlap() {
        let e = editor("one\ntwo\nthree\nfour\n")
        let first = card(), second = card()
        e.setAnnotations([EditorAnnotation(line: 1, view: first), EditorAnnotation(line: 3, view: second)])
        e.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(second.frame.minY, first.frame.maxY, "the second card overlaps the first")
    }

    func testClearingRemovesTheViews() {
        let e = editor("one\ntwo\n")
        let view = card()
        e.setAnnotations([EditorAnnotation(line: 0, view: view)])
        XCTAssertNotNil(view.superview)
        e.setAnnotations([])
        XCTAssertNil(view.superview)
        XCTAssertTrue(e.textView.textContainer?.exclusionPaths.isEmpty ?? true)
    }

    func testAnnotationOutsideTheDocumentIsClamped() {
        let e = editor("one\ntwo\n")
        let view = card()
        e.setAnnotations([EditorAnnotation(line: 999, view: view)])
        e.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.superview, e.textView)
        XCTAssertGreaterThan(view.frame.minY, 0)
    }
}
