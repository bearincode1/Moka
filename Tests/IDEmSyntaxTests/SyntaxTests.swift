import XCTest
import IDEmCore
@testable import IDEmSyntax

final class SyntaxTests: XCTestCase {
    func hl(_ lang: Language, _ text: String) -> (SyntaxHighlighter, NSString) {
        let h = SyntaxHighlighter(language: lang)
        let ns = text as NSString
        h.reset(text: ns)
        return (h, ns)
    }
    func kinds(_ h: SyntaxHighlighter, _ ns: NSString) -> [(String, TokenKind)] {
        h.tokens(in: NSRange(location: 0, length: ns.length)).map { (ns.substring(with: $0.range), $0.kind) }
    }
    func has(_ k: [(String, TokenKind)], _ s: String, _ kind: TokenKind, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(k.contains { $0.0.contains(s) && $0.1 == kind }, "missing \(s) as \(kind) in \(k)", file: file, line: line)
    }

    func testPHPBasics() {
        let (h, ns) = hl(.php, "<?php\nfunction foo(int $a): string {\n  // hi\n  return \"x $a\" . 'y' . 42; /** @param int $a */\n}\n")
        let k = kinds(h, ns)
        has(k, "<?php", .tag); has(k, "function", .keyword); has(k, "foo", .function)
        has(k, "int", .type); has(k, "$a", .variable); has(k, "// hi", .comment)
        has(k, "return", .keyword); has(k, "42", .number); has(k, "'y'", .string); has(k, "@param", .annotation)
    }

    func testPHPHeredoc() {
        let (h, ns) = hl(.php, "<?php\n$x = <<<EOT\nHello $name\nclass\nEOT;\n$y = 1;\n")
        let k = kinds(h, ns)
        has(k, "class", .string); has(k, "$name", .variable)
        XCTAssertFalse(k.contains { $0.0 == "class" && $0.1 == .keyword })
        has(k, "$y", .variable)
    }

    func testHTMLWithPHP() {
        let (h, ns) = hl(.php, "<div class=\"a\"><?= $x ?></div>\n<?php if ($a): ?>\n<p>hi</p>\n<?php endif; ?>")
        let k = kinds(h, ns)
        has(k, "<div", .tag); has(k, "class", .attribute); has(k, "\"a\"", .string)
        has(k, "<?=", .tag); has(k, "$x", .variable); has(k, "?>", .tag); has(k, "if", .keyword)
        has(k, "<p", .tag); has(k, "endif", .keyword)
    }

    func testHTMLEmbedded() {
        let (h, ns) = hl(.html, "<script>let a = 1; // c\n</script>\n<style>a { color: #fff; }</style><!-- x -->")
        let k = kinds(h, ns)
        has(k, "let", .keyword); has(k, "// c", .comment); has(k, "color", .attribute); has(k, "#fff", .number)
        has(k, "<!-- x -->", .comment)
    }

    func testBlade() {
        let (h, ns) = hl(.blade, "@if($a)\n<p>{{ $name }}</p>{{-- c --}}\n@php\n$x = 1;\n@endphp\n@endif")
        let k = kinds(h, ns)
        has(k, "@if", .keyword); has(k, "$a", .variable); has(k, "{{", .tag); has(k, "$name", .variable)
        has(k, "{{-- c --}}", .comment); has(k, "$x", .variable); has(k, "@endphp", .keyword); has(k, "@endif", .keyword)
    }

    func testTwig() {
        let (h, ns) = hl(.twig, "{% if user %}<b>{{ user.name|upper }}</b>{% endif %}{# note #}")
        let k = kinds(h, ns)
        has(k, "{%", .tag); has(k, "if", .keyword); has(k, "upper", .function); has(k, "endif", .keyword)
        has(k, "{# note #}", .comment)
    }

    func testPythonTripleString() {
        let (h, ns) = hl(.python, "def f():\n    \"\"\"doc\n    more\n    \"\"\"\n    return None\n")
        let k = kinds(h, ns)
        has(k, "def", .keyword); has(k, "f", .function); has(k, "None", .constant)
        XCTAssertTrue(k.contains { $0.1 == .string && $0.0.contains("more") })
        has(k, "return", .keyword)
    }

    func testJSTemplateLiteral() {
        let (h, ns) = hl(.javascript, "const a = `x ${ foo(1) } y`;\nlet b = 2")
        let k = kinds(h, ns)
        has(k, "const", .keyword); has(k, "foo", .function); has(k, "1", .number); has(k, "let", .keyword)
        XCTAssertTrue(k.contains { $0.1 == .string && $0.0.hasPrefix("`x") })
    }

