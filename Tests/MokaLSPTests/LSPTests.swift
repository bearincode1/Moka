import XCTest
import MokaCore
@testable import MokaLSP

final class FramingTests: XCTestCase {
    func frame(_ s: String) -> Data { LSPFrameParser.frame(Data(s.utf8)) }

    func testSingleMessage() {
        var p = LSPFrameParser()
        let r = p.feed(frame("{\"a\":1}"))
        XCTAssertEqual(r.map { String(decoding: $0, as: UTF8.self) }, ["{\"a\":1}"])
    }

    func testSplitAcrossChunksEveryByte() {
        var p = LSPFrameParser()
        let data = frame("{\"x\":\"héllo\"}") + frame("{\"y\":2}")
        var got: [String] = []
        for b in data { got += p.feed(Data([b])).map { String(decoding: $0, as: UTF8.self) } }
        XCTAssertEqual(got, ["{\"x\":\"héllo\"}", "{\"y\":2}"])
    }

    func testMultipleInOneChunkAndCaseInsensitiveHeaders() {
        var p = LSPFrameParser()
        var d = Data("content-length: 2\r\nContent-Type: application/vscode-jsonrpc\r\n\r\n{}".utf8)
        d.append(frame("[1]"))
        XCTAssertEqual(p.feed(d).count, 2)
    }

    func testPartialBodyWaits() {
        var p = LSPFrameParser()
        let f = frame("{\"abc\":true}")
        XCTAssertTrue(p.feed(f.prefix(f.count - 3)).isEmpty)
        XCTAssertEqual(p.feed(f.suffix(3)).count, 1)
    }
}

final class MappingTests: XCTestCase {
    func json(_ s: String) -> JSONValue { try! JSONValue(jsonData: Data(s.utf8)) }

    func testURIs() {
        XCTAssertEqual(LSPMapping.uri(forPath: "/tmp/a b/é.php"), "file:///tmp/a%20b/%C3%A9.php")
        XCTAssertEqual(LSPMapping.path(forURI: "file:///tmp/a%20b/%C3%A9.php"), "/tmp/a b/é.php")
        XCTAssertNil(LSPMapping.path(forURI: "untitled:Untitled-1"))
        let p = "/Users/x/proj/src/Foo.php"
        XCTAssertEqual(LSPMapping.path(forURI: LSPMapping.uri(forPath: p)), p)
    }

    func testSnippetStripping() {
        XCTAssertEqual(LSPMapping.stripSnippet("foo($1)$0"), "foo()")
        XCTAssertEqual(LSPMapping.stripSnippet("foo(${1:bar}, ${2:baz})"), "foo(bar, baz)")
        XCTAssertEqual(LSPMapping.stripSnippet("a ${1|x,y|} b"), "a x b")
        XCTAssertEqual(LSPMapping.stripSnippet("${1:a ${2:b}}"), "a b")
        XCTAssertEqual(LSPMapping.stripSnippet("\\$this"), "$this")
        XCTAssertEqual(LSPMapping.stripSnippet("plain"), "plain")
    }

    func testCompletionMapping() {
        let v = json("""
        {"items":[{"label":"foo","kind":3,"detail":"d","sortText":"s","insertTextFormat":2,
          "textEdit":{"range":{"start":{"line":1,"character":2},"end":{"line":1,"character":4}},"newText":"foo(${1:x})"}},
         {"label":"$v","kind":6,"insertText":"v"},{"label":"X","kind":99}]}
        """)
        let items = LSPMapping.completionItems(v)
        XCTAssertEqual(items.count, 3)
        XCTAssertEqual(items[0].insertText, "foo(x)")
        XCTAssertEqual(items[0].kind, .function)
        XCTAssertEqual(items[0].replaceRange, MokaCore.TextRange(start: .init(line: 1, character: 2), end: .init(line: 1, character: 4)))
        XCTAssertEqual(items[0].sortText, "s")
        XCTAssertEqual(items[1].insertText, "v")
        XCTAssertEqual(items[1].kind, .variable)
        XCTAssertEqual(items[2].kind, .other)
        XCTAssertEqual(LSPMapping.completionItems(json("[{\"label\":\"a\"}]")).count, 1)
        XCTAssertEqual(LSPMapping.completionItems(.null).count, 0)
    }

