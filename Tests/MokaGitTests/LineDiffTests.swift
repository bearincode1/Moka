import XCTest
@testable import MokaGit
import MokaCore

final class LineDiffTests: XCTestCase {
    private func compare(_ old: String, _ new: String, ignoringWhitespace: Bool = false) -> [LineDiff.Hunk] {
        LineDiff.compare(old: DiffText(old), new: DiffText(new), ignoringWhitespace: ignoringWhitespace)
    }

    /// What a diff keeps unchanged, checked for being the same on both sides.
    private func unchanged<T: Equatable>(_ hunks: [LineDiff.Hunk], _ a: [T], _ b: [T]) -> Int? {
        var i = 0, j = 0, same = 0
        for h in hunks + [LineDiff.Hunk(old: a.count..<a.count, new: b.count..<b.count)] {
            guard h.old.lowerBound >= i, h.new.lowerBound >= j,
                  Array(a[i..<h.old.lowerBound]) == Array(b[j..<h.new.lowerBound]) else { return nil }
            same += h.old.lowerBound - i
            i = h.old.upperBound; j = h.new.upperBound
        }
        return same
    }

    private func longestCommon(_ a: [Int], _ b: [Int]) -> Int {
        var row = [Int](repeating: 0, count: b.count + 1)
        for x in a {
            var diagonal = 0
            for (j, y) in b.enumerated() { (diagonal, row[j + 1]) = (row[j + 1], x == y ? diagonal + 1 : max(row[j + 1], row[j])) }
        }
        return row[b.count]
    }

    func testTheDiffIsTheShortestOne() {
        var random = SplitMix(seed: 7)
        for round in 0..<3000 {
            let kinds = Int.random(in: 1...6, using: &random)
            func some() -> [Int] { (0..<Int.random(in: 0...14, using: &random)).map { _ in Int.random(in: 0..<kinds, using: &random) } }
            let a = some(), b = some()
            let hunks = LineDiff.hunks(old: a, new: b)
            XCTAssertEqual(unchanged(hunks, a, b), longestCommon(a, b), "round \(round): \(a) → \(b): \(hunks)")
            for (h, next) in zip(hunks, hunks.dropFirst()) { XCTAssertLessThan(h.old.upperBound, next.old.lowerBound) }
        }
    }

    func testFarApartVersionsAreStillAValidDiffAndFast() {
        var random = SplitMix(seed: 11)
        // The same few lines over and over, in another order: the worst case for the search.
        let a = (0..<20_000).map { _ in Int.random(in: 0..<40, using: &random) }
        let b = (0..<20_000).map { _ in Int.random(in: 0..<40, using: &random) }
        let start = Date()
        let hunks = LineDiff.hunks(old: a, new: b)
        XCTAssertLessThan(Date().timeIntervalSince(start), 20)
        XCTAssertGreaterThan(unchanged(hunks, a, b) ?? -1, 2000)
    }

    func testTwoEditsInALongFileStayTwoSmallChanges() {
        let old = (0..<6000).map { "line \($0 % 700)" }
        var new = old
        new.insert("inserted", at: 10)
        new[5900] = "changed"
        XCTAssertEqual(compare(old.joined(separator: "\n") + "\n", new.joined(separator: "\n") + "\n"),
                       [.init(old: 10..<10, new: 10..<11), .init(old: 5899..<5900, new: 5900..<5901)])
    }

    func testAnAddedBlockIsShownWhole() {
        let old = "func a() {\n    x()\n}\n\nfunc c() {\n    z()\n}\n"
        let new = "func a() {\n    x()\n}\n\nfunc b() {\n    y()\n}\n\nfunc c() {\n    z()\n}\n"
        XCTAssertEqual(compare(old, new), [.init(old: 4..<4, new: 4..<8)], "from its first line to the blank one after it")
        XCTAssertEqual(compare(new, old), [.init(old: 4..<8, new: 4..<4)])
        // At the end of the enclosing block there is no blank line to go by: the closing brace stays outside.
        let inner = "class A {\n    func a() {\n        x()\n    }\n}\n"
        let grown = "class A {\n    func a() {\n        x()\n    }\n    func b() {\n        y()\n    }\n}\n"
        XCTAssertEqual(compare(inner, grown), [.init(old: 4..<4, new: 4..<7)])
    }

    func testWindowsLineEndings() {
        XCTAssertEqual(DiffText("a\r\nb\r\n").lines, ["a", "b"])
        XCTAssertEqual(DiffText("a\r\nb\r\n").ending, .windows)
        XCTAssertEqual(DiffText("a\nb\n").ending, .unix)
        XCTAssertNil(DiffText("a").ending)
        XCTAssertEqual(GitRepository.lineChanges(old: "a\r\nb\r\nc\r\n", new: "a\r\nB\r\nc\r\n"),
                       [LineChange(line: 1, count: 1, kind: .modified)])
        // A whole file converted: only the lines that really changed.
        XCTAssertEqual(compare("a\r\nb\r\nc\r\n", "a\nB\nc\n"), [.init(old: 1..<2, new: 1..<2)])
        // One stray line ending in a file that keeps its own is a change of that line, as git shows it.
        XCTAssertEqual(compare("a\nb\nc\n", "a\nb\r\nc\n"), [.init(old: 1..<2, new: 1..<2)])
    }

    func testTheMissingLastNewlineIsAChange() {
        XCTAssertTrue(DiffText("a\n").endsWithNewline)
        XCTAssertFalse(DiffText("a").endsWithNewline)
        XCTAssertTrue(DiffText("").lines.isEmpty)
        XCTAssertEqual(compare("a\nb\n", "a\nb"), [.init(old: 1..<2, new: 1..<2)])
        XCTAssertEqual(compare("a", "a\nb\n"), [.init(old: 0..<1, new: 0..<2)])
        XCTAssertEqual(compare("a", "a"), [])
    }

    func testIgnoringWhitespace() {
        XCTAssertEqual(compare("a\n  b\nc\n", "a\n\tb \nc", ignoringWhitespace: true), [])
        XCTAssertEqual(compare("a b\nc\n", "ab\nd\n", ignoringWhitespace: true), [.init(old: 1..<2, new: 1..<2)])
        XCTAssertEqual(compare("a\nb\n", "a\n\nb\n", ignoringWhitespace: true), [.init(old: 1..<1, new: 1..<2)], "a new blank line is still a line")
    }

    /// Text that looks the same but is stored in other bytes is a change for git.
    func testLinesAreComparedByTheirBytes() {
        XCTAssertEqual(compare("caf\u{e9}\n", "cafe\u{301}\n"), [.init(old: 0..<1, new: 0..<1)])
    }
}

struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}
