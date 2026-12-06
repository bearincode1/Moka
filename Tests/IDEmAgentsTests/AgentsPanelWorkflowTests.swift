import XCTest
import AppKit
import IDEmCore
@testable import IDEmAgents

/// The Agents tab's rules for sessions a workflow started: no Finish or Delete, their own section, a composer the host
/// can lock.
@MainActor
final class AgentsPanelWorkflowTests: XCTestCase {
    private var root = ""
    private var managers: [SessionManager] = []
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        root = canonicalPath(NSTemporaryDirectory() + "agents-workflow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: root + "/proj", withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for m in managers { m.shutdown() }
        managers = []
        for w in windows { w.orderOut(nil) }
        windows = []
        try? FileManager.default.removeItem(atPath: root)
    }

    private func record(_ title: String, origin: SessionOrigin?, ago: TimeInterval = 60) -> AgentSessionRecord {
        var r = AgentSessionRecord(title: title, profileID: "silent", worktreePath: root + "/wt-" + title.prefix(4),
                                   branch: "agent/x", baseBranch: "main", status: .idle)
        r.startedFrom = origin
        r.lastActivity = Date().addingTimeInterval(-ago)
        return r
    }

    private func manager(_ seed: [AgentSessionRecord]) -> SessionManager {
        let store = SessionStore(directory: URL(fileURLWithPath: root + "/store"))
        store.save(seed)
        let m = SessionManager(projectRoot: root + "/proj", store: store, settings: AppSettings(),
                               projectSettings: ProjectSettings(), profiles: [])
        managers.append(m)
        return m
    }

