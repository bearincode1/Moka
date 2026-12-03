import XCTest
import IDEmCore
@testable import IDEmSyntax

final class SwiftLexerTests: XCTestCase {
    func hl(_ text: String) -> (SyntaxHighlighter, NSString) {
        let h = SyntaxHighlighter(language: .swift)
        let ns = text as NSString
        h.reset(text: ns)
        return (h, ns)
    }
    func kinds(_ h: SyntaxHighlighter, _ ns: NSString) -> [(String, TokenKind)] {
        h.tokens(in: NSRange(location: 0, length: ns.length)).map { (ns.substring(with: $0.range), $0.kind) }
    }
    func has(_ k: [(String, TokenKind)], _ s: String, _ kind: TokenKind, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(k.contains { $0.0 == s && $0.1 == kind }, "missing \(s) as \(kind) in \(k)", file: file, line: line)
    }
    func lacks(_ k: [(String, TokenKind)], _ s: String, _ kind: TokenKind, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(k.contains { $0.0 == s && $0.1 == kind }, "unexpected \(s) as \(kind) in \(k)", file: file, line: line)
    }
    func lex(_ text: String) -> [(String, TokenKind)] { let (h, ns) = hl(text); return kinds(h, ns) }

    func testDetection() {
        XCTAssertEqual(Language.detect(path: "/a/b/Foo.swift"), .swift)
        XCTAssertEqual(Language.detect(path: "/a/Package.swift"), .swift)
        XCTAssertEqual(Language.swift.lspIdentifier, "swift")
        XCTAssertEqual(Language.swift.displayName, "Swift")
        XCTAssertEqual(Language.swift.lineComment, "//")
    }

    func testKeywordsTypesFunctions() {
        let k = lex("public struct Foo: Codable {\n  let x = 1\n  func bar(_ a: Int) async throws -> String { return baz(a) }\n}\n")
        has(k, "public", .keyword); has(k, "struct", .keyword); has(k, "Foo", .type); has(k, "Codable", .type)
        has(k, "let", .keyword); has(k, "func", .keyword); has(k, "bar", .function); has(k, "async", .keyword)
        has(k, "throws", .keyword); has(k, "Int", .type); has(k, "return", .keyword); has(k, "baz", .function)
    }

    func testContextualKeywords() {
        let k = lex("actor A {}\nvar body: some View { x }\nlet any = 1\nvar v: Int { get { 1 } set { } }\nxs.set(1)\nf(.none)\n")
        has(k, "actor", .keyword); has(k, "some", .keyword)
        lacks(k, "any", .keyword)          // used as an identifier
        has(k, "get", .keyword); has(k, "set", .keyword)
        has(k, "set", .function)           // member call after '.'
        lacks(k, "none", .keyword)
    }

    func testConstantsAndSelf() {
        let k = lex("let a = true; let b: Bool? = nil; self.x = Self.y\n")
        has(k, "true", .constant); has(k, "nil", .constant); has(k, "self", .keyword); has(k, "Self", .keyword)
    }

    func testAttributesAndDirectives() {
        let k = lex("@MainActor final class V {}\n@available(macOS 14, *) func f() {}\n#if DEBUG\n#else\n#endif\nif #available(macOS 14, *) {}\n")
        has(k, "@MainActor", .annotation); has(k, "@available", .annotation)
        has(k, "#if", .keyword); has(k, "#else", .keyword); has(k, "#endif", .keyword); has(k, "#available", .keyword)
        has(k, "final", .keyword)
    }

    func testComments() {
        let k = lex("// hi\n/// doc\nlet x = 1 // trail\n")
        has(k, "// hi", .comment); has(k, "/// doc", .comment); has(k, "// trail", .comment)
        has(k, "let", .keyword)
    }

    func testNestedBlockCommentAcrossLines() {
        let src = "a /* one /* two */ still\nstill /* three */ comment\n*/ let x = 1\n"
        let k = lex(src)
        let comments = k.filter { $0.1 == .comment }.map { $0.0 }.joined()
        XCTAssertTrue(comments.contains("still"), "\(k)")
        XCTAssertTrue(comments.contains("three"), "\(k)")
        has(k, "let", .keyword)
        XCTAssertEqual(k.filter { $0.0 == "let" && $0.1 == .keyword }.count, 1)
    }

    func testNumbers() {
        let k = lex("let a = 1_000_000\nlet b = 0xFF_ff\nlet c = 3.14e-2\nlet d = 0b1010_0101\nlet e = 0o777\nlet r = 1..<5\n")
        has(k, "1_000_000", .number); has(k, "0xFF_ff", .number); has(k, "3.14e-2", .number)
        has(k, "0b1010_0101", .number); has(k, "0o777", .number); has(k, "1", .number); has(k, "5", .number)
    }

