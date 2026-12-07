import XCTest
import AppKit
import MokaCore
@testable import MokaAgents

final class ExternalSessionScannerTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ext-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: base) }

    @discardableResult
    private func write(dir: String, id: String, lines: [String]) throws -> URL {
        let d = base.appendingPathComponent(dir, isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let f = d.appendingPathComponent("\(id).jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: f, atomically: true, encoding: .utf8)
        return f
    }

    private func user(_ text: String, cwd: String, branch: String = "main", ts: String = "2026-12-01T10:00:00.000Z", sid: String = "s") -> String {
        #"{"type":"user","isSidechain":false,"cwd":"\#(cwd)","gitBranch":"\#(branch)","sessionId":"\#(sid)","timestamp":"\#(ts)","message":{"role":"user","content":\#(json(text))}}"#
    }
    private func assistant(_ text: String, ts: String = "2026-12-01T10:00:05.000Z") -> String {
        #"{"type":"assistant","isSidechain":false,"timestamp":"\#(ts)","message":{"role":"assistant","content":[{"type":"text","text":\#(json(text))}]}}"#
    }
    private func json(_ s: String) -> String {
        String(data: (try? JSONSerialization.data(withJSONObject: [s]))!, encoding: .utf8)!.dropFirst().dropLast().description
    }

    func testEncoding() {
        XCTAssertEqual(ExternalSessionScanner.encode("/Users/daniel.sanchezotero/projects/IDEm"), "-Users-daniel-sanchezotero-projects-IDEm")
        XCTAssertEqual(ExternalSessionScanner.encode("/a/.superpowers/x_y"), "-a--superpowers-x-y")
    }

    func testMatchesRootAndWorktreesOnly() throws {
        let root = "/work/app", wt = "/work/app-worktrees/feat", other = "/work/other"
        try write(dir: "-work-app", id: "a1", lines: [user("Fix the bug", cwd: root, sid: "a1"), assistant("ok")])
        try write(dir: "-work-app-worktrees-feat", id: "w1", lines: [user("Worktree task", cwd: wt, branch: "feat", sid: "w1")])
        try write(dir: "-work-other", id: "o1", lines: [user("Not mine", cwd: other, sid: "o1")])
        try write(dir: "-work-app-sibling", id: "s1", lines: [user("Sibling project", cwd: "/work/app-sibling", sid: "s1")])
        try write(dir: "-work-app-sub", id: "c1", lines: [user("From subdir", cwd: root + "/sub", sid: "c1")])
        let scanner = ExternalSessionScanner(baseDirectory: base)
        let none = scanner.scan(projectRoot: root)
        XCTAssertEqual(Set(none.map(\.id)), ["a1", "c1"])
        let all = scanner.scan(projectRoot: root, worktrees: [wt])
        XCTAssertEqual(Set(all.map(\.id)), ["a1", "w1", "c1"])
        XCTAssertEqual(all.first { $0.id == "w1" }?.branch, "feat")
    }

    func testTitleDerivation() throws {
        let root = "/p"
        try write(dir: "-p", id: "t1", lines: [#"{"type":"summary","summary":"Refactor the parser","leafUuid":"x"}"#, user("ignored prompt", cwd: root, sid: "t1")])
        let long = String(repeating: "x", count: 200)
        try write(dir: "-p", id: "t2", lines: [user("<command-name>/clear</command-name>", cwd: root, sid: "t2"), user("First line here\nsecond line", cwd: root, sid: "t2")])
        try write(dir: "-p", id: "t3", lines: [user(long, cwd: root, sid: "t3")])
        let r = ExternalSessionScanner(baseDirectory: base).scan(projectRoot: root)
        XCTAssertEqual(r.first { $0.id == "t1" }?.title, "Refactor the parser")
        XCTAssertEqual(r.first { $0.id == "t2" }?.title, "First line here")
        XCTAssertEqual(r.first { $0.id == "t3" }?.title.count, 80)
    }

    func testMalformedLinesSkippedAndSummaryFields() throws {
        let root = "/p"
        try write(dir: "-p", id: "m1", lines: ["{not json", "", user("Hello", cwd: root, branch: "dev", ts: "2026-12-01T10:00:00.000Z", sid: "m1"),
                                             "{\"type\":", assistant("Hi", ts: "2026-12-01T11:30:00.000Z"), "garbage"])
        try write(dir: "-p", id: "empty", lines: ["", "nope"])
        let r = ExternalSessionScanner(baseDirectory: base).scan(projectRoot: root)
        XCTAssertEqual(r.map(\.id), ["m1"])
        let s = try XCTUnwrap(r.first)
        XCTAssertEqual(s.messageCount, 2)
        XCTAssertEqual(s.cwd, root)
        XCTAssertEqual(s.branch, "dev")
        XCTAssertEqual(s.lastActivity, ExternalSessionScanner.date("2026-12-01T11:30:00.000Z"))
    }

    func testMissingBaseDirectoryIsEmpty() {
        XCTAssertTrue(ExternalSessionScanner(baseDirectory: base.appendingPathComponent("nope")).scan(projectRoot: "/p").isEmpty)
    }

    func testCachedByMtime() throws {
        let f = try write(dir: "-p", id: "c", lines: [user("One", cwd: "/p", sid: "c")])
        let scanner = ExternalSessionScanner(baseDirectory: base)
        XCTAssertEqual(scanner.scan(projectRoot: "/p").first?.title, "One")
        try (user("Two", cwd: "/p", sid: "c") + "\n").write(to: f, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: f.path)
        XCTAssertEqual(scanner.scan(projectRoot: "/p").first?.title, "Two")
    }

    func testConversionToTranscript() throws {
        let lines = [
            user("List files", cwd: "/p"),
            assistant("Looking."),
            #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"ls -la"}}]}}"#,
            #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"a\nb"}]}}"#,
            #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t2","name":"Read","input":{"file_path":"/p/x.swift"}}]}}"#,
            #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t2","is_error":true,"content":[{"type":"text","text":"nope"}]}]}}"#,
            #"{"type":"user","isMeta":true,"message":{"role":"user","content":"meta"}}"#,
            "{bad",
            assistant("Done."),
        ]
        try write(dir: "-p", id: "conv", lines: lines)
        let scanner = ExternalSessionScanner(baseDirectory: base)
        let s = try XCTUnwrap(scanner.scan(projectRoot: "/p").first)
        var t = Transcript()
        for e in scanner.events(for: s) { t.apply(e) }
        XCTAssertEqual(t.items.count, 5)
        guard case .user(_, let u, _) = t.items[0] else { return XCTFail("user") }
        XCTAssertEqual(u, "List files")
        guard case .agent(_, let a) = t.items[1] else { return XCTFail("agent") }
        XCTAssertEqual(a, "Looking.")
        guard case .tool(let bash) = t.items[2] else { return XCTFail("bash") }
        XCTAssertEqual(bash.title, "ls -la")
        XCTAssertEqual(bash.kind, .execute)
        XCTAssertEqual(bash.status, .completed)
        XCTAssertEqual(bash.text, "a\nb")
        guard case .tool(let read) = t.items[3] else { return XCTFail("read") }
        XCTAssertEqual(read.title, "Read /p/x.swift")
        XCTAssertEqual(read.status, .failed)
        XCTAssertEqual(read.text, "nope")
        guard case .agent(_, let d) = t.items[4] else { return XCTFail("done") }
        XCTAssertEqual(d, "Done.")
    }
}

@MainActor
final class ExternalSessionPanelTests: XCTestCase {
    private var tmp = ""

    override func setUp() async throws { tmp = canonicalPath(NSTemporaryDirectory() + "extui-\(UUID().uuidString)") ; try FileManager.default.createDirectory(atPath: tmp + "/store", withIntermediateDirectories: true) }
    override func tearDown() async throws { try? FileManager.default.removeItem(atPath: tmp) }

    private func panel(settings: AppSettings = AppSettings(), claudeHome: String) -> (AgentsPanel, SessionManager) {
        let m = SessionManager(projectRoot: tmp + "/proj", store: SessionStore(directory: URL(fileURLWithPath: tmp + "/store")), settings: settings,
                               projectSettings: ProjectSettings(), profiles: [])
        let p = AgentsPanel(manager: m, settings: settings, hosted: true,
                            externalScanner: ExternalSessionScanner(baseDirectory: URL(fileURLWithPath: claudeHome)))
        p.frame = NSRect(x: 0, y: 0, width: 400, height: 600)
        return (p, m)
    }

    private func fixture(_ name: String, messages: Int = 1) throws -> String {
        let dir = tmp + "/claude/" + ExternalSessionScanner.encode(tmp + "/proj")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let line = #"{"type":"user","cwd":"\#(tmp)/proj","gitBranch":"main","sessionId":"\#(name)","timestamp":"2026-12-01T10:00:00.000Z","message":{"role":"user","content":"Hello there"}}"#
        try String(repeating: line + "\n", count: messages)
            .write(toFile: dir + "/\(name).jsonl", atomically: true, encoding: .utf8)
        return tmp + "/claude"
    }

    func testSectionHiddenWhenEmpty() async throws {
        try FileManager.default.createDirectory(atPath: tmp + "/claude", withIntermediateDirectories: true)
        let (p, _) = panel(claudeHome: tmp + "/claude")
        await p.refreshExternal()
        p.sources = [.mine, .outside]
        XCTAssertFalse(p.sectionTitles.contains(AgentsPanel.outsideTitle))
    }

    func testSectionCollapsedThenSelectShowsReadOnlyTranscript() async throws {
        let home = try fixture("abc-123")
        let (p, _) = panel(claudeHome: home)
        await p.refreshExternal()
        XCTAssertEqual(p.sectionTitles, [], "outside sessions are not listed by default")
        XCTAssertTrue(p.externalRowTitles.isEmpty)
        p.sources = [.mine, .outside]
        XCTAssertEqual(p.sectionTitles, [AgentsPanel.outsideTitle])
        XCTAssertEqual(p.externalRowTitles, ["Hello there"])
        var resumed: ExternalSession?
        p.onResumeExternal = { resumed = $0 }
        let table = try XCTUnwrap(findTable(p.listPane))
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        XCTAssertEqual(p.selectedExternalSessionID, "abc-123")
        XCTAssertTrue(p.detailView.isReadOnlyExternal)
        XCTAssertEqual(p.detailView.transcript.itemCount, 0)
        for _ in 0..<100 where p.detailView.transcript.itemCount == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(p.detailView.transcript.itemCount, 1)
        XCTAssertTrue(p.detailView.headerNote.contains("Ran in Claude Code CLI · read-only"))
        XCTAssertTrue(p.detailView.resumeVisible)
        p.detailView.onResumeExternal?(try XCTUnwrap(p.detailView.externalSession))
        XCTAssertEqual(resumed?.id, "abc-123")
    }

    func testSelectingAnotherExternalSessionDiscardsPreviousLoad() async throws {
        let home = try fixture("first")
        _ = try fixture("second", messages: 2)
        let (p, _) = panel(claudeHome: home)
        await p.refreshExternal()
        let first = try XCTUnwrap(p.externalSessionsForTesting.first { $0.id == "first" })
        let second = try XCTUnwrap(p.externalSessionsForTesting.first { $0.id == "second" })
        let firstLoad = p.selectExternal(first)
        let secondLoad = p.selectExternal(second)
        await secondLoad.value
        await firstLoad.value
        XCTAssertEqual(p.detailView.externalSession?.id, "second")
        XCTAssertEqual(p.detailView.transcript.itemCount, 2)
    }

    func testHiddenWhenAgentsPluginOff() async throws {
        let home = try fixture("x")
        var s = AppSettings(); s.enabledPlugins.remove(.agents)
        let (p, _) = panel(settings: s, claudeHome: home)
        await p.refreshExternal()
        p.sources = [.mine, .outside]
        XCTAssertTrue(p.sectionTitles.isEmpty)
    }

    private func findTable(_ v: NSView) -> NSTableView? {
        if let t = v as? NSTableView { return t }
        for s in v.subviews { if let t = findTable(s) { return t } }
        return nil
    }
}
