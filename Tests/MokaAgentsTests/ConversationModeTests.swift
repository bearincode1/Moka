import XCTest
import AppKit
import MokaCore
@testable import MokaAgents

/// The Agents panel in conversation-only mode (the database window's SQL assistant): sessions are plain read-only
/// conversations in the project root, with no worktree, branch, PR or finish pieces.
@MainActor
final class ConversationModeTests: XCTestCase {
    private var root = ""
    private var managers: [SessionManager] = []
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        root = canonicalPath(NSTemporaryDirectory() + "conv-mode-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: root + "/proj", withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for m in managers { m.shutdown() }
        managers = []
        for w in windows { w.orderOut(nil) }
        windows = []
        try? await Task.sleep(nanoseconds: 300_000_000)
        try? FileManager.default.removeItem(atPath: root)
    }

    private func profile(_ scenario: String) throws -> AgentProfile {
        let path = try XCTUnwrap(Bundle.module.path(forResource: "fake_acp_agent", ofType: "py", inDirectory: "Fixtures"))
        return AgentProfile(id: "fake", name: "Fake", icon: "x", command: "/usr/bin/env", args: ["python3", path, scenario])
    }

    private func manager(_ scenario: String = "config", seed: [AgentSessionRecord] = []) throws -> SessionManager {
        let store = SessionStore(directory: URL(fileURLWithPath: root + "/store"))
        store.save(seed)
        let m = SessionManager(projectRoot: root + "/proj", store: store, settings: AppSettings(),
                               projectSettings: ProjectSettings(), profiles: [try profile(scenario)])
        managers.append(m)
        return m
    }

    private func waitFor(_ what: String, timeout: Double = 15, _ cond: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { XCTFail("timeout waiting for \(what)"); throw CancellationError() }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    private func record(_ title: String, conversation: Bool) -> AgentSessionRecord {
        var r = AgentSessionRecord(title: title, profileID: "fake", worktreePath: root + "/proj", branch: conversation ? "" : "main",
                                   baseBranch: conversation ? "" : "main", status: .idle)
        if conversation { r.conversationOnly = true; r.readOnly = true }
        return r
    }

    private func settle(_ v: NSView) {
        for _ in 0..<3 {
            v.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
    }

    private func host(_ panel: AgentsPanel) {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled, .resizable],
                           backing: .buffered, defer: false)
        win.contentView = panel
        panel.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        windows.append(win)
        settle(panel)
    }

    func testStartConversationCreatesReadOnlyConversation() async throws {
        let m = try manager()
        let a = try m.startConversation(title: "First", profileID: "fake", model: "model-a", effort: "low",
                                        prompt: "hello", attachments: [])
        let b = try m.startConversation(title: "Second", profileID: "fake", model: nil, effort: nil,
                                        prompt: "again", attachments: [])
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(m.sessions.count, 2, "every call makes a new record")
        for r in m.sessions {
            XCTAssertEqual(r.conversationOnly, true)
            XCTAssertEqual(r.readOnly, true)
            XCTAssertEqual(r.worktreePath, canonicalPath(root + "/proj"))
        }
        XCTAssertEqual(m.sessions.map(\.title), ["First", "Second"])
        try await waitFor("both turns") {
            [a, b].allSatisfy { id in m.lastAgentReply(id) != nil && !(m.sessions.first { $0.id == id }?.status.isActive ?? true) }
        }
        // Model and effort are applied the way a project draft's model is: before the first prompt.
        XCTAssertEqual(m.configOptions(a).first { $0.category == "model" }?.currentValue, "model-a")
        XCTAssertEqual(m.configOptions(a).first { $0.category == "thought_level" }?.currentValue, "low")
        XCTAssertEqual(m.configOptions(b).first { $0.category == "model" }?.currentValue, "model-b", "no model chosen: the agent's own")
        XCTAssertEqual(m.configOptions(b).first { $0.category == "thought_level" }?.currentValue, "high")
    }

    func testConversationModeDraftHidesWorktreeChoice() throws {
        let p = try profile("config")
        let plain = NewSessionDraftView(profiles: [p], defaultProfileID: "fake", isolationDefault: (isolate: false, busyTitle: nil),
                                        prefill: DraftPrefill())
        XCTAssertTrue(plain.showsWhereChoice)
        let chat = NewSessionDraftView(profiles: [p], defaultProfileID: "fake", isolationDefault: (isolate: true, busyTitle: "Other"),
                                       prefill: DraftPrefill(branchTitle: "feature"), conversationOnly: true)
        XCTAssertFalse(chat.showsWhereChoice)
        XCTAssertEqual(chat.busyLine, nil)
        chat.isInstalled = { _ in true }
        chat.promptText = "count rows"
        let r = try XCTUnwrap(chat.request)
        XCTAssertFalse(r.isolate, "a conversation never gets a worktree")
        XCTAssertNil(r.branchTitle)
        XCTAssertEqual(r.prompt, "count rows")
        XCTAssertEqual(chat.agentNames, ["Fake"], "the agent and model pickers stay")
        XCTAssertTrue(chat.modelTitles.contains(NewSessionDraftView.defaultModelTitle))
    }

