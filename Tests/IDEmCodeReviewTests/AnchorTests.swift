import XCTest
@testable import IDEmCodeReview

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

    func testLineOnlyOnBaseSideIsUnanchored() {
        // Line 2 exists only as a deletion in this diff's old side; the head side has different content there.
        let f = ReviewAnchor.anchor(candidate(line: 2, excerpt: "$old = 1;"), diff: diff, worktree: worktree)
        XCTAssertFalse(f.anchored)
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

    func testAmbiguousExcerptStaysUnanchored() {
        try? "<?php\n$x = 1;\n$x = 1;\n".write(toFile: worktree + "/src/a.php", atomically: true, encoding: .utf8)
        let f = ReviewAnchor.anchor(candidate(line: 40, excerpt: "$x = 1;"), diff: diff, worktree: worktree)
        XCTAssertFalse(f.anchored)
    }

    func testExcerptOutsideTheDiffDoesNotAnchor() {
        // "<?php" occurs once in the file but is not a head line of this diff's hunks... it is line 1 here, so use a
        // line that exists in the file yet not in the diff.
        try? "<?php\n$a = 1;\n$b = 2;\nreturn 1;\n$tail = 9;\n".write(toFile: worktree + "/src/a.php", atomically: true, encoding: .utf8)
        let f = ReviewAnchor.anchor(candidate(line: 40, excerpt: "$tail = 9;"), diff: diff, worktree: worktree)
        XCTAssertFalse(f.anchored)
    }

    func testWithoutWorktreeTheLineNumberIsTrusted() {
        let f = ReviewAnchor.anchor(candidate(line: 2, excerpt: "anything"), diff: diff, worktree: nil)
        XCTAssertTrue(f.anchored)
    }

    func testFingerprintAndDedupe() {
        let a = ReviewAnchor.anchor(candidate(line: 2), diff: diff, worktree: worktree)
        let b = ReviewAnchor.anchor(candidate(line: 2), diff: diff, worktree: worktree)
        let c = ReviewAnchor.anchor(candidate(line: 3), diff: diff, worktree: worktree)
        XCTAssertEqual(a.id, b.id)
        XCTAssertNotEqual(a.id, c.id)
        XCTAssertEqual(ReviewAnchor.dedupe([a, b, c]).count, 2)
        XCTAssertEqual(ReviewAnchor.fingerprint(file: "A.php", line: 1, title: "  Spaced   Title "),
                       ReviewAnchor.fingerprint(file: "a.php", line: 1, title: "spaced title"))
    }
}
