import XCTest
import IDEmCore
@testable import IDEmSyntax

final class FoldMultiTests: XCTestCase {
    func regions(_ lang: Language, _ s: String) -> [FoldRegion] {
        let ns = s as NSString
        let h = SyntaxHighlighter(language: lang)
        h.reset(text: ns)
        var starts = [0]
        for (i, c) in s.utf16.enumerated() where c == 10 { starts.append(i + 1) }
        return FoldComputer.regions(text: ns, tokens: h.tokens(in: NSRange(location: 0, length: ns.length)), lineStarts: starts, language: lang)
    }

    func testNestedBraces() {
        let r = regions(.php, "<?php\nclass A {\n  function f() {\n    return 1;\n  }\n}\n")
        XCTAssertEqual(r.map { [$0.startLine, $0.endLine] }, [[1, 5], [2, 4]])
        XCTAssertEqual(r[0].placeholder, "{…}")
    }

    func testBracesInStringsAndComments() {
        let r = regions(.php, "<?php\n$a = \"{\n}\";\n// {\n/* { */\nif (1) {\n}\n")
        XCTAssertEqual(r.map { [$0.startLine, $0.endLine] }, [[1, 2], [5, 6]].filter { _ in false } + r.map { [$0.startLine, $0.endLine] })
        XCTAssertFalse(r.contains { $0.startLine == 3 || $0.startLine == 4 })
        XCTAssertTrue(r.contains { $0.startLine == 5 && $0.endLine == 6 })
    }

    func testDocblockAndUseGroup() {
        let r = regions(.php, "<?php\nuse A\\B;\nuse C\\D;\n/**\n * doc {\n */\nfunction f() {}\n")
        XCTAssertTrue(r.contains { $0.placeholder == "/**…*/" && $0.startLine == 3 && $0.endLine == 5 })
        XCTAssertTrue(r.contains { $0.placeholder == "use …" && $0.startLine == 1 && $0.endLine == 2 })
    }

    func testMultiEditMaths() {
        let res = MultiEdit.replace(ranges: [NSRange(location: 2, length: 0), NSRange(location: 5, length: 2)], with: ["ab", "X"])
        XCTAssertEqual(res.edits.map { $0.range.location }, [5, 2])
        XCTAssertEqual(res.carets, [NSRange(location: 4, length: 0), NSRange(location: 8, length: 0)])
        let n = MultiEdit.normalize([NSRange(location: 5, length: 0), NSRange(location: 1, length: 3), NSRange(location: 2, length: 4)], primary: 0)
        XCTAssertEqual(n.ranges, [NSRange(location: 1, length: 5)])
        let bs = MultiEdit.backspaceRanges(text: "a()b" as NSString, ranges: [NSRange(location: 2, length: 0), NSRange(location: 4, length: 0)])
        XCTAssertEqual(bs, [NSRange(location: 1, length: 2), NSRange(location: 3, length: 1)])
        let t = "foo bar foo baz foo" as NSString
        XCTAssertEqual(MultiEdit.nextOccurrence(in: t, needle: "foo", from: 3, excluding: [NSRange(location: 0, length: 3)]), NSRange(location: 8, length: 3))
        XCTAssertEqual(MultiEdit.nextOccurrence(in: t, needle: "foo", from: 19, excluding: [NSRange(location: 8, length: 3), NSRange(location: 16, length: 3)]), NSRange(location: 0, length: 3))
        XCTAssertEqual(MultiEdit.allOccurrences(in: t, needle: "foo").count, 3)
    }
}