    func testLocations() {
        let v = json("""
        [{"uri":"file:///a/b.php","range":{"start":{"line":1,"character":0},"end":{"line":1,"character":3}}},
         {"targetUri":"file:///c.php","targetRange":{"start":{"line":0,"character":0},"end":{"line":9,"character":0}},
          "targetSelectionRange":{"start":{"line":2,"character":1},"end":{"line":2,"character":4}}}]
        """)
        let l = LSPMapping.locations(v)
        XCTAssertEqual(l.map(\.path), ["/a/b.php", "/c.php"])
        XCTAssertEqual(l[1].range.start.line, 2)
        XCTAssertEqual(LSPMapping.locations(json("{\"uri\":\"file:///x\",\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":1}}}")).count, 1)
        XCTAssertTrue(LSPMapping.locations(.null).isEmpty)
    }

    func testHover() {
        XCTAssertEqual(LSPMapping.hover(json("{\"contents\":{\"kind\":\"markdown\",\"value\":\"**x**\"}}")), "**x**")
        XCTAssertEqual(LSPMapping.hover(json("{\"contents\":\"plain\"}")), "plain")
        XCTAssertEqual(LSPMapping.hover(json("{\"contents\":[\"a\",{\"language\":\"php\",\"value\":\"b\"}]}")), "a\n\n```php\nb\n```")
        XCTAssertNil(LSPMapping.hover(.null))
        XCTAssertNil(LSPMapping.hover(json("{\"contents\":\"  \"}")))
    }

    func testSymbols() {
        let r = "{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":1,\"character\":0}}"
        let hier = LSPMapping.documentSymbols(json("""
        [{"name":"User","kind":5,"range":\(r),"selectionRange":\(r),"children":[{"name":"save","kind":6,"range":\(r),"selectionRange":\(r)}]}]
        """), path: "/p.php")
        XCTAssertEqual(hier.map(\.qualifiedName), ["User", "User::save"])
        XCTAssertEqual(hier[1].kind, .method)
        let flat = LSPMapping.documentSymbols(json("""
        [{"name":"User","kind":5,"containerName":"App\\\\Models","location":{"uri":"file:///u.php","range":\(r)}}]
        """), path: "/p.php")
        XCTAssertEqual(flat.first?.qualifiedName, "App\\Models\\User")
        XCTAssertEqual(flat.first?.location.path, "/u.php")
        let ws = LSPMapping.workspaceSymbols(json("[{\"name\":\"f\",\"kind\":12,\"location\":{\"uri\":\"file:///w.php\"}}]"))
        XCTAssertEqual(ws.first?.kind, .function)
    }

    func testWorkspaceEdit() {
        let r = "{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":1}}"
        let e = LSPMapping.workspaceEdit(json("""
        {"changes":{"file:///a.php":[{"range":\(r),"newText":"X"}]},
         "documentChanges":[{"textDocument":{"uri":"file:///b.php","version":1},"edits":[{"range":\(r),"newText":"Y"}]}]}
        """))
        XCTAssertEqual(e["/a.php"]?.first?.1, "X")
        XCTAssertEqual(e["/b.php"]?.first?.1, "Y")
    }

    func testJSONRoundTrip() throws {
        let v: JSONValue = ["a": [1, 2.5, "s", true, nil], "b": ["c": "d"]]
        let back = try JSONValue(jsonData: try v.jsonData())
        XCTAssertEqual(back, v)
        let enc = try JSONEncoder().encode(v)
        XCTAssertEqual(try JSONDecoder().decode(JSONValue.self, from: enc), v)
    }
}

final class FakeServerIntegrationTests: XCTestCase {
    static let script: String = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures/fake_lsp.py").path

    func makeClient() -> LSPClient {
        LSPClient(command: LanguageServerCommand(executable: "python3", arguments: [Self.script]),
                  rootPath: NSTemporaryDirectory(), languages: [.php],
                  workspaceSettings: ["demo": ["k": 1]])
    }

