import XCTest
import MokaCore
@testable import MokaCodeReview

@MainActor
final class ReviewCodeViewTests: XCTestCase {
    private let head = "<?php\n$a = 1;\n$b = 2;\nreturn 1;\n"
    private let base = "<?php\n$a = 1;\nreturn 1;\n"

    private func view() -> ReviewCodeView {
        let v = ReviewCodeView(frame: NSRect(x: 0, y: 0, width: 900, height: 500))
        v.layoutSubtreeIfNeeded()
        return v
    }

    private func finding(line: Int, anchored: Bool = true) -> ReviewFinding {
        ReviewFinding(id: "f-\(line)", file: "src/a.php", line: line, title: "T", comment: "C", rationale: "",
                      nextAction: "", severity: .high, category: .security, anchored: anchored)
    }

    private func update(_ v: ReviewCodeView, findings: [ReviewFinding] = [],
                        mode: ReviewCodeView.Mode = .unified) {
        v.update(head: head, base: base, findings: findings, language: .php, settings: AppSettings(), mode: mode)
    }

    func testUnifiedHidesTheBaseAndSideBySideShowsIt() {
        let v = view()
        update(v, mode: .unified)
        XCTAssertTrue(v.baseIsHidden)
        update(v, mode: .sideBySide)
        XCTAssertFalse(v.baseIsHidden)
    }

    func testCardsAndComposerAreAttachedUnderTheirLines() {
        let v = view()
        update(v, findings: [finding(line: 2)])
        XCTAssertEqual(v.annotationCount, 1)
        v.beginComment(startLine: 2, endLine: 3)
        XCTAssertEqual(v.annotationCount, 2)
        XCTAssertEqual(v.composerRange, 2...3)
    }

    func testUnanchoredFindingsAreNotShown() {
        let v = view()
        update(v, findings: [finding(line: 2, anchored: false)])
        XCTAssertEqual(v.annotationCount, 0)
    }

    func testSubmitSendsTheRangeAndClosesTheComposer() {
        let v = view()
        update(v)
        var added: (Int, Int, String)?
        v.onAddComment = { added = ($0, $1, $2) }

        v.beginComment(startLine: 3, endLine: 2)   // order does not matter
        XCTAssertTrue(v.submitComment("  needs a guard  "))
        XCTAssertEqual(added?.0, 2)
        XCTAssertEqual(added?.1, 3)
        XCTAssertEqual(added?.2, "needs a guard")
        XCTAssertNil(v.composerRange)
        XCTAssertFalse(v.submitComment("nothing open"))
    }

    func testEmptyAndCancelledCommentsSubmitNothing() {
        let v = view()
        update(v)
        var calls = 0
        v.onAddComment = { _, _, _ in calls += 1 }

        v.beginComment(startLine: 2, endLine: 2)
        XCTAssertFalse(v.submitComment("   "))
        v.cancelComment()
        XCTAssertNil(v.composerRange)
        XCTAssertFalse(v.submitComment("text"))
        XCTAssertEqual(calls, 0)
    }

    func testGutterCommentOnOneLine() {
        let v = view()
        update(v)
        v.headEditor.textView.setSelectedRange(NSRange(location: 0, length: 0))
        v.headEditor.onCommentRequested?(2)   // zero-based line 2 = head line 3
        XCTAssertEqual(v.composerRange, 3...3)
    }

    func testGutterCommentCoversTheSelection() {
        let v = view()
        update(v)
        // Offsets 6..<16 cover zero-based lines 1 and 2, which are head lines 2 and 3.
        v.headEditor.textView.setSelectedRange(NSRange(location: 6, length: 10))
        v.headEditor.onCommentRequested?(1)
        XCTAssertEqual(v.composerRange, 2...3)
    }

    func testTwoFindingsOnOneLineStackInsteadOfOverlapping() {
        let v = view()
        let second = ReviewFinding(id: "f-second", file: "src/a.php", line: 2, title: "Second", comment: "C",
                                   rationale: "", nextAction: "", severity: .low, category: .correctness,
                                   anchored: true)
        update(v, findings: [finding(line: 2), second])
        v.layoutSubtreeIfNeeded()
        let views = v.headEditor.annotationViews
        XCTAssertEqual(views.count, 2)
        XCTAssertGreaterThanOrEqual(views[1].frame.minY, views[0].frame.maxY - 0.5,
                                    "the second card on a line overlaps the first")
    }

    func testTheEditorKeepsItsOwnRendering() {
        let v = view()
        update(v, mode: .sideBySide)
        XCTAssertEqual(v.headEditor.text, head)
        XCTAssertFalse(v.headEditor.textView.isEditable, "the review view must not edit the request's code")
        XCTAssertNotNil(v.headEditor.onCommentRequested)
    }
}
