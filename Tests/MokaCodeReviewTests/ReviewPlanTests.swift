import XCTest
@testable import MokaCodeReview

/// What the reviewer is sent: the numbered diff, the batches, the list of files.
final class ReviewPlanTests: XCTestCase {
    private func patch(_ path: String, hunks: String = "@@ -1 +1 @@\n-a\n+b\n") -> String {
        "diff --git a/\(path) b/\(path)\nindex 1..2 100644\n--- a/\(path)\n+++ b/\(path)\n\(hunks)"
    }

    private let service = """
    diff --git a/src/service.php b/src/service.php
    index 1..2 100644
    --- a/src/service.php
    +++ b/src/service.php
    @@ -98,4 +98,4 @@ class Service
     function save() {
    -    check();
    +    store();
         return 1;
     }
    @@ -140,1 +140,2 @@ function other()
     last
    +added

    """

    // MARK: The numbered diff

    /// The numbers are what findings refer to: head lines for what is there now, base lines for what is gone.
    func testEveryLineStartsWithItsNumber() throws {
        let file = ReviewDiffParser.parse(service).files[0]
        XCTAssertEqual(try XCTUnwrap(ReviewPatchText.parts(file, source: nil, limit: 10_000)), ["""
        FILE: src/service.php
        modified, +2 −1
        @@ class Service
         98   function save() {
         99 -     check();
         99 +     store();
        100       return 1;
        101   }
        @@ function other()
        140   last
        141 + added

        """])
    }

    func testMoreOfTheFileIsShownAroundAChange() throws {
        let source = (1...145).map { n in
            [98: "function save() {", 99: "    store();", 100: "    return 1;", 101: "}", 140: "last", 141: "added"][n] ?? "line \(n)"
        }
        let file = ReviewDiffParser.parse(service).files[0]
        let text = try XCTUnwrap(ReviewPatchText.parts(file, source: source, limit: 10_000)).joined()
        for shown in [" 88   line 88\n", "111   line 111\n", "130   line 130\n", "145   line 145\n"] { XCTAssertTrue(text.contains(shown), shown + text) }
        XCTAssertFalse(text.contains("line 87"))
        XCTAssertFalse(text.contains("line 112"), "the middle of the file stays out")
        XCTAssertEqual(text.components(separatedBy: "@@").count - 1, 2)

        let edited = source.map { $0 == "last" ? "something else" : $0 }
        XCTAssertFalse(try XCTUnwrap(ReviewPatchText.parts(file, source: edited, limit: 10_000)).joined().contains("line 88"),
                       "a file that is not the one in the diff is not shown")
        let short = try XCTUnwrap(ReviewPatchText.parts(file, source: source, limit: 300))
        XCTAssertEqual(short.count, 1, "context gives way before the file is split")
        XCTAssertFalse(short[0].contains("line 88"))
    }

    /// Changes close together are one stretch of code; no line is shown twice.
    func testContextOfNeighbouringChangesIsNotRepeated() throws {
        let raw = patch("a.txt", hunks: "@@ -5,1 +5,1 @@\n-x\n+5\n@@ -12,1 +12,1 @@\n-y\n+12\n")
        let source = (1...30).map(String.init)
        let text = try XCTUnwrap(ReviewPatchText.parts(ReviewDiffParser.parse(raw).files[0], source: source, limit: 10_000)).joined()
        let numbers = text.split(separator: "\n").dropFirst(2).compactMap { line -> Int? in
            line.contains(" - ") ? nil : Int(line.drop { $0 == " " }.prefix { $0.isNumber })
        }
        XCTAssertEqual(numbers, Array(1...22))
        XCTAssertEqual(text.components(separatedBy: "@@").count - 1, 1)
    }

    func testSaysWhatTheCodeDoesNotShow() {
        func summary(_ raw: String) -> String { ReviewPatchText.summary(ReviewDiffParser.parse(raw).files[0]) }
        XCTAssertEqual(summary(patch("a.txt", hunks: "@@ -1 +1 @@\n-a\n+a\r\n")), "modified, +1 −1, line endings changed to CRLF")
        XCTAssertEqual(summary("diff --git a/a.txt b/b.txt\nsimilarity index 90%\nrename from a.txt\nrename to b.txt\n--- a/a.txt\n+++ b/b.txt\n@@ -1 +1,2 @@\n a\n+b\n"),
                       "renamed from a.txt, +1 −0")
    }

    /// What a deleted file held is a tool call away; it does not take the place of code that is still there.
    func testADeletedFileIsNamedWithoutItsLines() throws {
        let raw = "diff --git a/gone.php b/gone.php\ndeleted file mode 100644\nindex 1..0\n--- a/gone.php\n+++ /dev/null\n@@ -1,2 +0,0 @@\n-secretive\n-lines\n"
        let plan = ReviewPlan(ReviewDiffParser.parse(raw), budget: 1000)
        XCTAssertEqual(plan.batches.count, 1)
        XCTAssertTrue(plan.batches[0].text.contains("deleted, +0 −2"))
        XCTAssertFalse(plan.batches[0].text.contains("secretive"))
        XCTAssertEqual(plan.files.map(\.path), ["gone.php"])
    }

    // MARK: Batches

