import XCTest
import MokaCore
@testable import MokaLSP

/// What the editor needs from a server beyond the text itself: files written outside the editor, the import that comes
/// with a class, the parameters of a call, and React files under their own name.
final class EditingSupportTests: XCTestCase {
    private func client() -> LSPClient {
        LSPClient(command: LanguageServerCommand(executable: "python3", arguments: [FakeServerIntegrationTests.script]),
                  rootPath: NSTemporaryDirectory(), languages: [.php])
    }
    private func watched(_ c: LSPClient) async throws -> [String: Int] {
        var out: [String: Int] = [:]
        for change in try await c.rawRequestForTests("test/watched").arrayValue ?? [] {
            let path = LSPMapping.path(forURI: change["uri"]?.stringValue ?? "") ?? ""
            out[(path as NSString).lastPathComponent] = change["type"]?.intValue
        }
        return out
    }

    // MARK: Files written outside the editor

    func testTellsTheServerAboutFilesWrittenOutside() async throws {
        let c = client()
        try await c.start()
        await c.didChangeWatchedFiles([FileChange(path: "/tmp/a b.php", kind: .changed), FileChange(path: "/tmp/gone.php", kind: .deleted)])
        let got = try await watched(c)
        XCTAssertEqual(got, ["a b.php": 2, "gone.php": 3])
        await c.shutdown()
    }

    func testChangesWhileTheServerStartsAreNotLost() async throws {
        let c = client()
        async let started: Void = c.start()
        while await c.status == .stopped { await Task.yield() }
        await c.didChangeWatchedFiles([FileChange(path: "/tmp/early.php", kind: .changed)])
        try await started
        let got = try await watched(c)
        XCTAssertEqual(got, ["early.php": 2])
        await c.shutdown()
    }

    func testChangesOfAFolderAndOfOtherLanguages() throws {
        let root = NSTemporaryDirectory() + "moka-changes-\(UUID().uuidString)"
        let fm = FileManager.default
        defer { try? fm.removeItem(atPath: root) }
        try fm.createDirectory(atPath: root + "/moved/deep", withIntermediateDirectories: true)
        for f in ["moved/A.php", "moved/deep/B.php", "moved/notes.md", "C.php", "d.ts"] {
            try "x".write(toFile: root + "/" + f, atomically: true, encoding: .utf8)
        }
        let paths = ["moved", "C.php", "d.ts", "Gone.php", "goneFolder", "gone.md"].map { root + "/" + $0 }
        var told = Set<String>()
        func byName(_ paths: [String], whole: Set<String> = [], gone: [String] = []) -> [String: FileChange.Kind] {
            let changes = LanguageServerManager.changes(in: FileChanges(paths, whole: whole, gone: gone), root: root, languages: [.php],
                                                        excluded: ["moved/cache"], told: &told)
            return Dictionary(uniqueKeysWithValues: changes.map { (String($0.path.dropFirst(root.count + 1)), $0.kind) })
        }
        // Some servers only look at a new file when told that it is new, and what is not known to be old may be.
        XCTAssertEqual(byName(paths, whole: [root + "/moved"]), ["moved/A.php": .created, "moved/deep/B.php": .created, "C.php": .created,
                                       "Gone.php": .deleted, "goneFolder": .deleted])
        XCTAssertEqual(byName([root + "/C.php", root + "/moved/A.php"]), ["C.php": .changed, "moved/A.php": .changed])
        try fm.removeItem(atPath: root + "/C.php"); try fm.removeItem(atPath: root + "/moved")
        XCTAssertEqual(byName([root + "/C.php", root + "/moved"]), ["C.php": .deleted, "moved": .deleted])
        try fm.createDirectory(atPath: root + "/moved", withIntermediateDirectories: true)
        for f in ["C.php", "moved/A.php"] { try "x".write(toFile: root + "/" + f, atomically: true, encoding: .utf8) }
        XCTAssertEqual(byName([root + "/C.php", root + "/moved/A.php"]), ["C.php": .created, "moved/A.php": .created], "back again")
        // Made or touched, a folder has an event for each file; one that came whole takes the place of what was there.
        try fm.removeItem(atPath: root + "/moved/A.php")
        try fm.createDirectory(atPath: root + "/moved/cache", withIntermediateDirectories: true)
        for f in ["moved/D.php", "moved/cache/Proxy.php"] { try "x".write(toFile: root + "/" + f, atomically: true, encoding: .utf8) }
        XCTAssertEqual(byName([root + "/moved"]), [:])
        XCTAssertEqual(byName([root + "/moved"], whole: [root + "/moved"]), ["moved/A.php": .deleted, "moved/D.php": .created])
        XCTAssertEqual(byName([root + "/moved/D.php"], gone: [root + "/moved/d.php"]), ["moved/d.php": .deleted, "moved/D.php": .changed])
        // Folders with a dot in their name are folders too.
        for f in ["api/v2.0", "Acme.Blog"] { try fm.createDirectory(atPath: root + "/" + f, withIntermediateDirectories: true) }
        XCTAssertEqual(byName([root + "/api/v1.0", root + "/notes.txt"], whole: [root + "/api/v1.0"]), ["api/v1.0": .deleted])
        if fm.fileExists(atPath: root + "/Acme.blog") {
            XCTAssertEqual(byName([root + "/Acme.Blog"], whole: [root + "/Acme.Blog"], gone: [root + "/Acme.blog"]), ["Acme.blog": .deleted])
        }
    }

