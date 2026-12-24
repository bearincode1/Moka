import XCTest
import MokaGit
@testable import MokaGitUI

final class PartialChangesTests: XCTestCase {
    private let old = "a\nb\nc\nd\ne\nf\ng\nh\n"
    private let new = "a\nB\nc\nd\ne\nf\nnew 1\nnew 2\ng\n"   // b changed, two lines added, h removed

    private func changes(_ old: String, _ new: String, staged: String) -> PartialChanges {
        PartialChanges(DiffComparison(old: old, new: new), old: old, new: new, staged: staged)
    }

    func testNothingAndEverythingInTheIndex() {
        let none = changes(old, new, staged: old), all = changes(old, new, staged: new)
        XCTAssertEqual(none.state, .none); XCTAssertEqual(all.state, .all)
        XCTAssertEqual(none.text, old); XCTAssertEqual(all.text, new)
        XCTAssertEqual(none.count, 3)
    }

    func testOneChangeGoesInAndIsReadBack() {
        var c = changes(old, new, staged: old)
        c.set(change: 0, to: true)
        XCTAssertEqual(c.text, "a\nB\nc\nd\ne\nf\ng\nh\n")
        XCTAssertEqual(c.state, .some)
        let read = changes(old, new, staged: c.text)
        XCTAssertEqual((0..<3).map { read.state(ofChange: $0) }, [.all, .none, .none])
        c.set(change: 0, to: false); c.set(change: 2, to: true)
        XCTAssertEqual(c.text, "a\nb\nc\nd\ne\nf\ng\n")
        XCTAssertEqual((0..<3).map { changes(old, new, staged: c.text).state(ofChange: $0) }, [.none, .none, .all])
    }

    func testSingleLines() {
        var c = changes(old, new, staged: old)
        c.set(old: nil, new: 7, to: true)   // "new 2"
        XCTAssertEqual(c.text, "a\nb\nc\nd\ne\nf\nnew 2\ng\nh\n")
        XCTAssertEqual(c.state(ofChange: 1), .some)
        let read = changes(old, new, staged: c.text)
        XCTAssertEqual(read.isIncluded(old: nil, new: 6), false)
        XCTAssertEqual(read.isIncluded(old: nil, new: 7), true)
        XCTAssertNil(read.isIncluded(old: 0, new: 0), "an unchanged line")
    }

    /// Two versions of a line go together, and each keeps its place among the others.
    func testAChangedLineStaysInItsPlace() {
        let old = "let one = 1\nlet two = 2\n", new = "let one = 11\nlet two = 22\n"
        var c = changes(old, new, staged: old)
        c.set(old: 0, new: nil, to: true)
        XCTAssertEqual(c.text, "let one = 11\nlet two = 2\n")
        c.set(old: 0, new: nil, to: false); c.set(old: nil, new: 1, to: true)
        XCTAssertEqual(c.text, "let one = 1\nlet two = 22\n")
    }

    func testNoNewlineAtTheEnd() {
        var c = changes("a\nb", "a\nb\nc\nd", staged: "a\nb")
        c.set(old: nil, new: 2, to: true)
        XCTAssertEqual(c.text, "a\nb\nc\n")
        c.set(change: 0, to: true)
        XCTAssertEqual(c.text, "a\nb\nc\nd")
        XCTAssertEqual(changes("a\nb", "a\nb\n", staged: "a\nb").state, .none)
        XCTAssertEqual(changes("a\nb", "a\nb\n", staged: "a\nb\n").state, .all)
    }

    /// Git may keep a file with other line endings than the disk has: that is no change of its own.
    func testLineEndingsThatGitConverts() {
        let disk = new.replacingOccurrences(of: "\n", with: "\r\n")
        XCTAssertEqual(changes(old, disk, staged: old).state, .none)
        XCTAssertEqual(changes(old, disk, staged: new).state, .all)
        var c = changes(old, disk, staged: old)
        c.set(change: 0, to: true)
        XCTAssertEqual(c.text, "a\nB\nc\nd\ne\nf\ng\nh\n")
        // Windows endings on both sides stay.
        let windows = old.replacingOccurrences(of: "\n", with: "\r\n")
        var w = changes(windows, disk, staged: windows)
        w.set(change: 0, to: true)
        XCTAssertEqual(w.text, "a\r\nB\r\nc\r\nd\r\ne\r\nf\r\ng\r\nh\r\n")
    }

    /// Staged, and then edited again: the index has neither version of that change.
    func testAnOlderVersionInTheIndex() {
        let c = changes(old, new, staged: "a\nBB\nc\nd\ne\nf\ng\n")
        XCTAssertEqual((0..<3).map { c.state(ofChange: $0) }, [.some, .none, .all])
        XCTAssertEqual(c.state, .some)
        XCTAssertTrue(c.isOutdated(change: 0))
        // The next click writes what the disk has now for it, and says so.
        var next = c
        next.set(change: 1, to: true)
        XCTAssertEqual(next.text, new)
        XCTAssertEqual(next.state, .all)
    }

    func testANewFileLineByLine() {
        var c = changes("", "x\ny\n", staged: "")
        XCTAssertEqual(c.state, .none)
        c.set(old: nil, new: 1, to: true)
        XCTAssertEqual(c.text, "y\n")
    }

    func testRepeatedLinesStayQuick() {
        let old = String(repeating: "x\n", count: 4000), new = String(repeating: "x\n", count: 9000)
        let staged = String(repeating: "x\n", count: 6000)
        let start = Date()
        let c = changes(old, new, staged: staged)
        XCTAssertEqual(c.text, staged)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }
}
