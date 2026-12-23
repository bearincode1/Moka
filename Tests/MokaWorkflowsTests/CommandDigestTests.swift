import XCTest
@testable import MokaWorkflows

/// What a step that ran the test command hands on: one line when it passes, a short digest when it fails.
final class CommandDigestTests: XCTestCase {
    private func digest(_ output: String, exit: Int32 = 1, timedOut: Bool = false, command: String = "make test") -> String {
        CommandDigest.make(command: command, exitCode: exit, timedOut: timedOut, timeoutSec: 1800, output: output)
    }

    private func lines(_ s: String) -> [String] { s.components(separatedBy: "\n") }

    func testPassedIsOneLine() {
        XCTAssertEqual(digest("Compiling…\nExecuted 120 tests, with 0 failures", exit: 0, command: "swift build && swift test"),
                       "passed (exit 0) · swift build && swift test")
    }

    func testSwiftTestFailure() throws {
        let output = (1...60).map { "Test Case '-[AppTests.T test\($0)]' passed (0.001 seconds)." }.joined(separator: "\n") + """

        Test Case '-[AppTests.SumTests testAdd]' started.
        /repo/Tests/AppTests/SumTests.swift:12: error: -[AppTests.SumTests testAdd] : XCTAssertEqual failed: ("3") is not equal to ("4")
        Test Case '-[AppTests.SumTests testAdd]' failed (0.002 seconds).
        Test Suite 'SumTests' failed at 2026-12-09 10:00:00.000.
        \t Executed 61 tests, with 1 failure (0 unexpected) in 0.120 (0.130) seconds
        Test Suite 'All tests' failed at 2026-12-09 10:00:00.000.
        \t Executed 61 tests, with 1 failure (0 unexpected) in 0.120 (0.130) seconds
        """
        let d = digest(output, command: "swift test")
        let l = lines(d)
        XCTAssertEqual(l[0], "failed (exit 1) · swift test")
        XCTAssertEqual(l[1], "/repo/Tests/AppTests/SumTests.swift:12: error: -[AppTests.SumTests testAdd] : XCTAssertEqual failed: (\"3\") is not equal to (\"4\")")
        XCTAssertEqual(failureSection(d).filter { $0.hasPrefix("Executed 61 tests") }.count, 1, "a failure line is listed once")
        XCTAssertFalse(l.contains { $0.contains("test1]' passed") }, "passing lines are not failures")
        let tail = try XCTUnwrap(l.firstIndex(of: "Last lines:"))
        XCTAssertEqual(l.count - tail - 1, 20, "then the last 20 lines")
        XCTAssertTrue(d.hasSuffix("with 1 failure (0 unexpected) in 0.120 (0.130) seconds"))
    }

    func testJestFailure() {
        let output = """
        PASS src/a.test.js
        FAIL src/sum.test.js
          ● sum › adds two numbers

            expect(received).toBe(expected) // Object.is equality

            Expected: 3
            Received: 4

              at Object.<anonymous> (src/sum.test.js:4:17)

        Tests:       1 failed, 2 passed, 3 total
        """
        let f = failureSection(digest(output, command: "npm test"))
        XCTAssertEqual(f, ["FAIL src/sum.test.js", "● sum › adds two numbers", "Tests:       1 failed, 2 passed, 3 total"])
    }

    func testPytestFailure() {
        let output = """
        ============================= test session starts ==============================
        tests/test_sum.py .F.                                                     [100%]
        =================================== FAILURES ===================================
        __________________________________ test_add ____________________________________
            def test_add():
        >       assert add(1, 2) == 4
        E       assert 3 == 4
        tests/test_sum.py:5: AssertionError
        =========================== short test summary info ============================
        FAILED tests/test_sum.py::test_add - assert 3 == 4
        ========================= 1 failed, 2 passed in 0.03s ==========================
        """
        let f = failureSection(digest(output, command: "pytest"))
        XCTAssertTrue(f.contains("E       assert 3 == 4"), "\(f)")
        XCTAssertTrue(f.contains("FAILED tests/test_sum.py::test_add - assert 3 == 4"))
        XCTAssertTrue(f.contains("tests/test_sum.py:5: AssertionError"))
        XCTAssertFalse(f.contains { $0.contains("test session starts") })
    }

