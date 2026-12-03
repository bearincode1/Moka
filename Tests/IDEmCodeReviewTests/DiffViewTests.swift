import XCTest
import IDEmCore
@testable import IDEmCodeReview

@MainActor
final class DiffViewTests: XCTestCase {
    private var file: ReviewDiffFile {
        ReviewDiffParser.parse("""
        diff --git a/src/a.php b/src/a.php
        index 1111111..2222222 100644
        --- a/src/a.php
        +++ b/src/a.php
        @@ -1,3 +1,4 @@
         <?php
        -$old = 1;
        +$new = 1;
        +$extra = 2;
         return 1;
        """).files[0]
    }

    private func finding(line: Int, startLine: Int? = nil, anchored: Bool = true) -> ReviewFinding {
        ReviewFinding(id: "f-\(line)", file: "src/a.php", line: line, startLine: startLine, title: "T", comment: "C",
                      rationale: "", nextAction: "", severity: .high, category: .security, anchored: anchored)
    }

    private func view() -> ReviewDiffView {
        let v = ReviewDiffView(frame: NSRect(x: 0, y: 0, width: 700, height: 400))
        v.layoutSubtreeIfNeeded()
        return v
    }

    func testRowsCarryTheHeaderTheLinesAndTheCards() {
        let v = view()
        v.update(file: file, findings: [finding(line: 2)], language: .php)
        XCTAssertEqual(v.rowCount, 7)   // header + 5 lines + the card under line 2
    }

    func testUnanchoredFindingsAreNotShown() {
        let v = view()
        v.update(file: file, findings: [finding(line: 2, anchored: false)], language: .php)
        XCTAssertEqual(v.rowCount, 6)
    }

    func testComposerSitsUnderTheLastLineOfTheRangeAndSubmits() {
        let v = view()
        v.update(file: file, findings: [], language: .php)
        var added: (Int, Int, String)?
        v.onAddComment = { added = ($0, $1, $2) }

        v.beginComment(startLine: 3, endLine: 2)   // order does not matter
        XCTAssertEqual(v.composerRange, 2...3)
        XCTAssertEqual(v.rowCount, 7)              // 6 rows + the composer

        XCTAssertTrue(v.submitComment("  looks wrong  "))
        XCTAssertEqual(added?.0, 2)
        XCTAssertEqual(added?.1, 3)
        XCTAssertEqual(added?.2, "looks wrong")
        XCTAssertNil(v.composerRange)
        XCTAssertEqual(v.rowCount, 6)
    }

    func testEmptyCommentAndCancelledComposerSubmitNothing() {
        let v = view()
        v.update(file: file, findings: [], language: .php)
        var calls = 0
        v.onAddComment = { _, _, _ in calls += 1 }

        v.beginComment(startLine: 2, endLine: 2)
        XCTAssertFalse(v.submitComment("   "))
        XCTAssertEqual(calls, 0)

        v.cancelComment()
        XCTAssertNil(v.composerRange)
        XCTAssertFalse(v.submitComment("text"))
        XCTAssertEqual(calls, 0)
    }

    func testChangingFileClearsTheSelectionAndTheComposer() {
        let v = view()
        v.update(file: file, findings: [], language: .php)
        v.beginComment(startLine: 2, endLine: 2)
        v.update(file: nil, findings: [], language: .php)
        XCTAssertNil(v.composerRange)
        XCTAssertEqual(v.rowCount, 0)
    }

    func testFindingRangeLabel() {
        XCTAssertEqual(finding(line: 5).locationLabel, "src/a.php:5")
        XCTAssertEqual(finding(line: 5, startLine: 3).locationLabel, "src/a.php:3–5")
        XCTAssertEqual(finding(line: 5, startLine: 5).locationLabel, "src/a.php:5")
    }
}