    final class Box<T>: @unchecked Sendable {
        private let lock = NSLock(); private var v: [T] = []
        func add(_ x: T) { lock.lock(); v.append(x); lock.unlock() }
        var all: [T] { lock.lock(); defer { lock.unlock() }; return v }
    }

    func waitFor(_ cond: @escaping () -> Bool, timeout: TimeInterval = 5) async {
        let end = Date().addingTimeInterval(timeout)
        while !cond(), Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    func testFullFlow() async throws {
        let c = makeClient()
        let diags = Box<(String, [Diagnostic])>()
        await c.setDiagnosticsHandler { diags.add(($0, $1)) }
        try await c.start()
        let st = await c.status
        XCTAssertEqual(st, .running)

        let path = "/tmp/moka-test/a b.php"
        await c.didOpen(path: path, language: .php, text: "<?php")
        await waitFor { diags.all.count >= 1 }
        XCTAssertEqual(diags.all.first?.0, path)
        XCTAssertEqual(diags.all.first?.1.first?.message, "text:<?php")
        XCTAssertEqual(diags.all.first?.1.first?.severity, .warning)

        await c.didChange(path: path, text: "<?php 2")
        await waitFor { diags.all.count >= 2 }
        XCTAssertEqual(diags.all.last?.1.first?.message, "v2:<?php 2")

        let items = try await c.completion(path: path, position: .init(line: 0, character: 1))
        XCTAssertEqual(items.map(\.label), ["foo", "$bar"])
        XCTAssertEqual(items[0].insertText, "foo(x)")
        XCTAssertNotNil(items[0].replaceRange)

        let defs = try await c.definition(path: path, position: .init(line: 0, character: 1))
        XCTAssertEqual(defs.first?.path, path)
        XCTAssertEqual(defs.first?.range.start.line, 3)

        let h = try await c.hover(path: path, position: .init(line: 0, character: 1))
        XCTAssertEqual(h, "**hi**")

        let syms = try await c.documentSymbols(path: path)
        XCTAssertEqual(syms.map(\.qualifiedName), ["Foo", "Foo::run"])

        do { _ = try await c.references(path: path, position: .init(line: 0, character: 0)); XCTFail() }
        catch LSPError.server(let code, _) { XCTAssertEqual(code, -32601) }

        // Server->client requests were answered generically.
        let replies = try await c.rawRequestForTests("test/serverReplies")
        XCTAssertEqual(replies["s1"] ?? .null, .null)
        XCTAssertEqual(replies["s2"], [["k": 1], nil])

        await c.didClose(path: path)
        await c.shutdown()
        let st2 = await c.status
        XCTAssertEqual(st2, .stopped)
    }

    func testTimeoutThrows() async throws {
        let c = makeClient()
        try await c.start()
        await c.setTimeoutOverride(0.3)
        do { _ = try await c.rawRequestForTests("test/never"); XCTFail("expected timeout") }
        catch LSPError.timeout {}
        await c.shutdown()
    }

    func testCrashFailsStatusAndPending() async throws {
        let c = makeClient()
        let statuses = Box<LanguageServerStatus>()
        await c.setStatusHandler { statuses.add($0) }
        try await c.start()
        async let pendingReq: JSONValue = c.rawRequestForTests("test/never")
        try await Task.sleep(nanoseconds: 100_000_000)
        await c.rawNotifyForTests("test/crash")
        do { _ = try await pendingReq; XCTFail() } catch {}
        await waitFor { statuses.all.contains { if case .failed = $0 { return true }; return false } }
        let st = await c.status
        guard case .failed(let msg) = st else { return XCTFail("status \(st)") }
        XCTAssertTrue(msg.contains("boom"), msg)
        do { _ = try await c.hover(path: "/x", position: .init(line: 0, character: 0)); XCTFail() } catch {}
    }

    func testNotInstalled() async {
        let c = LSPClient(command: LanguageServerCommand(executable: "definitely-not-a-server-xyz", arguments: []),
                          rootPath: "/tmp", languages: [.php])
        do { try await c.start(); XCTFail() } catch {}
        let st = await c.status
        guard case .notInstalled = st else { return XCTFail("\(st)") }
    }

    @MainActor func testManagerNotInstalledAndDisabled() async {
        var s = AppSettings()
        s.phpServer = LanguageServerCommand(executable: "definitely-not-intelephense-xyz", arguments: [])
        let m = LanguageServerManager(rootPath: "/tmp", settings: s)
        let c = await m.client(for: .php)
        XCTAssertNil(c)
        guard case .notInstalled = m.status(for: .php) else { return XCTFail() }
        let b = await m.client(for: .blade); XCTAssertNil(b)
        let h = await m.client(for: .html); XCTAssertNil(h)
        let py = await m.client(for: .python)   // pythonIntelligence disabled by default
        XCTAssertNil(py)
    }

    @MainActor func testManagerStartsAndUpdateStops() async throws {
        var s = AppSettings()
        s.phpServer = LanguageServerCommand(executable: "python3", arguments: [Self.script])
        let m = LanguageServerManager(rootPath: NSTemporaryDirectory(), settings: s)
        var diag: [String] = []
        m.onDiagnostics = { p, _ in diag.append(p) }
        let c = await m.client(for: .php)
        XCTAssertNotNil(c)
        XCTAssertEqual(m.status(for: .php), .running)
        let c2 = await m.client(for: .php)
        XCTAssertTrue(c === c2)
        await c?.didOpen(path: "/tmp/z.php", language: .php, text: "x")
        let end = Date().addingTimeInterval(5)
        while diag.isEmpty, Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(diag, ["/tmp/z.php"])
        m.update(settings: s, disabledPlugins: [.phpIntelligence])
        XCTAssertEqual(m.status(for: .php), .stopped)
        let none = await m.client(for: .php)
        XCTAssertNil(none)
        await m.stopAll()
    }
}

final class LiveIntelephenseTests: XCTestCase {
    func testLive() async throws {
        let explicit = ProcessInfo.processInfo.environment["MOKA_INTELEPHENSE"]
        guard let exe = explicit ?? Shell.which("intelephense") else { throw XCTSkip("intelephense not available") }
        let dir = NSTemporaryDirectory() + "moka-live-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let file = dir + "/a.php"
        let src = "<?php\nclass Greeter {\n    public function hello(): string { return 'hi'; }\n}\n$g = new Greeter();\n$g->he\n"
        try src.write(toFile: file, atomically: true, encoding: .utf8)
        let cache = dir + "/cache"
        let c = LSPClient(command: LanguageServerCommand(executable: exe, arguments: ["--stdio"]), rootPath: dir, languages: [.php],
                          initializationOptions: ["storagePath": .string(cache), "clearCache": false],
                          workspaceSettings: ["intelephense": ["files": ["maxSize": 5000000]]])
        try await c.start()
        await c.didOpen(path: file, language: .php, text: src)
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let items = try await c.completion(path: file, position: .init(line: 5, character: 6))
        XCTAssertTrue(items.contains { $0.label == "hello" }, "\(items.map(\.label))")
        let defs = try await c.definition(path: file, position: .init(line: 4, character: 13))
        XCTAssertFalse(defs.isEmpty)
        let syms = try await c.documentSymbols(path: file)
        XCTAssertTrue(syms.contains { $0.name == "Greeter" })
        await c.shutdown()
    }