    func testPHPUnitFailure() {
        let output = """
        PHPUnit 10.5.0 by Sebastian Bergmann and contributors.

        .F.                                                                 3 / 3 (100%)

        There was 1 failure:

        1) Tests\\SumTest::testAdd
        Failed asserting that 4 is identical to 3.

        /app/tests/SumTest.php:9

        FAILURES!
        Tests: 3, Assertions: 3, Failures: 1.
        """
        let f = failureSection(digest(output, command: "vendor/bin/phpunit"))
        XCTAssertEqual(f, ["There was 1 failure:", "Failed asserting that 4 is identical to 3.", "FAILURES!",
                           "Tests: 3, Assertions: 3, Failures: 1."])
    }

    func testNoFailuresIsNotAFailure() {
        let f = failureSection(digest("Executed 10 tests, with 0 failures (0 unexpected)\nno errors found\nlinker command failed"))
        XCTAssertEqual(f, ["linker command failed"])
    }

    /// Passing tests with a failure word in their name must not push the real failures out.
    func testPassingLinesAreNotFailures() {
        let output = """
        ✓ shows an error when the code is invalid (3 ms)
        ✔ Test "throws an exception" passed after 0.001 seconds.
        PASS src/error.test.js
        ok 12 - returns an error for no input
        --- PASS: TestFatal (0.00s)
        Test Case '-[AppTests.T test_error_shown]' started.
        Test Case '-[AppTests.T fails on error]' passed (0.001 seconds).
        ✗ adds two numbers
        3 failed, 10 passed (1.2m)
        not ok 13 - adds
        """
        let f = failureSection(digest(output))
        XCTAssertEqual(f, ["✗ adds two numbers", "3 failed, 10 passed (1.2m)", "not ok 13 - adds"])
    }

    func testAFailureFarFromTheEndIsKept() {
        let output = "src/a.swift:3: error: wrong type\n" + (1...5000).map { "test \($0) passed" }.joined(separator: "\n")
        XCTAssertEqual(failureSection(digest(output)), ["src/a.swift:3: error: wrong type"])
    }

    func testTimedOut() {
        let output = (1...30).map { "line \($0)" }.joined(separator: "\n")
        let d = digest(output, exit: -1, timedOut: true)
        XCTAssertEqual(lines(d)[0], "timed out after 1800 s · make test")
        XCTAssertEqual(lines(d)[1], "Last lines:")
        XCTAssertEqual(lines(d).count, 22)
        XCTAssertEqual(lines(d).last, "line 30")
    }

    func testFailedWithNoOutput() {
        XCTAssertEqual(digest("", exit: 2), "failed (exit 2) · make test")
    }

    func testLongOutputIsCappedAt80LinesAnd4000Characters() {
        let many = (1...500).map { "error: problem number \($0) in a file with a long name somewhere in the tree" }
        let d = digest(many.joined(separator: "\n"))
        XCTAssertLessThanOrEqual(lines(d).count, 80)
        XCTAssertLessThanOrEqual(d.count, 4000)
        XCTAssertTrue(d.hasSuffix(many.last!), "the last lines are kept")
        XCTAssertTrue(lines(d).contains(many[0]), "the first failures are kept")

        let wide = String(repeating: "x", count: 3000)
        let d2 = digest([wide, wide, wide].joined(separator: "\n"))
        XCTAssertLessThanOrEqual(d2.count, 4000)
        XCTAssertTrue(d2.hasPrefix("failed (exit 1) · make test"))
    }

    /// The lines between the header and "Last lines:".
    private func failureSection(_ d: String) -> [String] {
        let l = lines(d)
        let end = l.firstIndex(of: "Last lines:") ?? l.count
        return Array(l[1..<end])
    }
}
