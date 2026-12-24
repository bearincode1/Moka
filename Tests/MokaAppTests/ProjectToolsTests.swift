import XCTest
import MokaCore
@testable import MokaApp

/// Moka's search and checks, as an agent calls them.
final class ProjectToolsTests: XCTestCase {
    private var root = "", cache = ""

    override func setUp() async throws {
        let base = canonicalPath(NSTemporaryDirectory()) + "/moka-tools-\(UUID().uuidString)"
        root = base + "/shop"; cache = base + "/cache"
        try write("composer.json", "{}")
        try write("src/Cart.php", "<?php\nnamespace Shop;\n\nclass Cart\n{\n    public function total(): int\n    {\n        return 1;\n    }\n}\n")
        _ = try await Shell.output("git", ["init", "-q"], cwd: root)
        for (k, v) in [("user.name", "T"), ("user.email", "t@example.com"), ("commit.gpgsign", "false")] { _ = try await Shell.output("git", ["config", k, v], cwd: root) }
        _ = try await Shell.output("git", ["add", "-A"], cwd: root)
        _ = try await Shell.output("git", ["commit", "-qm", "First"], cwd: root)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(atPath: (root as NSString).deletingLastPathComponent) }

    private func write(_ name: String, _ text: String, executable: Bool = false) throws {
        let path = root + "/" + name
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        if executable { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path) }
    }
    private func server(symbols: Bool = true, analysis: Bool = true) -> ProjectToolServer {
        ProjectToolServer(ProjectTools.Configuration(root: root, cache: cache, excluded: ["node_modules"], symbols: symbols, analysis: analysis))
    }
    private func call(_ s: ProjectToolServer, _ tool: String, _ args: [String: Any]) async -> (text: String, isError: Bool) {
        let reply = await s.handle(["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": args]])
        let result = reply?["result"] as? [String: Any]
        return ((result?["content"] as? [[String: Any]])?.first?["text"] as? String ?? "", result?["isError"] as? Bool ?? false)
    }
    private func tools(_ s: ProjectToolServer) async -> [String] {
        let reply = await s.handle(["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        return ((reply?["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    }

    func testItSaysWhatItHas() async throws {
        let s = server()
        let hello = await s.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]])
        XCTAssertNotNil((hello?["result"] as? [String: Any])?["instructions"])
        let silent = await s.handle(["jsonrpc": "2.0", "method": "notifications/initialized"])
        XCTAssertNil(silent)
        var names = await tools(s)
        XCTAssertEqual(names, ["find_symbol", "check_files"])
        names = await tools(server(symbols: false))
        XCTAssertEqual(names, ["check_files"])
        try FileManager.default.removeItem(atPath: root + "/composer.json")
        names = await tools(server())
        XCTAssertEqual(names, ["check_files"], "the index knows PHP only")
    }

    func testFindsASymbolAlsoInAFileJustWritten() async throws {
        let s = server()
        var r = await call(s, "find_symbol", ["query": "Cart::total"])
        XCTAssertEqual(r.text, "method Shop\\Cart::total  src/Cart.php:6")
        try write("src/Basket.php", "<?php\nnamespace Shop;\nclass Basket {}\n")
        r = await call(s, "find_symbol", ["query": "Basket"])
        XCTAssertEqual(r.text, "class Shop\\Basket  src/Basket.php:3")
        r = await call(s, "find_symbol", ["query": "Nowhere"])
        XCTAssertFalse(r.isError); XCTAssertEqual(r.text, "No symbol matches Nowhere.")
    }

    func testChecksWhatChanged() async throws {
        try XCTSkipIf(Shell.which("php") == nil, "needs php")
        let s = server()
        var r = await call(s, "check_files", [:])
        XCTAssertEqual(r.text, "No changed files.")
        try write("src/New one.php", "<?php\nfunction a( {\n")
        r = await call(s, "check_files", [:])
        XCTAssertTrue(r.text.contains("src/New one.php:2:1: error: syntax error"), r.text)
        XCTAssertTrue(r.text.hasPrefix("1 problem in 1 file (checked with php -l):"), r.text)
        r = await call(s, "check_files", ["paths": ["src/Cart.php"]])
        XCTAssertEqual(r.text, "No problems in 1 file (checked with php -l).")
        r = await call(s, "check_files", ["paths": ["composer.json"]])
        XCTAssertEqual(r.text, "Nothing here checks composer.json.")
    }

    func testUsesTheProjectsOwnAnalysers() async throws {
        let phpstan = """
        #!/bin/sh
        printf '{"files":{"%s/src/Cart.php":{"messages":[{"message":"Returns int.","line":8}]}}}' "$PWD"
        exit 1
        """
        let eslint = """
        #!/bin/sh
        for a in "$@"; do last="$a"; done
        printf '[{"filePath":"%s","messages":[{"ruleId":"semi","severity":1,"message":"Missing semicolon.","line":1,"column":10}]}]' "$last"
        exit 1
        """
        try write("vendor/bin/phpstan", phpstan, executable: true)
        try write("node_modules/.bin/eslint", eslint, executable: true)
        try write("eslint.config.js", ""); try write("a.js", "let a = 1\n")
        try write("lib/Cart.php", "<?php\n")
        let paths = ["paths": ["src/Cart.php", "lib/Cart.php", "a.js"]]
        var r = await call(server(), "check_files", paths)
        XCTAssertTrue(r.text.contains("src/Cart.php:8:9: error: Returns int. (phpstan)"), r.text)
        XCTAssertFalse(r.text.contains("lib/Cart.php:"), "another file of the same name")
        XCTAssertTrue(r.text.contains("a.js:1:10: warning: Missing semicolon. (semi) (eslint)"), r.text)
        XCTAssertTrue(r.text.contains("PHPStan"), r.text)
        r = await call(server(analysis: false), "check_files", paths)
        XCTAssertFalse(r.text.contains("Returns int"), r.text)
        try write("vendor/bin/phpstan", "#!/bin/sh\necho 'Out of memory' >&2\nexit 255\n", executable: true)
        r = await call(server(), "check_files", ["paths": ["src/Cart.php"]])
        XCTAssertTrue(r.isError); XCTAssertTrue(r.text.contains("PHPStan could not run: Out of memory"), r.text)
    }

    func testStaysInsideTheProject() async throws {
        let s = server()
        try FileManager.default.createSymbolicLink(atPath: root + "/out.php", withDestinationPath: "/etc/hosts")
        for path in ["../x.php", "/etc/hosts", "out.php"] {
            let r = await call(s, "check_files", ["paths": [path]])
            XCTAssertTrue(r.isError, path); XCTAssertEqual(r.text, "\(path) is outside the project.")
        }
        let r = await call(s, "check_files", ["paths": ["src/Gone.php"]])
        XCTAssertTrue(r.isError); XCTAssertEqual(r.text, "No such file: src/Gone.php")
    }

    func testTheEntryAnAgentIsGiven() throws {
        let c = ProjectTools.Configuration(root: root, cache: cache, excluded: [], symbols: true, analysis: false)
        XCTAssertNil(ProjectTools.entry(c, executable: "/usr/bin/xctest"))
        let entry = try XCTUnwrap(ProjectTools.entry(c, executable: "/Applications/Moka.app/Contents/MacOS/Moka"))
        XCTAssertEqual(entry["name"] as? String, "moka")
        let args = try XCTUnwrap(entry["args"] as? [String])
        XCTAssertEqual(args.first, "--project-tools")
        XCTAssertEqual(ProjectTools.configuration(in: ["Moka"] + args), c)
        XCTAssertNil(ProjectTools.configuration(in: ["Moka"]))
    }
}