    func testAProjectsTypeScriptSettingsCount() throws {
        var told = Set<String>()
        let changes = LanguageServerManager.changes(in: ["/nope/tsconfig.json", "/nope/data.json", "/nope/package.json"], root: "/nope",
                                                    languages: [.javascript, .typescript], excluded: [], told: &told)
        XCTAssertEqual(changes.map { ($0.path as NSString).lastPathComponent }, ["tsconfig.json", "package.json"])
    }

    @MainActor func testManagerSendsEachServerItsFiles() async throws {
        var s = AppSettings()
        s.phpServer = LanguageServerCommand(executable: "python3", arguments: [FakeServerIntegrationTests.script])
        let m = LanguageServerManager(rootPath: NSTemporaryDirectory(), settings: s)
        await m.filesChanged(["/nope/before.php"])?.value          // no server yet: nothing to tell, nothing started
        XCTAssertEqual(m.status(for: .php), .stopped)
        let started = await m.client(for: .php)
        let c = try XCTUnwrap(started)
        await m.filesChanged(["/nope/a.php", "/nope/style.css"])?.value
        let got = try await watched(c)
        XCTAssertEqual(got, ["a.php": 3])
        await m.stopAll()
    }

    // MARK: Imports that come with a completion

    func testCompletionKeepsItsImport() async throws {
        let c = client()
        try await c.start()
        let items = try await c.completion(path: "/tmp/a.php", position: TextPosition(line: 0, character: 1))
        let at = TextPosition(line: 0, character: 5)
        XCTAssertEqual(items[0].additionalEdits, [TextEdit(range: TextRange(start: at, end: at), newText: "\n\nuse App\\foo;")])
        XCTAssertNil(items[0].resolveID, "it came whole: nothing to ask for")
        XCTAssertNotNil(items[1].resolveID)
        let whole = try await c.resolveCompletion(items[1])
        XCTAssertEqual(whole.additionalEdits.map(\.newText), ["import $bar from 9;\n"])
        // A newer list replaces the one the item came from.
        _ = try await c.completion(path: "/tmp/a.php", position: TextPosition(line: 0, character: 1))
        let old = try await c.resolveCompletion(items[1])
        XCTAssertEqual(old, items[1])
        await c.shutdown()
    }

    // MARK: Parameters of a call

    func testSignatureHelp() async throws {
        let c = client()
        try await c.start()
        let none = try await c.signatureHelp(path: "/tmp/a.php", position: TextPosition(line: 0, character: 0))
        XCTAssertNil(none)
        let found = try await c.signatureHelp(path: "/tmp/a.php", position: TextPosition(line: 0, character: 2))
        let help = try XCTUnwrap(found)
        XCTAssertEqual(help.signatures.map(\.label), ["one(int $a)", "two(int $a, string $b)"])
        XCTAssertEqual(help.active, 1)
        XCTAssertEqual(help.signatures[0].parameters, [NSRange(location: 4, length: 6)])
        XCTAssertEqual(help.signatures[1].parameters, [NSRange(location: 4, length: 6), NSRange(location: 12, length: 9)])
        XCTAssertEqual(help.signatures[1].activeParameter, 1)
        XCTAssertNil(help.signatures[0].activeParameter, "past its last parameter")
        await c.shutdown()
    }

    func testSignatureMappingOfOddAnswers() {
        XCTAssertNil(LSPMapping.signatureHelp(nil))
        XCTAssertNil(LSPMapping.signatureHelp(["signatures": []]))
        // Its own active parameter wins; a repeated text is found after the one before it; no parameters is fine.
        let help = LSPMapping.signatureHelp(["signatures": [
            ["label": "f(a, a)", "activeParameter": 1, "parameters": [["label": "a"], ["label": "a"]]], ["label": "g()"]],
            "activeSignature": 7, "activeParameter": 0])
        XCTAssertEqual(help?.active, 0)
        XCTAssertEqual(help?.signatures[0].parameters, [NSRange(location: 2, length: 1), NSRange(location: 5, length: 1)])
        XCTAssertEqual(help?.signatures[0].activeParameter, 1)
        XCTAssertEqual(help?.signatures[1].parameters, [])
        XCTAssertNil(help?.signatures[1].activeParameter)
    }

    // MARK: React files

    func testReactFilesGoUnderTheirOwnName() async throws {
        let c = client()
        try await c.start()
        for f in ["Card.tsx", "card.ts", "Card.jsx", "card.js", "Page.blade.php"] {
            await c.didOpen(path: "/tmp/" + f, language: Language.detect(path: f), text: "")
        }
        let sent = try await c.rawRequestForTests("test/languages").objectValue ?? [:]
        let byName = Dictionary(uniqueKeysWithValues: sent.map { (($0.key as NSString).lastPathComponent, $0.value.stringValue ?? "") })
        XCTAssertEqual(byName, ["Card.tsx": "typescriptreact", "card.ts": "typescript", "Card.jsx": "javascriptreact",
                                "card.js": "javascript", "Page.blade.php": "blade"])
        await c.shutdown()
    }

    // MARK: Installing

    /// TypeScript 7 has no `tsserver`, which typescript-language-server drives, so its last version that has one is named.
    func testTypeScriptInstallsAVersionItsServerCanUse() {
        XCTAssertEqual(LSPClient.installHint(for: "typescript-language-server"), "npm i -g typescript-language-server typescript@6")
    }
}
