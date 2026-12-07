import XCTest
@testable import MokaCodeReview

final class NavigationTests: XCTestCase {
    private let diff = ReviewDiffParser.parse("""
    diff --git a/src/a.php b/src/a.php
    index 1111111..2222222 100644
    --- a/src/a.php
    +++ b/src/a.php
    @@ -1,2 +1,3 @@
     <?php
    -$old = 1;
    +$new = 1;
    +$extra = 2;
    @@ -20,2 +21,2 @@
     tail
    +added later
    diff --git a/src/b.php b/src/b.php
    index 1111111..2222222 100644
    --- a/src/b.php
    +++ b/src/b.php
    @@ -5,1 +5,2 @@
     keep
    +new line
    """)

    func testChangesAreTheFirstChangedLineOfEachHunk() {
        let positions = ReviewPositions.changes(in: diff)
        XCTAssertEqual(positions, [ReviewPosition(file: "src/a.php", line: 2),
                                   ReviewPosition(file: "src/a.php", line: 22),
                                   ReviewPosition(file: "src/b.php", line: 6)])
    }

    func testFirstChangeOfAFile() {
        XCTAssertEqual(ReviewPositions.firstChange(in: diff.files[0]), 2)
        XCTAssertEqual(ReviewPositions.firstChange(in: diff.files[1]), 6)
        let empty = ReviewDiffFile(oldPath: "x", newPath: "x", hunks: [], additions: 0, deletions: 0,
                                   isNew: false, isDeleted: false, isRenamed: false, isBinary: false, section: "")
        XCTAssertEqual(ReviewPositions.firstChange(in: empty), 1)
    }

    func testStepWrapsAround() {
        let positions = ReviewPositions.changes(in: diff)
        XCTAssertEqual(ReviewPositions.step(from: nil, in: positions, forward: true), positions.first)
        XCTAssertEqual(ReviewPositions.step(from: nil, in: positions, forward: false), positions.last)
        XCTAssertEqual(ReviewPositions.step(from: positions[0], in: positions, forward: true), positions[1])
        XCTAssertEqual(ReviewPositions.step(from: positions[2], in: positions, forward: true), positions[0])
        XCTAssertEqual(ReviewPositions.step(from: positions[0], in: positions, forward: false), positions[2])
        XCTAssertNil(ReviewPositions.step(from: nil, in: [], forward: true))
    }

    func testStepFromAFileNotInTheListStillAdvances() {
        let positions = ReviewPositions.changes(in: diff)
        let elsewhere = ReviewPosition(file: "src/a.php", line: 10)
        XCTAssertEqual(ReviewPositions.step(from: elsewhere, in: positions, forward: true), positions[1])
        XCTAssertEqual(ReviewPositions.step(from: elsewhere, in: positions, forward: false), positions[0])
    }

    func testFindingsOnlyIncludeAnchoredOnesInOrder() {
        let findings = [
            finding(file: "src/b.php", line: 6, anchored: true),
            finding(file: "src/a.php", line: 22, anchored: true),
            finding(file: "src/a.php", line: 3, anchored: false),
            finding(file: "src/a.php", line: 2, anchored: true),
        ]
        XCTAssertEqual(ReviewPositions.findings(findings),
                       [ReviewPosition(file: "src/a.php", line: 2),
                        ReviewPosition(file: "src/a.php", line: 22),
                        ReviewPosition(file: "src/b.php", line: 6)])
    }

    private func finding(file: String, line: Int, anchored: Bool) -> ReviewFinding {
        ReviewFinding(id: "\(file)|\(line)", file: file, line: line, title: "T", comment: "C", rationale: "",
                      nextAction: "", severity: .medium, category: .correctness, anchored: anchored)
    }
}