    func testOtherLanguagesSmoke() {
        let samples: [(Language, String, String, TokenKind)] = [
            (.json, "{\"a\": [1, true]}", "\"a\"", .attribute),
            (.yaml, "name: foo # c\nlist:\n  - 1\n", "name", .attribute),
            (.markdown, "# Title\n`code` and [l](http://x)\n```php\n<?php\n```\n", "# Title", .heading),
            (.xml, "<?xml version=\"1.0\"?><a b=\"c\"/>", "<a", .tag),
            (.shell, "if [ -f $X ]; then echo \"$HOME\"; fi # c", "$HOME", .variable),
            (.sql, "SELECT id FROM t WHERE x = 'a' -- c", "SELECT", .keyword),
            (.css, ".a:hover { margin: 0 auto; }", "margin", .attribute),
            (.typescript, "interface Foo { a: string }", "interface", .keyword),
        ]
        for (l, t, s, kind) in samples {
            let (h, ns) = hl(l, t)
            has(kinds(h, ns), s, kind)
        }
        let (h, ns) = hl(.plain, "abc")
        XCTAssertTrue(kinds(h, ns).isEmpty)
    }

    func apply(_ h: SyntaxHighlighter, _ s: NSMutableString, _ r: NSRange, _ rep: String) -> NSRange {
        s.replaceCharacters(in: r, with: rep)
        let ns = rep as NSString
        return h.edit(text: s, editedRange: NSRange(location: r.location, length: ns.length), changeInLength: ns.length - r.length)
    }

    func testIncrementalBlockComment() {
        let src = NSMutableString(string: "<?php\n$a = 1;\n$b = 2;\n$c = 3;\n")
        let h = SyntaxHighlighter(language: .php)
        h.reset(text: src)
        func varCount() -> Int { h.tokens(in: NSRange(location: 0, length: src.length)).filter { $0.kind == .variable }.count }
        XCTAssertEqual(varCount(), 3)
        // open a comment at start of line 2
        let changed = apply(h, src, NSRange(location: 6, length: 0), "/*")
        XCTAssertEqual(varCount(), 0)
        XCTAssertGreaterThan(changed.length, 6)
        XCTAssertTrue(h.tokens(in: NSRange(location: 0, length: src.length)).contains { $0.kind == .comment && $0.range.location >= src.range(of: "$c").location })
        // close it on line 2
        let idx = src.range(of: "1;").location + 2
        _ = apply(h, src, NSRange(location: idx, length: 0), " */")
        let k = h.tokens(in: NSRange(location: 0, length: src.length)).filter { $0.kind == .variable }.map { src.substring(with: $0.range) }
        XCTAssertEqual(k, ["$b", "$c"])
        // matches a fresh lex
        let fresh = SyntaxHighlighter(language: .php)
        fresh.reset(text: src)
        XCTAssertEqual(fresh.tokens(in: NSRange(location: 0, length: src.length)), h.tokens(in: NSRange(location: 0, length: src.length)))
    }

    func testIncrementalNewlinesAndDeletes() {
        let src = NSMutableString(string: "<?php\n$a = 'x';\n$b = \"y\";\n")
        let h = SyntaxHighlighter(language: .php)
        h.reset(text: src)
        _ = apply(h, src, NSRange(location: 12, length: 0), "\n\n")
        _ = apply(h, src, NSRange(location: 8, length: 3), "")
        _ = apply(h, src, NSRange(location: src.length, length: 0), "$z = 1;")
        let fresh = SyntaxHighlighter(language: .php)
        fresh.reset(text: src)
        let r = NSRange(location: 0, length: src.length)
        XCTAssertEqual(fresh.tokens(in: r), h.tokens(in: r))
    }

    func testPerformance() {
        var s = "<?php\nnamespace App;\n"
        for i in 0..<5000 {
            s += "/** @param int $i */\nclass Foo\(i) extends Bar {\n    public function run($a, $b = \"x $a\") { return $this->go($a) + 1; }\n}\n"
        }
        let ns = s as NSString
        let h = SyntaxHighlighter(language: .php)
        let t0 = CFAbsoluteTimeGetCurrent()
        h.reset(text: ns)
        let dt = CFAbsoluteTimeGetCurrent() - t0
        print("reset of \(s.split(separator: "\n").count) lines: \(dt * 1000) ms")
        XCTAssertLessThan(dt, 1.5)
        let m = NSMutableString(string: s)
        let t1 = CFAbsoluteTimeGetCurrent()
        for _ in 0..<50 { _ = apply(h, m, NSRange(location: 100, length: 0), "x") }
        let per = (CFAbsoluteTimeGetCurrent() - t1) / 50
        print("edit: \(per * 1000) ms")
        XCTAssertLessThan(per, 0.05)
    }
}