    private func host(_ panel: AgentsPanel) {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.titled, .resizable],
                           backing: .buffered, defer: false)
        win.contentView = panel
        panel.frame = NSRect(x: 0, y: 0, width: 1100, height: 700)
        windows.append(win)
        settle(panel)
    }

    private func settle(_ v: NSView) {
        for _ in 0..<3 {
            v.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
    }

    private func allViews(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(allViews) }
    private func visibleButton(_ v: NSView, _ title: String) -> NSButton? {
        allViews(v).compactMap { $0 as? NSButton }.first { $0.title == title && !$0.isHiddenOrHasHiddenAncestor }
    }

    // MARK: Tests

    func testWorkflowSessionsHideFinishAndDelete() throws {
        let step = record("Run · Code", origin: .workflow)
        let direct = record("Started here", origin: .agents)
        let panel = AgentsPanel(manager: manager([step, direct]), settings: AppSettings(), externalScanner: nil)
        panel.showsWorkflowSessions = true
        host(panel)

        XCTAssertEqual(panel.contextMenuTitles(for: direct.id).filter { ["Finish…", "Delete"].contains($0) }, ["Finish…", "Delete"])
        let menu = panel.contextMenuTitles(for: step.id)
        XCTAssertFalse(menu.contains("Finish…"), "\(menu)")
        XCTAssertFalse(menu.contains("Delete"), "\(menu)")
        XCTAssertTrue(menu.contains("Open"), "the other actions stay: \(menu)")

        panel.select(direct.id)
        settle(panel)
        XCTAssertNotNil(visibleButton(panel.detailPane, "Finish…"))
        panel.select(step.id)
        settle(panel)
        XCTAssertNil(visibleButton(panel.detailPane, "Finish…"), "the run's Finish owns the branch and worktree")

        // The host may withhold Finish from other sessions too.
        panel.canFinish = { $0 != direct.id }
        XCTAssertFalse(panel.contextMenuTitles(for: direct.id).contains("Finish…"))
        panel.select(direct.id)
        settle(panel)
        XCTAssertNil(visibleButton(panel.detailPane, "Finish…"))
    }

    /// The Roast themes swap in their own Finish button: it follows the same rule.
    func testWorkflowSessionsHideRoastFinishToo() throws {
        try RoastTestTheme.with(dark: true, roast: true) { try roastFinishFollowsTheRule() }
    }

    private func roastFinishFollowsTheRule() throws {
        let step = record("Run · Code", origin: .workflow)
        let direct = record("Started here", origin: .agents)
        let panel = AgentsPanel(manager: manager([step, direct]), settings: AppSettings(), externalScanner: nil)
        panel.showsWorkflowSessions = true
        host(panel)

        panel.select(direct.id)
        settle(panel)
        XCTAssertTrue(visibleButton(panel.detailPane, "Finish…") is RoastButton, "the Roast Finish is the one shown")
        panel.select(step.id)
        settle(panel)
        XCTAssertNil(visibleButton(panel.detailPane, "Finish…"), "the run's Finish owns the branch and worktree")

        var owned = true
        panel.workflowSessionOwned = { _ in owned }
        owned = false
        panel.refreshComposerLock()
        settle(panel)
        XCTAssertTrue(visibleButton(panel.detailPane, "Finish…") is RoastButton, "no run owns it any more")
    }

    func testWorkflowSessionNoRunOwnsShowsFinishAndDelete() throws {
        let step = record("Run · Code", origin: .workflow)
        let orphan = record("Deleted run", origin: .workflow)
        let panel = AgentsPanel(manager: manager([step, orphan]), settings: AppSettings(), externalScanner: nil)
        panel.showsWorkflowSessions = true
        host(panel)
        panel.workflowSessionOwned = { $0 == step.id }

        XCTAssertEqual(panel.contextMenuTitles(for: orphan.id).filter { ["Finish…", "Delete"].contains($0) }, ["Finish…", "Delete"])
        XCTAssertFalse(panel.contextMenuTitles(for: step.id).contains("Delete"))
        panel.select(orphan.id)
        settle(panel)
        XCTAssertNotNil(visibleButton(panel.detailPane, "Finish…"))

        // The run's state changed (the host re-reads its rules): the open session follows.
        panel.select(step.id)
        settle(panel)
        XCTAssertNil(visibleButton(panel.detailPane, "Finish…"))
        var owned = true
        panel.workflowSessionOwned = { _ in owned }
        owned = false
        panel.refreshComposerLock()
        XCTAssertNotNil(visibleButton(panel.detailPane, "Finish…"))
    }

    func testDeleteAndFinishAreRefusedForWorkflowSessionsByMenuValidation() throws {
        let step = record("Run · Code", origin: .workflow)
        let direct = record("Started here", origin: .agents)
        let panel = AgentsPanel(manager: manager([step, direct]), settings: AppSettings(), externalScanner: nil)
        panel.showsWorkflowSessions = true
        host(panel)
        for action in ["menuDelete:", "menuFinish:"] {
            let item = NSMenuItem(title: action, action: NSSelectorFromString(action), keyEquivalent: "")
            item.target = panel
            item.representedObject = step.id
            XCTAssertFalse(panel.validateMenuItem(item), "\(action) on a workflow session")
            item.representedObject = direct.id
            XCTAssertTrue(panel.validateMenuItem(item), "\(action) on a direct session")
        }
        // Even sent directly, the actions leave a workflow session alone.
        let finish = NSMenuItem(title: "Finish…", action: NSSelectorFromString("menuFinish:"), keyEquivalent: "")
        finish.representedObject = step.id
        var finished: [UUID] = []
        panel.onFinish = { finished.append($0) }
        panel.perform(NSSelectorFromString("menuFinish:"), with: finish)
        XCTAssertEqual(finished, [])

        let delete = NSMenuItem(title: "Delete", action: NSSelectorFromString("menuDelete:"), keyEquivalent: "")
        delete.representedObject = step.id
        panel.perform(NSSelectorFromString("menuDelete:"), with: delete)
        settle(panel)
        XCTAssertNil(panel.window?.attachedSheet, "no confirmation is asked")
        XCTAssertTrue(managers[0].sessions.contains { $0.id == step.id }, "the session is kept")

        // A direct session still gets the confirmation.
        delete.representedObject = direct.id
        panel.perform(NSSelectorFromString("menuDelete:"), with: delete)
        settle(panel)
        let sheet = try XCTUnwrap(panel.window?.attachedSheet, "Delete asks first")
        panel.window?.endSheet(sheet, returnCode: .alertSecondButtonReturn)
        settle(panel)
        XCTAssertTrue(managers[0].sessions.contains { $0.id == direct.id }, "cancelled")
    }

    func testWorkflowSessionsSectionTitle() throws {
        let step = record("Run · Code", origin: .workflow, ago: 10)
        let direct = record("Started here", origin: .agents, ago: 30)
        let panel = AgentsPanel(manager: manager([step, direct]), settings: AppSettings(), externalScanner: nil)
        host(panel)
        XCTAssertEqual(panel.originTitles, ["Direct sessions"], "listed only while the Workflows plugin is on")
        XCTAssertEqual(panel.rowTitles, ["Started here"])

        panel.showsWorkflowSessions = true
        settle(panel)
        XCTAssertEqual(panel.originTitles, ["Direct sessions", "Workflow sessions"], "after the direct sessions")
        XCTAssertEqual(panel.rowTitles, ["Started here", "Run · Code"])
        XCTAssertEqual(SessionOrigin.workflow.sectionHint, "Started by a workflow in the Workflows tool")
        XCTAssertEqual(SessionOrigin.workflow.sectionSymbol, "point.3.connected.trianglepath.dotted",
                       "the Workflows tool's stripe symbol")
    }

    func testComposerLockDisablesTheComposerAndFollowsTheHost() throws {
        let step = record("Run · Review", origin: .workflow)
        let panel = AgentsPanel(manager: manager([step]), settings: AppSettings(), externalScanner: nil)
        panel.showsWorkflowSessions = true
        var locked = true
        panel.composerLock = { id in locked && id == step.id ? "This run is active. Pause it to talk to this step." : nil }
        var sent: [UUID] = []
        panel.onSendMessage = { sent.append($0) }
        host(panel)
        panel.select(step.id)
        settle(panel)

        let detail = panel.detailView
        XCTAssertFalse(detail.composerEnabledForTesting)
        XCTAssertEqual(detail.composerPlaceholderForTesting, "This run is active. Pause it to talk to this step.")
        detail.composerText = "hello"
        detail.send()
        XCTAssertEqual(sent, [], "a locked composer sends nothing")
        XCTAssertEqual(detail.composerText, "hello", "the draft is kept")

        // The host's state changed (the run paused): the panel re-reads the lock.
        locked = false
        panel.refreshComposerLock()
        XCTAssertTrue(detail.composerEnabledForTesting)
        XCTAssertEqual(detail.composerPlaceholderForTesting, SessionDetailView.composerPlaceholder)
        detail.send()
        XCTAssertEqual(sent, [step.id], "the host hears of the user's message")

        locked = true
        panel.refreshComposerLock()
        XCTAssertFalse(detail.composerEnabledForTesting)
    }
}
