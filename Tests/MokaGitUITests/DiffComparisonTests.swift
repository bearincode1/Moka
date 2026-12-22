import XCTest
import MokaGit
@testable import MokaGitUI

final class DiffComparisonTests: XCTestCase {
    private func compare(_ old: String, _ new: String, ignoringWhitespace: Bool = false) -> DiffComparison {
        DiffComparison(old: old, new: new, ignoringWhitespace: ignoringWhitespace)
    }
    private func words(_ lines: [DiffLine], _ text: String) -> [String]? {
        lines.first { $0.text == text }.map { line in
            line.spans.map { (line.text as NSString).substring(with: NSRange($0)) }
        }
    }

    // MARK: Rows

    func testSideBySideRowsAlignAndCarryLineNumbers() {
        let d = compare("a\nb\nc\n", "a\nB\nc\nd\n").layout(.sideBySide)
        XCTAssertEqual(d.left.count, d.right.count)
        XCTAssertEqual(d.left.map(\.old), [0, 1, 2, nil])
        XCTAssertEqual(d.right.map(\.new), [0, 1, 2, 3])
        XCTAssertEqual(d.left.map(\.kind), [.same, .removed, .same, .filler])
        XCTAssertEqual(d.right.map(\.kind), [.same, .added, .same, .added])
        XCTAssertEqual(d.hunks, [1..<2, 3..<4])
    }

    func testUnifiedListsRemovedThenAdded() {
        let d = compare("a\nb\nc\n", "a\nx\ny\nc\n").layout(.unified)
        XCTAssertEqual(d.left.map(\.text), ["a", "b", "x", "y", "c"])
        XCTAssertEqual(d.left.map(\.kind), [.same, .removed, .added, .added, .same])
        XCTAssertEqual(d.left.map(\.old), [0, 1, nil, nil, 2])
        XCTAssertEqual(d.left.map(\.new), [0, nil, 1, 2, 3])
        XCTAssertEqual(d.hunks, [1..<4])
        XCTAssertTrue(d.right.isEmpty)
    }

    func testLinesArePairedWithTheirOwnNewVersion() {
        let d = compare("start\nfoo()\nend\n", "start\n// note\nfoo(1)\nend\n").layout(.sideBySide)
        XCTAssertEqual(d.left.map(\.text), ["start", "", "foo()", "end"])
        XCTAssertEqual(d.right.map(\.text), ["start", "// note", "foo(1)", "end"])
        XCTAssertEqual(d.left.map(\.kind), [.same, .filler, .removed, .same])
        XCTAssertEqual(words(d.right, "foo(1)"), ["1"])
        XCTAssertEqual(words(d.right, "// note"), [])
    }

    func testLinesWithNothingInCommonShareARowWithoutMarkedWords() {
        let d = compare("a\nlet total = 1\nz\n", "a\nreturn false\nz\n").layout(.sideBySide)
        XCTAssertEqual(d.left.count, 3)
        XCTAssertEqual(d.left[1].kind, .removed)
        XCTAssertEqual(d.right[1].kind, .added)
        XCTAssertEqual(d.left[1].spans, [])
        XCTAssertEqual(d.right[1].spans, [])
    }

    func testABlockOfManyLinesIsStillPaired() {
        let old = (0..<900).map { "let value\($0) = make(\($0))" }
        let new = old.map { $0.replacingOccurrences(of: "make", with: "build") }
        let start = Date()
        let d = compare(old.joined(separator: "\n"), new.joined(separator: "\n")).layout(.sideBySide)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        XCTAssertEqual(d.left.count, 900)
        XCTAssertEqual(words(d.right, new[450]), ["build"])
    }

    // MARK: Words

    func testEveryDifferingWordIsMarked() {
        let d = compare("f(a, x, b)\n", "f(c, x, d)\n").layout(.sideBySide)
        XCTAssertEqual(words(d.left, "f(a, x, b)"), ["a", "b"])
        XCTAssertEqual(words(d.right, "f(c, x, d)"), ["c", "d"])
        let one = compare("let x = 1\n", "let x = 1 + y\n").layout(.unified)
        XCTAssertEqual(words(one.left, "let x = 1"), [])
        XCTAssertEqual(words(one.left, "let x = 1 + y"), [" + y"])
        let whole = compare("return fooBar(1)\n", "return fooBaz(1)\n").layout(.unified)
        XCTAssertEqual(words(whole.left, "return fooBar(1)"), ["fooBar"], "whole words, not letters")
        let accents = compare("título: niño 👩‍👩‍👧 a\n", "título: niña 👩‍👩‍👧 a\n").layout(.unified)
        XCTAssertEqual(words(accents.left, "título: niña 👩‍👩‍👧 a"), ["niña"])
    }

    func testNeighbouringWordsAreOneMark() {
        let d = compare("say the old words now please\n", "say some new things now please\n").layout(.sideBySide)
        XCTAssertEqual(words(d.right, "say some new things now please"), ["some new things"])
    }