    func testStringsAndEscapes() {
        let k = lex(#"let s = "hi \n there \u{1F600}""# + "\n")
        XCTAssertTrue(k.contains { $0.1 == .string && $0.0.contains("hi") })
        has(k, "\\n", .escape); has(k, "\\u{1F600}", .escape)
    }

    func testInterpolation() {
        let k = lex(#"let s = "a \(foo(1, "q \(bar)")) b" ; let z = 2"#)
        has(k, "\\(", .escape)
        XCTAssertTrue(k.contains { $0.1 == .string && $0.0.contains("a ") })
        XCTAssertTrue(k.contains { $0.1 == .string && $0.0.contains(" b") })
        has(k, "foo", .function); has(k, "1", .number)
        has(k, "let", .keyword)       // lexing recovered after the string
        has(k, "2", .number)
    }

    func testRawStrings() {
        let k = lex(##"let r = #"say "hi" \n \#(x) \(not)"# ; let q = 7"##)
        XCTAssertTrue(k.contains { $0.1 == .string && $0.0.contains(#"say "hi""#) }, "\(k)")
        // `\n` is literal in a raw string, `\#(` interpolates
        lacks(k, "\\n", .escape)
        has(k, "\\#(", .escape)
        has(k, "7", .number)
        let k2 = lex(###"let r = ##"a "# b"## ; let q = 9"###)
        XCTAssertTrue(k2.contains { $0.1 == .string && $0.0.contains("a \"# b") }, "\(k2)")
        has(k2, "9", .number)
    }

    func testMultilineString() {
        let src = "let s = \"\"\"\n  hello \"quoted\" world\n  let not = 1\n  \\(value)\n  \"\"\"\nlet after = 5\n"
        let k = lex(src)
        XCTAssertTrue(k.contains { $0.1 == .string && $0.0.contains("let not = 1") }, "\(k)")
        lacks(k, "not", .keyword)
        has(k, "\\(", .escape)
        has(k, "5", .number)
        // the `let` on the last line is a keyword again
        XCTAssertEqual(k.filter { $0.0 == "let" && $0.1 == .keyword }.count, 2, "\(k)")
    }

    func testMultilineInterpolationSpanningLines() {
        let src = "let s = \"\"\"\n  a \\(\n    compute(1)\n  ) b\n  \"\"\"\nlet z = 3\n"
        let k = lex(src)
        has(k, "compute", .function); has(k, "1", .number); has(k, "3", .number)
    }

    func testFuncNameAndGenerics() {
        let k = lex("func map<T>(_ f: (Int) -> T) -> [T] {}\nenum Kind { case a }\nextension Array where Element: Equatable {}\n")
        has(k, "map", .function); has(k, "Kind", .type); has(k, "Array", .type); has(k, "Element", .type)
        has(k, "where", .keyword); has(k, "extension", .keyword)
    }

    func testIncrementalEditMatchesFullLex() {
        let base = "let a = 1\nlet s = \"x\"\nfunc f() {}\n"
        let (h, _) = hl(base)
        // open a multi-line string on line 2: later lines must become string
        let edited = "let a = 1\nlet s = \"\"\"\nfunc f() {}\n"
        let ns = edited as NSString
        _ = h.edit(text: ns, editedRange: NSRange(location: 19, length: 1), changeInLength: 0)
        let inc = kinds(h, ns).map { "\($0.0)|\($0.1)" }
        let (h2, ns2) = hl(edited)
        XCTAssertEqual(inc, kinds(h2, ns2).map { "\($0.0)|\($0.1)" })
        XCTAssertTrue(kinds(h, ns).contains { $0.1 == .string && $0.0.contains("func f()") })
        // and closing it again restores code highlighting
        let ns3 = base as NSString
        _ = h.edit(text: ns3, editedRange: NSRange(location: 19, length: 1), changeInLength: 0)
        let (h3, ns33) = hl(base)
        XCTAssertEqual(kinds(h, ns3).map { "\($0.0)|\($0.1)" }, kinds(h3, ns33).map { "\($0.0)|\($0.1)" })
    }

    func testNestedCommentIncremental() {
        let src = "/* a /* b */\nlet x = 1\n*/\nlet y = 2\n"
        let k = lex(src)
        XCTAssertEqual(k.filter { $0.0 == "let" && $0.1 == .keyword }.count, 1, "\(k)")
        has(k, "2", .number)
    }

    func testBraceFolding() {
        let src = "struct A {\n  func f() {\n    let s = \"}\"\n    // }\n  }\n}\n"
        let (h, ns) = hl(src)
        var starts = [0]
        for (i, c) in (src as NSString as String).utf16.enumerated() where c == 10 && i + 1 < ns.length { starts.append(i + 1) }
        let toks = h.tokens(in: NSRange(location: 0, length: ns.length))
        let r = FoldComputer.regions(text: ns, tokens: toks, lineStarts: starts, language: .swift)
        XCTAssertEqual(r.map { [$0.startLine, $0.endLine] }, [[0, 5], [1, 4]])
    }
}
