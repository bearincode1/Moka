import XCTest
@testable import MokaCore

final class EditorConfigTests: XCTestCase {
    private var root = ""
    override func setUpWithError() throws {
        root = NSTemporaryDirectory() + "editorconfig-\(UUID())"
        try FileManager.default.createDirectory(atPath: root + "/web/src", withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(atPath: root) }
    private func write(_ text: String, _ path: String = ".editorconfig") throws {
        try text.write(toFile: root + "/" + path, atomically: true, encoding: .utf8)
    }
    private func rules(_ path: String) -> EditorConfig { EditorConfig.rules(forFile: root + "/" + path) }

    func testTheLastSectionThatMatchesWins() throws {
        try write("""
        root = true
        ; what Laravel comes with
        [*]
        indent_style = space
        indent_size = 4
        end_of_line = lf
        insert_final_newline = true
        trim_trailing_whitespace = true

        [*.md]
        trim_trailing_whitespace = false

        [*.{yml,yaml}]
        indent_size = 2
        [Makefile]
        Indent_Style = TAB   # tabs only here
        """)
        XCTAssertEqual(rules("app/User.php"), EditorConfig(insertSpaces: true, width: 4, lineEnding: "\n", trimsTrailingSpace: true, endsWithNewline: true))
        XCTAssertEqual(rules("README.md").trimsTrailingSpace, false)
        XCTAssertEqual(rules("deep/er/ci.yaml").width, 2)
        XCTAssertEqual(rules("Makefile").insertSpaces, false)
    }

    func testANearerFileGoesFirstAndRootStopsTheSearch() throws {
        try write("root = true\n[*]\nindent_size = 4\ninsert_final_newline = true")
        try write("[*.ts]\nindent_size = 2\ninsert_final_newline = unset", "web/.editorconfig")
        XCTAssertEqual(rules("web/src/a.ts"), EditorConfig(width: 2))
        XCTAssertEqual(rules("web/src/a.php"), EditorConfig(width: 4, endsWithNewline: true))
        try write("root = true\n[*.ts]\nindent_size = 3", "web/.editorconfig")
        XCTAssertEqual(rules("web/src/a.php"), EditorConfig())
        XCTAssertEqual(rules("web/src/a.ts"), EditorConfig(width: 3), "read again after it changed")
    }

    func testTheWidthOfTabs() throws {
        try write("root=true\n[a]\nindent_style=tab\nindent_size=tab\ntab_width=8\n[b]\nindent_style=tab\nindent_size=2\n[c]\nindent_style=space\ntab_width=3\n[d]\nindent_size=0\n[e]\nindent_style=tab\nindent_size=4\ntab_width=8")
        XCTAssertEqual(["a", "b", "c", "d", "e"].map { rules($0).width }, [8, 2, 3, nil, 8])
    }

    func testPatterns() {
        for (pattern, path, matches) in [
            ("*.php", "a/b/c.php", true), ("*.php", "c.phpx", false), ("/*.php", "c.php", true), ("/*.php", "a/c.php", false),
            ("src/*.js", "src/a.js", true), ("src/*.js", "src/b/a.js", false), ("src/**.js", "src/b/a.js", true), ("lib/**/x.js", "lib/x.js", true),
            ("a?.txt", "ab.txt", true), ("a?.txt", "a/.txt", false), ("[ab].c", "b.c", true), ("[!ab].c", "b.c", false), ("[a-c].c", "b.c", true),
            ("{package.json,*.yml}", "x/package.json", true), ("*.{js,{ts,tsx}}", "a.tsx", true), ("{single}.b", "{single}.b", true),
            ("file{1..12}.x", "file7.x", true), ("file{1..12}.x", "file13.x", false), ("a+b(c).x", "a+b(c).x", true), ("[unclosed", "[unclosed", true),
        ] { XCTAssertEqual(EditorConfig.matches(pattern, path), matches, "\(pattern) \(path)") }
    }

    func testWhatASaveChanges() {
        let c = EditorConfig(lineEnding: "\n", trimsTrailingSpace: true, endsWithNewline: true)
        XCTAssertEqual(c.saved("a  \r\n\t\nb\t").text, "a\n\nb\n")
        XCTAssertEqual(EditorConfig(lineEnding: "\r\n").saved("a\nb\r\nc").text, "a\r\nb\r\nc")
        XCTAssertEqual(EditorConfig(endsWithNewline: true).saved("a\r\nb").text, "a\r\nb\r\n", "the ending the file has")
        XCTAssertEqual(EditorConfig(endsWithNewline: true).saved("").text, "")
        XCTAssertEqual(EditorConfig(endsWithNewline: false).saved("a\n\n").text, "a")
        XCTAssertEqual(EditorConfig().saved("a  \n").text, "a  \n")
    }

    func testTheCaretStaysWhereItWas() {
        let c = EditorConfig(trimsTrailingSpace: true)
        let s = "ab   \ncd  \nef"
        XCTAssertEqual([1, 4, 5, 6, 8, 11, 13].map { c.saved(s, caret: $0).caret }, [1, 2, 2, 3, 5, 6, 8])
    }

    func testTheSettingsOfAFile() {
        var s = AppSettings(); s.tabWidth = 4; s.insertSpaces = true
        let t = EditorConfig(insertSpaces: false, width: 8).applied(to: s)
        XCTAssertEqual([t.tabWidth, s.tabWidth], [8, 4]); XCTAssertFalse(t.insertSpaces)
        XCTAssertEqual(EditorConfig().applied(to: s), s)
    }
}