    // MARK: Line breaks

    func testAMissingLastNewlineIsShown() {
        for mode in [FileDiffView.Mode.sideBySide, .unified] {
            let d = compare("a\nb\n", "a\nb").layout(mode)
            XCTAssertEqual(d.hunks.count, 1)
            let lines = d.left + d.right
            XCTAssertEqual(lines.filter { $0.note == DiffComparison.noNewline }.map(\.new), [1], "\(mode)")
            XCTAssertEqual(lines.first { $0.kind == .removed }?.note, nil)
        }
        let same = compare("a\nb", "a\nB").layout(.sideBySide)
        XCTAssertEqual([same.left.last?.note, same.right.last?.note], [DiffComparison.noNewline, DiffComparison.noNewline])
    }

    func testAConvertedFileShowsItsRealChangesAndSaysWhatHappened() {
        let c = compare("a\r\nb\r\nc\r\n", "a\nB\nc\n")
        XCTAssertEqual(c.layout(.unified).left.map(\.text), ["a", "b", "B", "c"])
        XCTAssertEqual(c.endings.map { [$0.old, $0.new] }, [.windows, .unix])
        XCTAssertEqual(c.statusWithoutChanges, "No differences")
        let only = compare("a\r\nb\r\n", "a\nb\n")
        XCTAssertTrue(only.hunks.isEmpty)
        XCTAssertEqual(only.statusWithoutChanges, "Only line endings differ (CRLF → LF)")
        XCTAssertNil(compare("a\r\nb\r\n", "a\r\nc\r\n").endings)
    }

    func testAStrayLineEndingIsNamed() {
        let d = compare("a\nb\nc\n", "a\nb\r\nc\n").layout(.unified)
        XCTAssertEqual(d.left.map(\.text), ["a", "b", "b", "c"])
        XCTAssertEqual(d.left.map(\.note), [nil, nil, "CRLF", nil])
    }

    func testIgnoringWhitespace() {
        XCTAssertEqual(compare("a\n\tb\n", "a\n    b\n").hunks.count, 1)
        let c = compare("a\n\tb\n", "a\n    b\n", ignoringWhitespace: true)
        XCTAssertTrue(c.hunks.isEmpty)
        XCTAssertEqual(c.statusWithoutChanges, "Only whitespace differs")
        XCTAssertEqual(c.layout(.sideBySide).left.map(\.text), ["a", "\tb"], "each side keeps its own text")
        XCTAssertEqual(c.layout(.sideBySide).right.map(\.text), ["a", "    b"])
        let word = compare("  foo(a)\n", "\tfoo( b )\n", ignoringWhitespace: true).layout(.unified)
        XCTAssertEqual(words(word.left, "\tfoo( b )"), ["b"])
        XCTAssertEqual(compare("a\n", "a\n").statusWithoutChanges, "No differences")
    }

    // MARK: Unchanged lines

    private func long(changing: Set<Int>, of count: Int = 100) -> DiffComparison {
        let old = (0..<count).map { "line \($0)" }
        let new = old.enumerated().map { changing.contains($0.offset) ? $0.element + " changed" : $0.element }
        return compare(old.joined(separator: "\n") + "\n", new.joined(separator: "\n") + "\n")
    }

    func testLongUnchangedPartsFold() {
        let c = long(changing: [40, 80])
        for mode in [FileDiffView.Mode.sideBySide, .unified] {
            let d = c.layout(mode, folding: true)
            let folds = d.left.compactMap(\.hidden)
            XCTAssertEqual(folds.map(\.new), [0..<37, 44..<77, 84..<100], "\(mode): three lines stay around each change")
            XCTAssertEqual(d.left.first { $0.hidden != nil }?.text, "37 unchanged lines")
            XCTAssertEqual(d.hunks.count, 2)
            for hunk in d.hunks { XCTAssertTrue(d.left[hunk].contains { $0.kind == .removed }) }
            if mode == .sideBySide { XCTAssertEqual(d.right.map(\.hidden), d.left.map(\.hidden)) }

            let opened = c.layout(mode, folding: true, opened: [44])
            XCTAssertEqual(opened.left.compactMap(\.hidden).map(\.new), [0..<37, 84..<100])
            XCTAssertEqual(opened.left.count, d.left.count - 1 + 33)
        }
    }

    func testShortOrOnlyUnchangedPartsDoNotFold() {
        XCTAssertFalse(long(changing: [5, 14], of: 20).layout(.unified, folding: true).left.contains { $0.hidden != nil },
                       "hiding two lines would save nothing")
        XCTAssertEqual(long(changing: []).layout(.unified, folding: true).left.count, 100, "a file without changes is shown as it is")
        XCTAssertFalse(long(changing: [40]).layout(.unified).left.contains { $0.hidden != nil })
    }
}
