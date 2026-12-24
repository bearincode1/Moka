import XCTest
import MokaCore
@testable import MokaEditor
@testable import MokaApp

final class ESLintTests: XCTestCase {
    private var root = ""
    override func setUpWithError() throws { root = canonicalPath(NSTemporaryDirectory()) + "/eslint-\(UUID())"; try add("shop/package.json", "{}") }
    override func tearDown() { try? FileManager.default.removeItem(atPath: root) }
    private func add(_ path: String, _ text: String = "", executable: Bool = false) throws {
        let p = root + "/" + path
        try FileManager.default.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: p, atomically: true, encoding: .utf8)
        if executable { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: p) }
    }

    func testFindsTheProjectsOwnAndItsConfiguration() throws {
        let file = root + "/shop/packages/web/src/a.tsx"
        XCTAssertNil(ESLint.find(for: file, root: root + "/shop"))
        try add("node_modules/.bin/eslint", executable: true)
        try add("shop/eslint.config.mjs")
        XCTAssertNil(ESLint.find(for: file, root: root + "/shop"), "nothing outside the project is run")
        try add("shop/node_modules/.bin/eslint", executable: true)
        XCTAssertEqual(ESLint.find(for: file, root: root + "/shop"), ESLint(executable: root + "/shop/node_modules/.bin/eslint", folder: root + "/shop"))
        try add("shop/packages/web/.eslintrc.cjs")
        XCTAssertEqual(ESLint.find(for: file, root: root + "/shop")?.folder, root + "/shop/packages/web")
        XCTAssertNil(ESLint.find(for: root + "/shop/a.php", root: root + "/shop"))
        XCTAssertNotNil(ESLint.find(for: root + "/shop/App.vue", root: root + "/shop"))
    }

    func testWithoutAConfigurationItIsNotRun() throws {
        try add("shop/node_modules/.bin/eslint", executable: true)
        XCTAssertNil(ESLint.find(for: root + "/shop/a.js", root: root + "/shop"))
        try add("shop/package.json", #"{"eslintConfig": {"root": true}}"#)
        XCTAssertNotNil(ESLint.find(for: root + "/shop/a.js", root: root + "/shop"))
    }

    func testReadsItsFindings() {
        let json = #"""
        [{"filePath":"/p/a.js","messages":[
          {"ruleId":"no-unused-vars","severity":2,"message":"'x' is assigned a value but never used.","line":3,"column":7,"endLine":3,"endColumn":8},
          {"ruleId":"semi","severity":1,"message":"Missing semicolon.","line":4,"column":2,"fix":{"range":[1,2],"text":";"}},
          {"ruleId":null,"fatal":true,"severity":2,"message":"Parsing error: Unexpected token","line":9,"column":1},
          {"ruleId":null,"fatal":false,"severity":1,"message":"File ignored because of a matching ignore pattern."}]}]
        """#
        let found = ESLint.parse("(node:1) Warning: old\n" + json)
        XCTAssertEqual(found.map(\.message), ["'x' is assigned a value but never used. (no-unused-vars)", "Missing semicolon. (semi)", "Parsing error: Unexpected token"])
        XCTAssertEqual(found.map(\.severity), [.error, .warning, .error])
        XCTAssertEqual(found[0].range, TextRange(start: TextPosition(line: 2, character: 6), end: TextPosition(line: 2, character: 7)))
        XCTAssertEqual(found[1].range.end, TextPosition(line: 3, character: 2))
        XCTAssertEqual(ESLint.parse("Oops! Something went wrong!"), [])
    }
}

/// In a window: what a project's own rules do to an open file.
@MainActor final class ProjectRulesTests: XCTestCase {
    private func wait(_ what: String, _ done: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < end { if done() { return }; try await Task.sleep(for: .milliseconds(25)) }
        XCTFail("never: " + what)
    }

    private func project(_ files: [String: String], body: (ProjectWindowController, String) async throws -> Void) async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("moka-rules-\(UUID())"), root = temp.appendingPathComponent("shop")
        defer { try? FileManager.default.removeItem(at: temp) }
        for (name, text) in files {
            let url = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
            if name.contains(".bin/") { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) }
        }
        let c = ProjectWindowController(project: ProjectRecord(name: "shop", rootPath: canonicalPath(root.path)),
                                        environment: AppEnvironment(store: ProjectStore(baseURL: temp.appendingPathComponent("app-data"))))
        defer { c.close() }
        await c.bootstrapTask?.value
        try await body(c, canonicalPath(root.path))
    }

    func testAnEditorConfigSetsTheIndentAndTidiesOnSave() async throws {
        let config = "root = true\n[*]\ntrim_trailing_whitespace = true\ninsert_final_newline = true\n[*.js]\nindent_size = 2\n"
        try await project([".editorconfig": config, "a.js": "let a = 1;   \nlet b"]) { c, root in
            c.openFile(root + "/a.js")
            let doc = try XCTUnwrap(c.current.activeDocument)
            XCTAssertEqual(doc.settings.tabWidth, 2)
            XCTAssertEqual(c.statusBar.indent.stringValue, "2 spaces")
            c.settingsChanged()
            XCTAssertEqual(doc.settings.tabWidth, 2, "Moka's settings do not go over the project's")
            doc.editor.selectedRange = NSRange(location: (doc.text as NSString).length, length: 0)
            doc.editor.textView.insertText(";", replacementRange: NSRange(location: NSNotFound, length: 0))
            c.save(doc)
            XCTAssertEqual(doc.text, "let a = 1;\nlet b;\n")
            XCTAssertEqual(try String(contentsOfFile: root + "/a.js", encoding: .utf8), doc.text)
            XCTAssertFalse(doc.isDirty)
            XCTAssertEqual(doc.editor.selectedRange, NSRange(location: 17, length: 0))
            c.openFile(root + "/.editorconfig")
            let rules = try XCTUnwrap(c.current.activeDocument)
            rules.change(to: config.replacingOccurrences(of: "= 2", with: "= 3"))
            c.save(rules)
            XCTAssertEqual(doc.settings.tabWidth, 3, "at once, when it is saved here")
        }
    }

    func testVimKeysInAProject() async throws {
        try await project(["a.php": "<?php\nfunction total(array $items): int\n{\n    return count($items);\n}\n", "b.php": "<?php\n"]) { c, root in
            c.openFile(root + "/a.php")
            XCTAssertTrue(c.statusBar.vim.isHidden)
            c.environment.update { $0.vimKeys = true }
            let doc = try XCTUnwrap(c.current.activeDocument), vim = try XCTUnwrap(doc.editor.vim)
            XCTAssertEqual(c.statusBar.vim.stringValue, "NORMAL"); XCTAssertFalse(c.statusBar.vim.isHidden)
            c.window?.makeKeyAndOrderFront(nil); c.window?.makeFirstResponder(doc.editor.textView)
            vim.perform = { c.perform($0, with: nil); return true }
            vim.feed("4GfcciwsizeOf<Esc>")
            XCTAssertTrue(doc.text.contains("return sizeOf($items)")); XCTAssertTrue(doc.isDirty)
            vim.feed(":w<CR>"); XCTAssertFalse(doc.isDirty)
            vim.feed("viw"); XCTAssertEqual(c.statusBar.vim.stringValue, "VISUAL")
            vim.feed("<Esc>b")
            c.openFile(root + "/b.php")
            XCTAssertEqual(c.statusBar.vim.stringValue, "NORMAL", "a file opened later has them too")
        }
    }

    func testESLintFindingsShowAndCanBeFixed() async throws {
        let eslint = """
        #!/bin/sh
        for a in "$@"; do last="$a"; done
        case "$*" in *--fix*) printf 'let a = 1;\\n' > "$last"; exit 0;; esac
        printf '[{"filePath":"%s","messages":[{"ruleId":"semi","severity":1,"message":"Missing semicolon.","line":1,"column":10}]}]' "$last"
        exit 1
        """
        try await project(["eslint.config.js": "", "node_modules/.bin/eslint": eslint, "a.js": "let a = 1\n"]) { c, root in
            c.openFile(root + "/a.js")
            let doc = try XCTUnwrap(c.current.activeDocument)
            try await wait("a finding") { doc.analysisDiagnostics.map(\.message) == ["Missing semicolon. (semi)"] }
            c.fixESLintProblems(nil)
            try await wait("the fix") { doc.text == "let a = 1;\n" }
        }
    }
}
