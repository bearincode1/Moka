import XCTest
import AppKit
import MokaCore
import MokaGit
@testable import MokaAgents

@MainActor
final class AgentsUITests: XCTestCase {
    private var tempRoot = ""
    private var repo = ""
    private var storeDir = ""
    private var managers: [SessionManager] = []
    private var windows: [NSWindow] = []

    func testSessionChangeThrottleDeliversFirstAndLastChanges() async {
        let id = UUID()
        var delivered: [Int] = []
        var latest = 0
        let trailing = expectation(description: "last change is delivered")
        let throttle = SessionChangeThrottle { _ in
            delivered.append(latest)
            if delivered.count == 2 { trailing.fulfill() }
        }
        for index in 0..<10 {
            latest = index
            throttle.submit(id)
        }
        XCTAssertEqual(delivered, [0])
        await fulfillment(of: [trailing], timeout: 0.15)
        XCTAssertEqual(delivered, [0, 9])
    }

    func testTranscriptPaneCoalescesStreamingUpdates() async throws {
        let session = record("Streaming", .idle)
        let manager = try makeManager(seed: [session])
        let pane = SessionTranscriptPane(manager: manager, sessionID: session.id)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = pane
        windows.append(window)
        let initialUpdates = pane.updateCount
        for index in 0..<50 {
            manager.record(session.id, .user(text: "Message \(index)", attachments: []))
        }
        XCTAssertEqual(pane.updateCount - initialUpdates, 1)
        try await waitFor("trailing transcript update") { pane.itemCount == 50 }
        XCTAssertEqual(pane.updateCount - initialUpdates, 2)
    }

    func testReviewCoalescesStreamingUpdates() async throws {
        let session = record("Review", .idle)
        let manager = try makeManager(seed: [session])
        let review = ReviewChangesView(manager: manager, sessionID: session.id, settings: AppSettings())
        var lockReads = 0
        review.composerLock = { _ in lockReads += 1; return nil }
        let initialReads = lockReads
        for _ in 0..<50 {
            manager.record(session.id, .update(["sessionUpdate": "agent_message_chunk",
                                               "content": ["type": "text", "text": "a"]]))
        }
        XCTAssertEqual(lockReads - initialReads, 1)
        try await waitFor("trailing review update") { lockReads >= initialReads + 2 }
        XCTAssertEqual(lockReads - initialReads, 2)
    }

    override func setUp() async throws {
        tempRoot = canonicalPath(NSTemporaryDirectory() + "ui-\(UUID().uuidString)")
        repo = tempRoot + "/proj"
        storeDir = tempRoot + "/store"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: storeDir, withIntermediateDirectories: true)
        for args in [["init", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@example.com"],
                     ["config", "commit.gpgsign", "false"]] {
            _ = try await Shell.output("git", args, cwd: repo)
        }
        try "hello".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        _ = try await Shell.output("git", ["add", "-A"], cwd: repo)
        _ = try await Shell.output("git", ["commit", "-m", "init"], cwd: repo)
    }

    override func tearDown() async throws {
        for m in managers { m.shutdown() }
        managers = []
        for w in windows { w.orderOut(nil) }
        windows = []
        try? await Task.sleep(nanoseconds: 300_000_000)
        try? FileManager.default.removeItem(atPath: tempRoot)
    }

    private func fakeProfile(_ id: String, _ scenario: String) throws -> AgentProfile {
        let path = try XCTUnwrap(Bundle.module.path(forResource: "fake_acp_agent", ofType: "py", inDirectory: "Fixtures"))
        return AgentProfile(id: id, name: "Fake \(id)", icon: "sparkles", command: "/usr/bin/env", args: ["python3", path, scenario])
    }

    private func makeManager(seed: [AgentSessionRecord] = [], transcripts: [UUID: [TranscriptEvent]] = [:],
                             profiles: [AgentProfile]? = nil) throws -> SessionManager {
        let store = SessionStore(directory: URL(fileURLWithPath: storeDir))
        if !seed.isEmpty { store.save(seed) }
        for (id, evs) in transcripts { for e in evs { store.appendTranscript(e.data(), session: id) } }
        let m = SessionManager(projectRoot: repo, store: store, settings: AppSettings(), projectSettings: ProjectSettings(),
                               profiles: try profiles ?? [fakeProfile("perm", "permission"), fakeProfile("silent", "silent")])
        managers.append(m)
        return m
    }