    func testConversationModeListShowsOnlyConversations() throws {
        let m = try manager(seed: [record("Chat one", conversation: true), record("Feature work", conversation: false),
                                   record("Chat two", conversation: true)])
        let project = AgentsPanel(manager: m, settings: AppSettings(), hosted: false, externalScanner: nil)
        host(project)
        XCTAssertTrue(project.rowTitles.contains("Feature work"), "the default panel is unchanged")
        let chat = AgentsPanel(manager: m, settings: AppSettings(), hosted: false, externalScanner: nil, conversationsOnly: true)
        host(chat)
        XCTAssertEqual(Set(chat.rowTitles), ["Chat one", "Chat two"])
        let id = try XCTUnwrap(m.sessions.first { $0.title == "Chat one" }?.id)
        XCTAssertEqual(chat.contextMenuTitles(for: id), ["Open", "Rename…", "Stop", "Mark as Done", "Delete"],
                       "no worktree, finish or reveal items")
        XCTAssertEqual(chat.rowBranchTexts, ["", ""], "rows show no branch or checkout line")
    }

    func testConversationModeHidesSourcesFilter() throws {
        let m = try manager(seed: [record("Chat", conversation: true)])
        let chat = AgentsPanel(manager: m, settings: AppSettings(), hosted: false, externalScanner: nil, conversationsOnly: true)
        host(chat)
        XCTAssertNil(chat.visibleSourcesButtonForTesting, "no Mine / Outside filter without an outside scanner")
        let project = AgentsPanel(manager: m, settings: AppSettings(), hosted: false, externalScanner: nil)
        host(project)
        XCTAssertNotNil(project.visibleSourcesButtonForTesting, "the default panel keeps its filter")
    }

    func testConversationModeSelectsSessionOlderThanRecent() throws {
        var old = record("Old chat", conversation: true)
        old.lastActivity = Date().addingTimeInterval(-86_400 * 30)
        let m = try manager(seed: [old])
        let chat = AgentsPanel(manager: m, settings: AppSettings(), hosted: false, externalScanner: nil, conversationsOnly: true)
        host(chat)
        chat.select(old.id)
        XCTAssertEqual(chat.listMode, .history)
        XCTAssertEqual(chat.rowTitles, ["Old chat"])
        XCTAssertEqual(chat.selectedSessionID, old.id)
    }

    func testConversationModeDraftStartsAConversation() async throws {
        let m = try manager()
        let panel = AgentsPanel(manager: m, settings: AppSettings(), hosted: false, externalScanner: nil, conversationsOnly: true)
        host(panel)
        var routed = false
        panel.onStartDraft = { _ in routed = true }
        let draft = NewSessionDraftView(profiles: [try profile("config")], defaultProfileID: "fake",
                                        isolationDefault: (isolate: true, busyTitle: nil), prefill: DraftPrefill(),
                                        conversationOnly: true)
        draft.isInstalled = { _ in true }
        panel.showDraft(draft)
        draft.promptText = "how many orders?"
        draft.clickSend()
        XCTAssertFalse(routed, "the panel starts conversations itself")
        let rec = try XCTUnwrap(m.sessions.first)
        XCTAssertEqual(m.sessions.count, 1)
        XCTAssertEqual(rec.conversationOnly, true)
        XCTAssertEqual(rec.readOnly, true)
        XCTAssertEqual(panel.selectedSessionID, rec.id)
        XCTAssertFalse(panel.hasDraft)
    }

    func testDefaultPanelStillRoutesDraftsToTheHost() throws {
        let m = try manager()
        let panel = AgentsPanel(manager: m, settings: AppSettings(), hosted: false, externalScanner: nil)
        host(panel)
        var routed: NewSessionRequest?
        panel.onStartDraft = { routed = $0 }
        let draft = NewSessionDraftView(profiles: [try profile("config")], defaultProfileID: "fake",
                                        isolationDefault: (isolate: true, busyTitle: nil), prefill: DraftPrefill())
        draft.isInstalled = { _ in true }
        panel.showDraft(draft)
        draft.promptText = "go"
        draft.clickSend()
        XCTAssertEqual(routed?.prompt, "go")
        XCTAssertTrue(m.sessions.isEmpty)
    }
}