    /// A class an agent writes while the project is open is offered, with its import, and its parameters are known.
    func testLiveClassWrittenOutside() async throws {
        guard let exe = ProcessInfo.processInfo.environment["MOKA_INTELEPHENSE"] ?? Shell.which("intelephense") else { throw XCTSkip("intelephense not available") }
        let made = NSTemporaryDirectory() + "moka-live-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: made + "/src", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: made) }
        let dir = canonicalPath(made), file = dir + "/src/a.php"
        let src = "<?php\n\nnamespace App;\n\n$i = new Invoi;\n"
        try src.write(toFile: file, atomically: true, encoding: .utf8)
        let c = LSPClient(command: LanguageServerCommand(executable: exe, arguments: ["--stdio"]), rootPath: dir, languages: [.php],
                          initializationOptions: ["storagePath": .string(dir + "/cache"), "clearCache": false],
                          workspaceSettings: ["intelephense": ["files": ["maxSize": 5000000]]])
        try await c.start()
        await c.didOpen(path: file, language: .php, text: src)
        try await Task.sleep(nanoseconds: 1_500_000_000)
        func offered(_ word: String) async throws -> CompletionItem? {
            await c.didChange(path: file, text: src.replacingOccurrences(of: "Invoi", with: word))
            return try await c.completion(path: file, position: .init(line: 4, character: 9 + word.count)).first { $0.label == "Invoice" }
        }
        let early = try await offered("Invoi")
        XCTAssertNil(early)

        try FileManager.default.createDirectory(atPath: dir + "/src/Billing", withIntermediateDirectories: true)
        try "<?php\nnamespace App\\Billing;\nclass Invoice { public function total(int $tax, string $currency): int { return 1; } }\n"
            .write(toFile: dir + "/src/Billing/Invoice.php", atomically: true, encoding: .utf8)
        await c.didChangeWatchedFiles([.init(path: dir + "/src/Billing/Invoice.php", kind: .created)])
        var item: CompletionItem?
        for _ in 0..<40 where item == nil {
            try await Task.sleep(nanoseconds: 100_000_000)
            _ = try await offered("Date")   // the server answers from its last list while a word only grows
            item = try await offered("Invoi")
        }
        XCTAssertEqual(item?.additionalEdits.map { $0.newText.trimmingCharacters(in: .whitespacesAndNewlines) }, ["use App\\Billing\\Invoice;"])

        let call = "<?php\n\nnamespace App;\n\nuse App\\Billing\\Invoice;\n\n$i = new Invoice();\n$i->total(21, );\n"
        await c.didChange(path: file, text: call)
        let help = try await c.signatureHelp(path: file, position: .init(line: 7, character: 14))
        let signature = try XCTUnwrap(help?.signatures.first)
        XCTAssertEqual(signature.activeParameter, 1)
        XCTAssertEqual((signature.label as NSString).substring(with: signature.parameters[1]), "string $currency")
        await c.shutdown()
    }
}

final class CodeActionTests: XCTestCase {
    final class Box: @unchecked Sendable { var edits: [String: [(MokaCore.TextRange, String)]] = [:]; let exp: XCTestExpectation; init(_ e: XCTestExpectation) { exp = e } }