    func testFilesShareBatchesThatFit() {
        let diff = ReviewDiffParser.parse(patch("a.php") + patch("b.php"))
        let one = ReviewPlan(diff, budget: 10_000)
        XCTAssertEqual(one.batches.map(\.files), [["a.php", "b.php"]])
        XCTAssertTrue(one.batches[0].text.contains("FILE: b.php"))
        let two = ReviewPlan(diff, budget: 60)
        XCTAssertEqual(two.batches.map(\.files), [["a.php"], ["b.php"]])
        XCTAssertTrue(two.skipped.isEmpty)
        XCTAssertEqual(two.files.count, 2)
    }

    /// A long file is read in parts, cut between changes when possible, and each part says where it belongs.
    func testALongFileIsSplitInsteadOfSkipped() {
        let hunks = (0..<4).map { h in
            "@@ -\(h * 100 + 1),0 +\(h * 100 + 1),10 @@ func f\(h)()\n" + (0..<10).map { "+line \(h) \($0)\n" }.joined()
        }.joined()
        let diff = ReviewDiffParser.parse(patch("big.swift", hunks: hunks))
        let plan = ReviewPlan(diff, budget: 400)
        XCTAssertGreaterThan(plan.batches.count, 1)
        XCTAssertTrue(plan.skipped.isEmpty)
        XCTAssertEqual(plan.files.count, 1, "one file, however many parts")
        let text = plan.batches.map(\.text).joined()
        for h in 0..<4 { for n in 0..<10 { XCTAssertEqual(text.components(separatedBy: "line \(h) \(n)\n").count, 2, "every line once") } }
        for batch in plan.batches {
            XCTAssertLessThanOrEqual(batch.text.count, 400)
            XCTAssertTrue(batch.text.hasPrefix("FILE: big.swift\nmodified, +40 −0, part "))
            let third = batch.text.split(separator: "\n")[2]
            XCTAssertTrue(third.hasPrefix("@@ func f"), String(third))
        }

        let tiny = ReviewPlan(diff, budget: 90)
        XCTAssertTrue(tiny.batches.isEmpty)
        XCTAssertEqual(tiny.skipped.map(\.reason), [ReviewCoverage.tooLarge], "a file that would take too many batches is left out")
    }

    func testFilesNobodyWroteAreLeftOut() {
        let paths = ["src/a.php", "package-lock.json", "web/node_modules/x/index.js", "vendor/lib/a.php", "api/user.pb.go", "dist/app.min.js"]
        let diff = ReviewDiffParser.parse(paths.map { patch($0) }.joined())
        let plan = ReviewPlan(diff, budget: 10_000)
        XCTAssertEqual(plan.files.map(\.path), ["src/a.php"])
        XCTAssertEqual(plan.skipped.map(\.reason), [ReviewCoverage.lockFile, ReviewCoverage.vendored, ReviewCoverage.vendored,
                                                    ReviewCoverage.generated, ReviewCoverage.generated])
        XCTAssertTrue(ReviewCoverage(totalFiles: 6, reviewedFiles: 1, skipped: plan.skipped).isComplete, "left out on purpose")
        XCTAssertNil(ReviewPlan.notWritten("src/vendor/Payments.php"), "a folder of the project's own that is called vendor")

        let only = ReviewPlan(ReviewDiffParser.parse(patch("package-lock.json")), budget: 10_000)
        XCTAssertEqual(only.files.map(\.path), ["package-lock.json"], "unless there is nothing else")
    }

    func testATestIsReadNextToItsCode() {
        let paths = ["Tests/InvoiceTests.swift", "Sources/A.swift", "Sources/Invoice.swift", "Sources/Z.swift", "web/cart.test.ts", "web/cart.ts"]
        let diff = ReviewDiffParser.parse(paths.map { patch($0) }.joined())
        XCTAssertEqual(ReviewPlan.ordered(diff.files).map(\.path),
                       ["Sources/A.swift", "Sources/Invoice.swift", "Tests/InvoiceTests.swift", "Sources/Z.swift", "web/cart.ts", "web/cart.test.ts"])
    }

    func testTheListShowsTheWholeChange() {
        let diff = ReviewDiffParser.parse(patch("a.php") + patch("yarn.lock") + patch("b.php"))
        let plan = ReviewPlan(diff, budget: 60)
        let list = ReviewPlan.list(diff, batch: plan.batches[1], skipped: plan.skipped)
        XCTAssertEqual(list, """
        CHANGED FILES (3 in all, * = in this batch)
        * b.php: modified, +1 −1
          a.php: modified, +1 −1
          yarn.lock: modified, +1 −1 (lock file, not shown)
        """)
    }

    /// A second review reads what changed since the first one; the rest counts as read.
    func testOnlyTheNewPartIsReadAgain() {
        let diff = ReviewDiffParser.parse(patch("a.php") + patch("b.php", hunks: "@@ -1 +1 @@\n-a\n+b\n@@ -9 +9 @@\n-c\n+new\n"))
        let since = ReviewDiffParser.parse(patch("b.php", hunks: "@@ -9 +9 @@\n-c\n+new\n"))
        let plan = ReviewPlan(diff, reading: since, budget: 10_000)
        XCTAssertEqual(plan.batches.map(\.files), [["b.php"]])
        XCTAssertTrue(plan.batches[0].text.contains("new"))
        XCTAssertFalse(plan.batches[0].text.contains("1 + b"))
        XCTAssertEqual(plan.unchanged.map(\.path), ["a.php"])
        XCTAssertEqual(plan.files.map(\.deletions), [2], "its counts are the whole file's")
    }
}