    private func record(_ title: String, _ status: SessionStatus, profile: String = "perm", ago: TimeInterval = 120,
                        stat: DiffStat? = nil, unread: Bool = false) -> AgentSessionRecord {
        var r = AgentSessionRecord(title: title, profileID: profile, worktreePath: tempRoot + "/wt-" + title.prefix(6),
                                   branch: "agent/x", baseBranch: "main", status: status, unread: unread, diffStat: stat)
        r.lastActivity = Date().addingTimeInterval(-ago)
        return r
    }

    private func host(_ panel: AgentsPanel, _ w: CGFloat, _ h: CGFloat) -> NSWindow {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: w, height: h), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        win.contentView = panel
        panel.frame = NSRect(x: 0, y: 0, width: w, height: h)
        windows.append(win)
        settle(panel)
        return win
    }

    private func settle(_ v: NSView) {
        for _ in 0..<4 {
            v.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.06))
        }
        v.layoutSubtreeIfNeeded()
    }

    private func allViews(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(allViews) }
    private func button(_ v: NSView, titled t: String) -> NSButton? { allViews(v).compactMap { $0 as? NSButton }.first { $0.title == t } }

    private func waitFor(_ what: String, timeout: Double = 15, _ cond: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { XCTFail("timeout waiting for \(what)"); throw CancellationError() }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    func testStandaloneChatSendsPinnedExcerptOnceWithoutGit() async throws {
        let profile = try fakeProfile("sql", "echo-context")
        let manager = SessionManager(projectRoot: tempRoot + "/console-workspace",
                                     store: SessionStore(directory: URL(fileURLWithPath: storeDir)),
                                     settings: AppSettings(), projectSettings: ProjectSettings(), profiles: [profile])
        managers.append(manager)
        let id = try manager.conversation(title: "SQL Assistant", profileID: profile.id)
        XCTAssertEqual(try manager.conversation(title: "SQL Assistant", profileID: profile.id), id)
        XCTAssertFalse(manager.isLive(id))
        let detail = SessionDetailView(manager: manager, settings: AppSettings())
        detail.show(id)
        for dark in [true, false] {   // under the Roast look and the plain one
            RoastTestTheme.with(dark: dark, roast: dark) {
                detail.show(id)
                let titles = allViews(detail).compactMap { $0 as? NSButton }.filter { !$0.isHidden }.map(\.title)
                XCTAssertFalse(titles.contains { $0.hasPrefix("Finish") || $0 == "Changes" || $0 == "Review" }, "a chat has nothing to review or finish: \(titles)")
            }
        }
        XCTAssertFalse(SessionDetailView.headerSubtitle(try XCTUnwrap(manager.sessions.first), agent: "Fake", inPlace: true, model: nil, cost: nil, changedFiles: 0)
            .contains("Current checkout"), "a chat has no checkout")
        detail.suggestions = [.selection(path: "/console.sql", root: nil, text: "SELECT 12", startLine: 2, endLine: 2)]
        let attach = try XCTUnwrap(detail.chipsForTesting.onAddSuggestion)
        attach(0)
        detail.suggestions = [.selection(path: "/console.sql", root: nil, text: "SELECT 99", startLine: 3, endLine: 3)]
        detail.composerText = "Explain this"
        detail.send()
        func replies() -> [String] {
            manager.transcript(id).items.compactMap { if case .agent(_, let text) = $0 { return text }; return nil }
        }
        try await waitFor("pinned SQL") { replies().count == 1 && manager.sessions.first?.status == .idle }
        XCTAssertTrue(replies()[0].contains("SELECT 12"))
        XCTAssertFalse(replies()[0].contains("SELECT 99"))
        detail.composerText = "Next question"
        detail.send()
        try await waitFor("follow-up") { replies().count == 2 && manager.sessions.first?.status == .idle }
        XCTAssertFalse(replies()[1].contains("SELECT"))
    }

    private func seedSet() -> ([AgentSessionRecord], [UUID: [TranscriptEvent]]) {
        let a = record("Fix the login redirect when the session expires and the user is sent to a very long URL", .doneUnreviewed,
                       ago: 130, stat: DiffStat(added: 42, removed: 7, files: 3), unread: true)
        let b = record("Refactor invoice export", .idle, profile: "silent", ago: 3600)
        let c = record("Old spike", .done, ago: 86400 * 2)
        let d = record("Crashed run", .failed, ago: 600)
        let wt = a.worktreePath
        let ev: [TranscriptEvent] = [
            .user(text: "Fix the login redirect.\nIt loops when the session cookie is stale.", attachments: ["LoginController.php"]),
            .update(["sessionUpdate": "agent_thought_chunk", "content": ["type": "text", "text": "Looking at the middleware first."]]),
            .update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text":
                "I found the **root cause** in `AuthMiddleware`.\n\nThe redirect used the stale URL:\n\n```php\nreturn redirect($request->fullUrl());\n```\n\nPlan:\n- clear the cookie\n- redirect to `/login`\n1. add a test\n2. run the suite"]]),
            .update(["sessionUpdate": "tool_call", "toolCallId": "t1", "title": "Edit src/Auth/AuthMiddleware.php", "kind": "edit",
                     "status": "completed", "locations": [["path": "src/a.php", "line": 12]],
                     "content": [["type": "diff", "path": wt + "/src/a.php", "oldText": "return redirect($request->fullUrl());\n", "newText": "return redirect('/login');\n"]]]),
            .update(["sessionUpdate": "plan", "entries": [["content": "Reproduce the loop", "status": "completed"],
                                                           ["content": "Fix the redirect", "status": "in_progress"],
                                                           ["content": "Add regression test", "status": "pending"]]]),
            .permission(id: UUID(), params: ["toolCall": ["toolCallId": "t2", "title": "Run php artisan test", "kind": "execute", "status": "pending"],
                                             "options": [["optionId": "allow", "name": "Allow once", "kind": "allow_once"],
                                                         ["optionId": "reject", "name": "Reject", "kind": "reject_once"]]]),
            .error(text: "Something went wrong while running the tests"),
        ]
        return ([a, b, c, d], [a.id: ev])
    }

    // MARK: Tests

    func testNarrowAndWideLayoutsDoNotOverlap() throws {
        let (recs, tr) = seedSet()
        let m = try makeManager(seed: recs, transcripts: tr)
        let panel = AgentsPanel(manager: m, settings: AppSettings())
        panel.select(recs[0].id)

        let narrow = host(panel, 400, 800)
        XCTAssertFalse(panel.isSideBySide)
        var l = panel.listPane.convert(panel.listPane.bounds, to: panel)
        var d = panel.detailPane.convert(panel.detailPane.bounds, to: panel)
        XCTAssertFalse(l.intersects(d), "narrow: \(l) vs \(d)")
        XCTAssertGreaterThan(l.height, 80); XCTAssertGreaterThan(d.height, 150)
        XCTAssertLessThanOrEqual(l.width, 401); XCTAssertEqual(l.width, d.width, accuracy: 1)
        snapshot(panel, "agents-narrow", dark: false)
        snapshot(panel, "agents-narrow", dark: true)

        panel.frame = NSRect(x: 0, y: 0, width: 1200, height: 500)
        narrow.setContentSize(NSSize(width: 1200, height: 500))
        settle(panel)
        XCTAssertTrue(panel.isSideBySide)
        l = panel.listPane.convert(panel.listPane.bounds, to: panel)
        d = panel.detailPane.convert(panel.detailPane.bounds, to: panel)
        XCTAssertFalse(l.intersects(d), "wide: \(l) vs \(d)")
        XCTAssertGreaterThan(l.width, 150); XCTAssertGreaterThan(d.width, 300)
        XCTAssertEqual(l.height, d.height, accuracy: 1)
        snapshot(panel, "agents-wide", dark: false)
        snapshot(panel, "agents-wide", dark: true)
    }

    private func snapshot(_ v: NSView, _ name: String, dark: Bool) {
        guard let dir = ProcessInfo.processInfo.environment["MOKA_SNAPSHOT_DIR"] else { return }
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        v.window?.appearance = appearance
        v.appearance = appearance
        settle(v)
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: dir + "/\(name)\(dark ? "-dark" : "").png"))
        }
        v.window?.appearance = nil
        v.appearance = nil
    }

    func testSessionDetailTranscriptSnapshots() throws {
        var rec = record("Fix login redirect", .idle, profile: "silent", stat: DiffStat(added: 42, removed: 7, files: 3))
        rec.branch = "agent/fix-login-redirect"
        let long = (1...40).map { "tests/Feature/Case\($0)Test.php  PASS  0.0\($0 % 10)s" }.joined(separator: "\n")
        func tool(_ id: String, _ title: String, _ kind: String, _ status: String, text: String? = nil, extra: [String: Any] = [:]) -> TranscriptEvent {
            var u: [String: Any] = ["sessionUpdate": "tool_call", "toolCallId": id, "title": title, "kind": kind, "status": status]
            if let text { u["content"] = [["type": "content", "content": ["type": "text", "text": text]]] }
            for (k, v) in extra { u[k] = v }
            return .update(u)
        }
        let ev: [TranscriptEvent] = [
            .user(text: "Fix the login redirect. It loops when the session cookie is stale.", attachments: []),
            .update(["sessionUpdate": "agent_thought_chunk", "content": ["type": "text", "text": "Looking at the middleware first."]]),
            .update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text":
                "I found the **root cause** in `AuthMiddleware`: the redirect reuses the stale URL.\n\n- clear the cookie\n- redirect to `/login`\n\n```php\nreturn redirect('/login');\n```"]]),
            tool("t1", "Read src/Auth/AuthMiddleware.php", "read", "completed", text: "```php\n<?php\nclass AuthMiddleware {}\n```"),
            tool("t2", "grep -rn \"fullUrl\" src/ app/ routes/ tests/ --include=*.php --exclude-dir=vendor --exclude-dir=node_modules", "search", "completed", text: ""),
            tool("t3", "php artisan test --filter=Auth", "execute", "completed", text: "```\n" + long + "\n```"),
            tool("t4", "Edit src/Auth/AuthMiddleware.php", "edit", "completed",
                 extra: ["locations": [["path": "src/Auth/AuthMiddleware.php", "line": 12]],
                         "content": [["type": "diff", "path": rec.worktreePath + "/src/Auth/AuthMiddleware.php", "oldText": "a\nreturn redirect($request->fullUrl());\nb\n", "newText": "a\nreturn redirect('/login');\nlogout();\nb\n"]]]),
            tool("t5", "npm run build", "execute", "failed", text: "error: build failed"),
            tool("t6", "composer install", "execute", "in_progress"),
            .update(["sessionUpdate": "plan", "entries": [["content": "Reproduce the loop", "status": "completed"],
                                                           ["content": "Fix the redirect", "status": "in_progress"],
                                                           ["content": "Add regression test", "status": "pending"]]]),
            .permission(id: UUID(), params: ["toolCall": ["toolCallId": "t7", "title": "Run php artisan test", "kind": "execute", "status": "pending"],
                                             "options": [["optionId": "allow", "name": "Allow once", "kind": "allow_once"],
                                                         ["optionId": "reject", "name": "Reject", "kind": "reject_once"]]]),
        ]
        let m = try makeManager(seed: [rec], transcripts: [rec.id: ev])
        let detail = SessionDetailView(manager: m, settings: AppSettings())
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 980), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        win.contentView = detail
        detail.frame = NSRect(x: 0, y: 0, width: 560, height: 980)
        windows.append(win)
        detail.show(rec.id)
        settle(detail)
        snapshot(detail, "session-detail", dark: false)
        snapshot(detail, "session-detail", dark: true)
        // Expand the long-output tool call and the edit.
        for v in allViews(detail) where String(describing: type(of: v)).hasSuffix("ClickRow") { v.mouseDown(with: NSEvent()) }
        settle(detail)
        snapshot(detail, "session-detail-expanded", dark: false)
        snapshot(detail, "session-detail-expanded", dark: true)
    }

    func testSessionDetailShowsAndChangesAdvertisedModelAndEffort() async throws {
        let m = try makeManager(profiles: [fakeProfile("config", "config")])
        let id = try await m.start(title: nil, prompt: "Keep the default response short", attachments: [],
                                   profileID: "config", isolate: false, inPlaceRoot: repo)
        try await waitFor("ACP config options") { m.configOptions(id).count == 2 }

        let detail = SessionDetailView(manager: m, settings: AppSettings())
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        win.contentView = detail
        detail.frame = NSRect(x: 0, y: 0, width: 720, height: 900)
        windows.append(win)
        detail.show(id)
        settle(detail)
        // Model and effort live in the agent chip's menu, which names the current model.
        XCTAssertTrue(detail.agentChipTitle.hasSuffix("Model B"), detail.agentChipTitle)
        XCTAssertTrue(detail.agentMenuTitlesForTesting.contains("High"), "\(detail.agentMenuTitlesForTesting)")

        await detail.selectConfigOption(category: "model", value: "model-a")
        try await waitFor("model change") { m.configOptions(id).first { $0.id == "model" }?.currentValue == "model-a" }
    }

    /// A session left by an agent that is no longer configured (Xal, once) still lists and opens with its transcript.
    func testSessionOfARemovedAgentOpensWithItsTranscript() throws {
        let rec = record("Old Xal work", .idle, profile: "xal")
        let m = try makeManager(seed: [rec], transcripts: [rec.id: [
            .user(text: "say hello", attachments: []),
            .update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "hello from Xal"]])]])
        XCTAssertNil(m.profile("xal"))
        let panel = AgentsPanel(manager: m, settings: AppSettings())
        _ = host(panel, 1100, 800)
        XCTAssertEqual(panel.rowTitlesForTesting, ["Old Xal work"])

        let detail = SessionDetailView(manager: m, settings: AppSettings())
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        win.contentView = detail
        detail.frame = NSRect(x: 0, y: 0, width: 720, height: 900)
        windows.append(win)
        detail.show(rec.id)
        settle(detail)

        let shown = allViews(detail).compactMap { ($0 as? NSTextView)?.string ?? ($0 as? NSTextField)?.stringValue }.joined(separator: "\n")
        XCTAssertTrue(shown.contains("Old Xal work"), "the header names the session")
        XCTAssertTrue(shown.contains("say hello"), shown)
        XCTAssertTrue(shown.contains("hello from Xal"), shown)
    }

    func testFileChangeStyleColoursByKind() {
        let font = NSFont.systemFont(ofSize: 12)
        let del = FileChangeStyle.attributed(path: "a.php", oldPath: nil, kind: .deleted, font: font)
        XCTAssertNotNil(del.attribute(.strikethroughStyle, at: 0, effectiveRange: nil))
        let ren = FileChangeStyle.attributed(path: "b.php", oldPath: "a.php", kind: .renamed, font: font)
        XCTAssertEqual(ren.string, "a.php → b.php")
        let add = FileChangeStyle.attributed(path: "c.php", oldPath: nil, kind: .added, font: font)
        XCTAssertNil(add.attribute(.strikethroughStyle, at: 0, effectiveRange: nil))
        XCTAssertEqual(stripCodeFences("```php\nx\n```\n"), "x")
    }

    func testRowsFlatAndCounters() async throws {
        let (recs, _) = seedSet()
        let m = try makeManager(seed: recs)
        let panel = AgentsPanel(manager: m, settings: AppSettings())
        _ = host(panel, 400, 800)
        XCTAssertEqual(panel.sectionTitles, [], "one flat list: no status groups")
        XCTAssertEqual(panel.rowTitles, [recs[0].title, "Crashed run", "Refactor invoice export", "Old spike"], "newest first, done included")

        let p1 = try await m.start(title: "perm one", prompt: "go", attachments: [], profileID: "perm")
        let p2 = try await m.start(title: "perm two", prompt: "go", attachments: [], profileID: "perm")
        _ = try await m.start(title: "silent one", prompt: "go", attachments: [], profileID: "silent")
        try await waitFor("two need approval") { m.counts.needsUser == 2 && m.counts.working == 1 }
        try await Task.sleep(nanoseconds: 150_000_000)
        settle(panel)
        XCTAssertEqual(panel.headerText, "1 working · 2 need you")
        XCTAssertEqual(panel.sectionTitles, [])
        XCTAssertEqual(Set(panel.rowTitles.prefix(3)), ["perm one", "perm two", "silent one"], "the new sessions are the newest")
        XCTAssertNotNil(button(panel, titled: "Allow"))
        _ = (p1, p2)
    }

    /// Flows were removed: the sessions they started stay out of the list, whatever the filter.
    func testFlowSessionsAreNotListed() throws {
        var flow = record("Flow coder", .idle, profile: "silent", ago: 60)
        flow.startedFrom = .flow
        let direct = record("Started here", .idle, profile: "silent", ago: 30)
        let legacy = record("Stored before origins", .idle, profile: "silent", ago: 90)
        let m = try makeManager(seed: [direct, legacy, flow])
        let panel = AgentsPanel(manager: m, settings: AppSettings(), externalScanner: nil)
        _ = host(panel, 400, 800)
        XCTAssertEqual(panel.rowTitles, ["Started here", "Stored before origins"], "flow sessions stay out of the list")

        panel.sources = SessionSources(rawValue: ~0)
        settle(panel)
        XCTAssertEqual(panel.rowTitles, ["Started here", "Stored before origins"])
        panel.select(flow.id)
        settle(panel)
        XCTAssertEqual(panel.rowTitles, ["Started here", "Stored before origins"], "selecting one does not list it")
    }

    func testRowKeepsTheBranchUnderTheTitle() throws {
        var rec = record("Fix login redirect", .idle, profile: "silent")
        rec.branch = "agent/fix-login-redirect"
        let m = try makeManager(seed: [rec])
        let panel = AgentsPanel(manager: m, settings: AppSettings(), externalScanner: nil)
        _ = host(panel, 400, 800)
        let row = try XCTUnwrap(allViews(panel.listPane).compactMap { $0 as? SessionRowView }.first)
        XCTAssertEqual(row.titleText, "Fix login redirect", "the branch is not on the title line")
        XCTAssertEqual(row.branchText, "wt", "where it works; the branch is in the tooltip")
        XCTAssertTrue(row.toolTip?.contains("agent/fix-login-redirect") ?? false, "the branch is in the tooltip")
        XCTAssertEqual(row.lineTexts.dropFirst().first?.hasSuffix(" · wt"), true, "the agent line, under the title")
        XCTAssertTrue(row.contentFitsHeight)
    }

    func testStartRecordsWhereTheSessionCameFrom() async throws {
        let m = try makeManager()
        let direct = try await m.start(title: "direct", prompt: "go", attachments: [], profileID: "silent",
                                       isolate: false, inPlaceRoot: repo)
        let flow = try await m.start(title: "flow", prompt: "go", attachments: [], profileID: "silent",
                                     isolate: false, inPlaceRoot: repo, origin: .flow)
        XCTAssertEqual(m.sessions.first { $0.id == direct }?.origin, .agents)
        XCTAssertEqual(m.sessions.first { $0.id == flow }?.origin, .flow)
        let stored = SessionStore(directory: URL(fileURLWithPath: storeDir)).load()
        XCTAssertEqual(stored.first { $0.id == flow }?.startedFrom, .flow, "it survives a relaunch")
    }

    func testInlineAllowAnswersPermission() async throws {
        let m = try makeManager()
        let panel = AgentsPanel(manager: m, settings: AppSettings())
        _ = host(panel, 400, 800)
        let id = try await m.start(title: "perm", prompt: "go", attachments: [], profileID: "perm")
        try await waitFor("needsApproval") { m.sessions.first { $0.id == id }?.status == .needsApproval }
        try await Task.sleep(nanoseconds: 150_000_000)
        settle(panel)
        let allow = try XCTUnwrap(button(panel, titled: "Allow"))
        XCTAssertNotNil(button(panel, titled: "Deny"))
        let row = try XCTUnwrap(allViews(panel).compactMap { $0 as? SessionRowView }.first)
        XCTAssertTrue(row.contentFitsHeight, "title, branch, the pending tool call and the buttons fit the approval row")
        allow.performClick(nil)
        try await waitFor("doneUnreviewed") { m.sessions.first { $0.id == id }?.status == .doneUnreviewed }
        let answered = m.transcript(id).items.contains { if case .permission(_, _, "allow") = $0 { return true }; return false }
        XCTAssertTrue(answered)
    }

    func testToolCardLinkOpensFile() throws {
        let (recs, tr) = seedSet()
        let m = try makeManager(seed: recs, transcripts: tr)
        let panel = AgentsPanel(manager: m, settings: AppSettings())
        var opened: [(String, Int)] = []
        panel.onOpenFile = { opened.append(($0, $1)) }
        _ = host(panel, 400, 900)
        panel.select(recs[0].id)
        settle(panel)
        // Tool output is collapsed by default; clicking the row expands it inline.
        XCTAssertNil(button(panel, titled: "src/a.php:12"))
        for v in allViews(panel) where String(describing: type(of: v)).hasSuffix("ClickRow") { v.mouseDown(with: NSEvent()) }
        settle(panel)
        let link = try XCTUnwrap(button(panel, titled: "src/a.php:12"))
        link.performClick(nil)
        XCTAssertEqual(opened.count, 1)
        XCTAssertEqual(opened.first?.0, recs[0].worktreePath + "/src/a.php")
        XCTAssertEqual(opened.first?.1, 12)
    }

    func testMarkdownSubset() {
        let f = NSFont.systemFont(ofSize: 13), c = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let s = MarkdownRenderer.render("Hi **bold** and `code`\n\n```\nlet x = 1\n```\n- one\n1. two", font: f, codeFont: c)
        XCTAssertEqual(s.string, "Hi bold and code\nlet x = 1\n•\tone\n1.\ttwo")
        let boldAt = (s.string as NSString).range(of: "bold").location
        XCTAssertTrue((s.attribute(.font, at: boldAt, effectiveRange: nil) as? NSFont)?.fontDescriptor.symbolicTraits.contains(.bold) ?? false)
        let codeAt = (s.string as NSString).range(of: "let").location
        XCTAssertEqual((s.attribute(.font, at: codeAt, effectiveRange: nil) as? NSFont)?.isFixedPitch, true)
        XCTAssertNotNil(s.attribute(.mokaBlock, at: codeAt, effectiveRange: nil), "code blocks sit on a rounded panel")
    }

    func testMarkdownTableIsATextTableWithInlineMarkdown() throws {
        let f = NSFont.systemFont(ofSize: 13), c = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let md = "Before\n\n| Option | Moves to Tasting |\n|---|:---|\n| **A. Milestones** | Workflow `done` |\n| B | Never |\n\nAfter?"
        let s = MarkdownRenderer.render(md, font: f, codeFont: c)
        let ns = s.string as NSString
        XCTAssertFalse(s.string.contains("**"), "cell markdown is rendered, not shown raw")
        XCTAssertFalse(s.string.contains("|"))
        XCTAssertFalse(s.string.contains("---"))
        func block(_ text: String) throws -> NSTextTableBlock {
            let at = ns.range(of: text).location
            XCTAssertNotEqual(at, NSNotFound, text)
            let style = try XCTUnwrap(s.attribute(.paragraphStyle, at: at, effectiveRange: nil) as? NSParagraphStyle)
            return try XCTUnwrap(style.textBlocks.first as? NSTextTableBlock, "\(text) sits in a table cell")
        }
        let a = try block("A. Milestones"), never = try block("Never"), header = try block("Moves to Tasting")
        XCTAssertTrue(a.table === never.table && a.table === header.table, "one table")
        XCTAssertEqual(a.table.numberOfColumns, 2)
        XCTAssertEqual([header.startingRow, header.startingColumn], [0, 1])
        XCTAssertEqual([a.startingRow, a.startingColumn], [1, 0])
        XCTAssertEqual([never.startingRow, never.startingColumn], [2, 1])
        let boldAt = ns.range(of: "A. Milestones").location
        XCTAssertTrue((s.attribute(.font, at: boldAt, effectiveRange: nil) as? NSFont)?.fontDescriptor.symbolicTraits.contains(.bold) ?? false)
        let headerAt = ns.range(of: "Option").location
        XCTAssertTrue((s.attribute(.font, at: headerAt, effectiveRange: nil) as? NSFont)?.fontDescriptor.symbolicTraits.contains(.bold) ?? false,
                      "the header row is bold")
        XCTAssertNotNil(s.attribute(.mokaPill, at: ns.range(of: "done").location, effectiveRange: nil), "inline code in a cell")
        let afterAt = ns.range(of: "After?").location
        let after = s.attribute(.paragraphStyle, at: afterAt, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertTrue(after?.textBlocks.isEmpty ?? true, "the paragraph after the table is not in it")
        XCTAssertTrue(s.string.hasPrefix("Before\n"))
    }

    func testSelectKeepsReadyForReviewUntilMarkedReviewed() throws {
        let (recs, _) = seedSet()
        let m = try makeManager(seed: recs)
        let panel = AgentsPanel(manager: m, settings: AppSettings())
        _ = host(panel, 400, 800)
        panel.select(recs[0].id)
        let r = try XCTUnwrap(m.sessions.first { $0.id == recs[0].id })
        XCTAssertEqual(r.status, .doneUnreviewed)
        XCTAssertFalse(r.unread)
        m.markReviewed(recs[0].id)
        XCTAssertEqual(m.sessions.first { $0.id == recs[0].id }?.status, .idle)
    }

    func testTranscriptScrollStickiness() throws {
        func items(_ n: Int) -> [TranscriptItem] { (0..<n).map { .agent(id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", $0))!, text: "line \($0)\n\nmore text") } }
        let ctx = { TranscriptContext(font: .systemFont(ofSize: 13), codeFont: .monospacedSystemFont(ofSize: 12, weight: .regular),
                                      worktree: "", queuedUserIDs: [], onOpenFile: { _, _ in }, onAnswer: { _, _ in }) }
        let t = TranscriptView(context: ctx)
        t.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        let win = NSWindow(contentRect: t.frame, styleMask: [.titled], backing: .buffered, defer: false)
        win.contentView = t; windows.append(win)
        t.update(items(30), forceBottom: true); settle(t)
        let clip = t.scrollView.contentView
        func atBottom() -> Bool { clip.bounds.maxY >= t.documentHeight - 2 }
        XCTAssertTrue(atBottom())
        t.update(items(31)); settle(t)
        XCTAssertTrue(atBottom(), "stays at bottom on new content")
        clip.scroll(to: .zero); t.scrollView.reflectScrolledClipView(clip); settle(t)
        t.update(items(33)); settle(t)
        XCTAssertEqual(clip.bounds.origin.y, 0, accuracy: 1, "user scrolled up: no snap back")
        clip.scroll(to: NSPoint(x: 0, y: t.documentHeight - clip.bounds.height)); t.scrollView.reflectScrolledClipView(clip); settle(t)
        t.update(items(35)); settle(t)
        XCTAssertTrue(atBottom(), "back at bottom: sticks again")
    }

    /// Dictation is for drafts: the conversation's own message box has no microphone, even where dictation is on.
    func testConversationComposerHasNoMic() throws {
        final class Engine: DictationEngine {
            func start(onEvent: @escaping @MainActor (DictationEvent) -> Void) {}
            func stop() {}
        }
        let saved = DictationController.shared
        DictationController.shared = DictationController(engine: Engine(), isAvailable: { true })
        defer { DictationController.shared = saved }
        let m = try makeManager(seed: [record("Fix login", .idle)])
        let detail = SessionDetailView(manager: m, settings: AppSettings())
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        win.contentView = detail
        windows.append(win)
        func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(all) }
        XCTAssertTrue(all(detail).contains { $0 is ComposerTextView }, "the conversation has its composer")
        XCTAssertFalse(all(detail).contains { $0 is DictationButton })
    }
}
