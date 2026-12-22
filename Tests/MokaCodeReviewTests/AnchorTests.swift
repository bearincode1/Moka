import XCTest
@testable import MokaCodeReview

final class AnchorTests: XCTestCase {
    private var worktree = ""

    override func setUp() {
        super.setUp()
        worktree = NSTemporaryDirectory() + "anchor-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: worktree + "/src", withIntermediateDirectories: true)
        // The head version of the file the diff describes: line 2 is the addition, line 3 the second addition.
        try? "<?php\n$new = 1;\n$extra = 2;\nreturn 1;\n".write(toFile: worktree + "/src/a.php", atomically: true, encoding: .utf8)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: worktree)
        super.tearDown()
    }

    private let diff = ReviewDiffParser.parse("""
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
    """)

    private func candidate(file: String = "src/a.php", line: Int, excerpt: String? = nil) -> FindingCandidate {
        FindingCandidate(file: file, line: line, title: "Title", comment: "Comment", rationale: "r",
                         nextAction: "n", severity: .medium, category: .correctness, excerpt: excerpt)
    }

    func testLineInHeadSideAnchors() {
        let f = ReviewAnchor.anchor(candidate(line: 2), diff: diff, worktree: worktree)
        XCTAssertTrue(f.anchored)
        XCTAssertEqual(f.file, "src/a.php")
        XCTAssertEqual(f.line, 2)
    }

    /// A finding about removed code: shown next to the removal, posted on the removed line.
    func testRemovedCodeAnchorsOnTheBaseSide() {
        for line in [2, 40] {
            let f = ReviewAnchor.anchor(candidate(line: line, excerpt: "$old = 1;"), diff: diff, worktree: worktree)
            XCTAssertTrue(f.anchored)
            XCTAssertEqual(f.oldLine, 2)
            XCTAssertEqual(f.line, 2, "the head line that took its place")
            XCTAssertEqual(f.lineText, "$old = 1;")
            XCTAssertEqual(f.locationLabel, "src/a.php:2 (removed)")
        }
        var said = candidate(line: 2)
        said.isRemoved = true
        XCTAssertEqual(ReviewAnchor.anchor(said, diff: diff, worktree: worktree).oldLine, 2, "without an excerpt, the side counts")
        XCTAssertNil(ReviewAnchor.anchor(candidate(line: 2), diff: diff, worktree: worktree).oldLine)
    }

    func testLineOutsideTheDiffIsUnanchored() {
        XCTAssertFalse(ReviewAnchor.anchor(candidate(line: 99), diff: diff, worktree: worktree).anchored)
    }

    func testUnknownFileIsUnanchored() {
        XCTAssertFalse(ReviewAnchor.anchor(candidate(file: "src/other.php", line: 1), diff: diff, worktree: worktree).anchored)
    }

    func testUnsafePathsAreRejected() {
        for path in ["/etc/passwd", "../outside.php", "src/../../x.php", ".git/config", "src//a.php"] {
            XCTAssertFalse(ReviewAnchor.isSafePath(path), path)
            XCTAssertFalse(ReviewAnchor.anchor(candidate(file: path, line: 1), diff: diff, worktree: worktree).anchored, path)
        }
        XCTAssertTrue(ReviewAnchor.isSafePath("src/a.php"))
    }

    func testMatchingExcerptKeepsTheAnchor() {
        let f = ReviewAnchor.anchor(candidate(line: 2, excerpt: "$new = 1;"), diff: diff, worktree: worktree)
        XCTAssertTrue(f.anchored)
        XCTAssertEqual(f.line, 2)
    }

    func testIndentationIsIgnoredWhenComparingExcerpts() {
        let f = ReviewAnchor.anchor(candidate(line: 2, excerpt: "  $new = 1;"), diff: diff, worktree: worktree)
        XCTAssertTrue(f.anchored)
    }

    func testMismatchedExcerptUnanchors() {
        let f = ReviewAnchor.anchor(candidate(line: 2, excerpt: "something else entirely"), diff: diff, worktree: worktree)
        XCTAssertFalse(f.anchored)
    }

    func testUniqueExcerptReanchorsAWrongLine() {
        // The agent said line 40, but the excerpt only occurs once, on head line 3, which is in the diff.
        let f = ReviewAnchor.anchor(candidate(line: 40, excerpt: "$extra = 2;"), diff: diff, worktree: worktree)
        XCTAssertTrue(f.anchored)
        XCTAssertEqual(f.line, 3)
    }

    /// The same code in several places: the one nearest to the line the agent gave.
    func testRepeatedCodeAnchorsNearestToTheLine() {
        let repeated = ReviewDiffParser.parse("""
        diff --git a/src/a.php b/src/a.php
        index 1111111..2222222 100644
        --- a/src/a.php
        +++ b/src/a.php
        @@ -10,2 +10,3 @@
         {
        +return null;
         }
        @@ -50,2 +51,3 @@
         {
        +return null;
         }
        """)
        XCTAssertEqual(ReviewAnchor.anchor(candidate(line: 13, excerpt: "return null;"), diff: repeated, worktree: nil).line, 11)
        XCTAssertEqual(ReviewAnchor.anchor(candidate(line: 48, excerpt: "return null;"), diff: repeated, worktree: nil).line, 52)
    }

    /// Agents copy more than the code: marks, numbers, several lines, a shortened line.
    func testLooseExcerptsStillFindTheirLine() {
        for quote in ["+$extra = 2;", "3 + $extra = 2;", "3: $extra = 2;", "\n$extra  =  2;\r\n", "$new = 1;\n$extra = 2;"] {
            let f = ReviewAnchor.anchor(candidate(line: 3, excerpt: quote), diff: diff, worktree: worktree)
            XCTAssertTrue(f.anchored, quote)
            XCTAssertEqual(f.line, 3, quote)
            XCTAssertNil(f.oldLine, quote)
        }
        XCTAssertTrue(ReviewAnchor.anchor(candidate(line: 3, excerpt: "$extra = ..."), diff: diff, worktree: worktree).anchored)
        XCTAssertFalse(ReviewAnchor.anchor(candidate(line: 4, excerpt: "$extra = ..."), diff: diff, worktree: worktree).anchored,
                       "a loose quote only confirms the line it is given with")
    }

    func testARangeStaysInsideTheDiff() {
        var ranged = candidate(line: 4, excerpt: "return 1;")
        ranged.startLine = 2
        XCTAssertEqual(ReviewAnchor.anchor(ranged, diff: diff, worktree: worktree).startLine, 2)
        ranged.line = 14; ranged.startLine = 12
        XCTAssertEqual(ReviewAnchor.anchor(ranged, diff: diff, worktree: worktree).startLine, 2, "it moves with its line")
        ranged.startLine = 1
        XCTAssertNil(ReviewAnchor.anchor(ranged, diff: diff, worktree: worktree).startLine, "and is dropped when it does not fit")
    }

    func testExcerptOutsideTheDiffDoesNotAnchor() {
        // "<?php" occurs once in the file but is not a head line of this diff's hunks... it is line 1 here, so use a
        // line that exists in the file yet not in the diff.
        try? "<?php\n$a = 1;\n$b = 2;\nreturn 1;\n$tail = 9;\n".write(toFile: worktree + "/src/a.php", atomically: true, encoding: .utf8)
        let f = ReviewAnchor.anchor(candidate(line: 40, excerpt: "$tail = 9;"), diff: diff, worktree: worktree)
        XCTAssertFalse(f.anchored)
        XCTAssertEqual(f.line, 5, "but it opens at the code it is about")
    }

    func testTheDiffAloneIsEnoughToAnchor() {
        XCTAssertTrue(ReviewAnchor.anchor(candidate(line: 2, excerpt: "$new = 1;"), diff: diff, worktree: nil).anchored)
        XCTAssertFalse(ReviewAnchor.anchor(candidate(line: 2, excerpt: "anything"), diff: diff, worktree: nil).anchored)
    }

    func testOneProblemReportedTwiceIsKeptOnce() {
        func finding(_ line: Int, _ title: String, _ comment: String = "The value is wrong.", _ severity: FindingSeverity = .medium,
                     _ category: FindingCategory = .correctness, file: String = "a.php") -> ReviewFinding {
            ReviewFinding(id: "\(file)|\(line)|\(title)", file: file, line: line, title: title, comment: comment, rationale: "",
                          nextAction: "", severity: severity, category: category, anchored: true)
        }
        let worse = finding(12, "The tenant check is missing", "A user can open invoices of any other tenant by id.", .high)
        let kept = ReviewAnchor.dedupe([finding(10, "Missing tenant check", "Any user can open invoices of any other tenant by id."), worse])
        XCTAssertEqual(kept, [worse], "the more serious wording of the two")

        XCTAssertEqual(ReviewAnchor.dedupe([finding(10, "Missing tenant check"), finding(40, "Missing tenant check")]).count, 2, "two places")
        XCTAssertEqual(ReviewAnchor.dedupe([finding(10, "Missing tenant check"), finding(10, "Missing tenant check", file: "b.php")]).count, 2)
        XCTAssertEqual(ReviewAnchor.dedupe([finding(10, "Missing tenant check"), finding(10, "Timeout is never cleared")]).count, 2,
                       "two problems on one line")
    }

    /// Findings without a title were told apart by their line alone, so the second one on a line vanished.
    func testUntitledFindingsOnALineAreAllKept() {
        var first = candidate(line: 2), second = candidate(line: 2)
        first.title = ""; second.title = ""
        first.comment = "The value ignores the setting the user chose."; second.comment = "Nothing closes the file when this throws."
        let kept = ReviewAnchor.dedupe([first, second].map { ReviewAnchor.anchor($0, diff: diff, worktree: worktree) })
        XCTAssertEqual(kept.count, 2)
        XCTAssertEqual(Set(kept.map(\.id)).count, 2)
    }

    func testFingerprintAndDedupe() {
        let a = ReviewAnchor.anchor(candidate(line: 2), diff: diff, worktree: worktree)
        let b = ReviewAnchor.anchor(candidate(line: 2), diff: diff, worktree: worktree)
        let c = ReviewAnchor.anchor(candidate(line: 3), diff: diff, worktree: worktree)
        XCTAssertEqual(a.id, b.id)
        XCTAssertNotEqual(a.id, c.id)
        XCTAssertEqual(ReviewAnchor.dedupe([a, b]).count, 1)
        XCTAssertEqual(ReviewAnchor.fingerprint(file: "A.php", line: 1, title: "  Spaced   Title "),
                       ReviewAnchor.fingerprint(file: "a.php", line: 1, title: "spaced title"))
    }
}