    func testCodeActionsResolveAndCommandApplyEdit() async throws {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/fake_lsp.py").path
        let root = FileManager.default.temporaryDirectory.path
        let c = LSPClient(command: LanguageServerCommand(executable: "python3", arguments: [script]), rootPath: root, languages: [.php])
        try await c.start()
        let file = root + "/ca.php"
        await c.didOpen(path: file, language: .php, text: "<?php\nnew Foo;\n")
        let diag = Diagnostic(range: MokaCore.TextRange(start: TextPosition(line: 1, character: 4), end: TextPosition(line: 1, character: 7)),
                              severity: .error, message: "Undefined type Foo")
        let actions = try await c.codeActions(path: file, range: diag.range, diagnostics: [diag])
        XCTAssertEqual(actions.map(\.title), ["Import class Foo", "Generate getter", "Run fixer", "diag count 1"])
        XCTAssertTrue(actions[0].isPreferred)
        XCTAssertEqual(actions[0].edit[file]?.first?.1, "use App\\Foo;\n")
        // resolve fills the edit
        XCTAssertTrue(actions[1].edit.isEmpty)
        let resolved = try await c.resolve(actions[1])
        XCTAssertEqual(resolved.edit["/tmp/resolved.php"]?.first?.1, "getter")
        // command → server sends workspace/applyEdit → handler receives edits
        let box = Box(expectation(description: "applyEdit"))
        await c.setApplyEditHandler { edits in box.edits = edits; box.exp.fulfill() }
        XCTAssertEqual(actions[2].command?.name, "fake.fix")
        try await c.executeCommand(actions[2].command!.name, arguments: actions[2].command!.arguments)
        await fulfillment(of: [box.exp], timeout: 5)
        XCTAssertEqual(box.edits[file]?.first?.1, "FIXED")
        await c.shutdown()
    }
}
