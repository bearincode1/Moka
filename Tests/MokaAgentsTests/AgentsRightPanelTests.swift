import XCTest
import AppKit
import MokaCore
@testable import MokaAgents

/// The Agents panel as the right-dock tool: list grouped by attention, a sources filter, search, a collapsed Done row,
/// a stacked layout with a focus mode, and the conversation header.
@MainActor
final class AgentsRightPanelTests: XCTestCase {
    private var root = ""
    private var managers: [SessionManager] = []
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        root = canonicalPath(NSTemporaryDirectory() + "agents-right-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: root + "/proj", withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for m in managers { m.shutdown() }
        managers = []
        for w in windows { w.orderOut(nil) }
        windows = []
        try? FileManager.default.removeItem(atPath: root)
    }

    func record(_ title: String, _ status: SessionStatus = .idle, origin: SessionOrigin? = nil, ago: TimeInterval = 60,
                inPlace: Bool = false) -> AgentSessionRecord {
        var r = AgentSessionRecord(title: title, profileID: "silent",
                                   worktreePath: inPlace ? root + "/proj" : root + "/wt-" + title.prefix(4),
                                   branch: inPlace ? "main" : "agent/" + BranchNaming.slug(title), baseBranch: "main", status: status)
        r.startedFrom = origin
        r.lastActivity = Date().addingTimeInterval(-ago)
        return r
    }

    func manager(_ seed: [AgentSessionRecord]) -> SessionManager {
        let store = SessionStore(directory: URL(fileURLWithPath: root + "/store"))
        store.save(seed)
        let m = SessionManager(projectRoot: root + "/proj", store: store, settings: AppSettings(),
                               projectSettings: ProjectSettings(), profiles: [])
        // A stored working or waiting session is reset to idle on load: those are set live.
        for r in seed where r.status.isActive { m.setStatusForTesting(r.id, r.status) }
        managers.append(m)
        return m
    }

    @discardableResult
    func host(_ panel: AgentsPanel, width: CGFloat = 420, height: CGFloat = 800) -> NSWindow {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled, .resizable],
                           backing: .buffered, defer: false)
        win.contentView = panel
        panel.frame = NSRect(x: 0, y: 0, width: width, height: height)
        windows.append(win)
        settle(panel)
        return win
    }

    func settle(_ v: NSView) {
        for _ in 0..<3 {
            v.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
    }

    func panel(_ seed: [AgentSessionRecord], hosted: Bool = true) -> (AgentsPanel, SessionManager) {
        let m = manager(seed)
        let p = AgentsPanel(manager: m, settings: AppSettings(), hosted: hosted, externalScanner: nil)
        host(p)
        return (p, m)
    }

    // MARK: List (Task 2)

    func testDefaultListShowsOnlyMineGroupedWithDoneCollapsed() {
        let (p, _) = panel([record("Ask", .needsInput), record("Busy", .working), record("Old", .done),
                            record("Flow coder", .idle, origin: .flow)])
        XCTAssertEqual(p.sectionTitles, ["Needs you", "Working", "Done · 1"])
        XCTAssertEqual(p.rowTitles, ["Ask", "Busy"])
    }

    func testDoneToggleExpands() {
        let (p, _) = panel([record("Busy", .working), record("Old", .done)])
        p.doneExpanded = true
        settle(p)
        XCTAssertEqual(p.sectionTitles, ["Working", "Done"])
        XCTAssertEqual(p.rowTitles, ["Busy", "Old"])
    }

    func testTurningOnWorkflowsAddsTheirSessionsWithBadge() throws {
        let (p, _) = panel([record("Mine", .idle), record("Run · Code", .idle, origin: .workflow, ago: 10)])
        XCTAssertEqual(p.rowTitles, ["Mine"])
        p.sources = [.mine, .workflows]
        settle(p)
        XCTAssertEqual(p.rowTitles, ["Run · Code", "Mine"], "same groups, newest first")
        XCTAssertTrue(try XCTUnwrap(p.sessionCellForTesting("Run · Code")).sourceBadgeVisibleForTesting)
        XCTAssertFalse(try XCTUnwrap(p.sessionCellForTesting("Mine")).sourceBadgeVisibleForTesting)
    }

    func testSelectingHiddenWorkflowSessionRevealsIt() {
        let wf = record("Run · Code", .idle, origin: .workflow)
        let (p, _) = panel([record("Mine"), wf])
        p.select(wf.id)
        settle(p)
        XCTAssertTrue(p.sources.contains(.workflows))
        XCTAssertTrue(p.rowTitles.contains("Run · Code"))
        XCTAssertEqual(p.detailView.sessionID, wf.id)
        XCTAssertEqual(p.selectedSessionID, wf.id)
    }

    func testSelectingDoneSessionExpandsDone() {
        let old = record("Old", .done)
        let (p, _) = panel([record("Busy", .working), old])
        p.select(old.id)
        settle(p)
        XCTAssertTrue(p.doneExpanded)
        XCTAssertTrue(p.rowTitles.contains("Old"))
    }

    func testSearchFiltersRows() {
        let (p, _) = panel([record("Fix rounding", .working), record("Rename DTOs", .working)])
        p.searchText = "fix"
        settle(p)
        XCTAssertEqual(p.rowTitles, ["Fix rounding"])
    }

    func testWhereLabelHereForInPlaceAndWtForWorktree() throws {
        let (p, _) = panel([record("Here one", inPlace: true), record("Tree one")])
        XCTAssertEqual(try XCTUnwrap(p.sessionCellForTesting("Here one")).whereTextForTesting, "here")
        XCTAssertEqual(try XCTUnwrap(p.sessionCellForTesting("Tree one")).whereTextForTesting, "wt")
    }

    func testOutsideSourceListsExternalSessionsLast() {
        let (p, _) = panel([record("Mine")])
        p.setExternalSessionsForTesting([ExternalSession(id: "abc", title: "CLI work", cwd: root, branch: nil,
                                                         lastActivity: Date(), messageCount: 3, path: root + "/x.jsonl")])
        XCTAssertEqual(p.sectionTitles, ["Idle"], "outside sessions are hidden by default")
        p.sources = [.mine, .outside]
        settle(p)
        XCTAssertEqual(p.sectionTitles, ["Idle", "Outside IDEm"])
        XCTAssertEqual(p.externalRowTitles, ["CLI work"])
    }

    func testOnSourcesChangeFiresFromMenu() throws {
        let (p, _) = panel([record("Mine")])
        var got: SessionSources?
        p.onSourcesChange = { got = $0 }
        let menu = p.sourcesMenuForTesting
        XCTAssertEqual(menu.items.map(\.title), ["Mine", "Workflows", "Outside IDEm"], "Flows were removed")
        let i = try XCTUnwrap(menu.items.firstIndex { $0.title == "Workflows" })
        menu.performActionForItem(at: i)
        XCTAssertEqual(got, [.mine, .workflows])
        XCTAssertEqual(p.sources, [.mine, .workflows])
        XCTAssertEqual(menu.items.first { $0.title == "Mine" }?.state, .on)
    }

    func testSourcesMenuHidesUnavailablePlugins() {
        let (p, _) = panel([record("Mine")])
        p.workflowsAvailable = false
        XCTAssertEqual(p.sourcesMenuForTesting.items.filter { !$0.isHidden }.map(\.title), ["Mine", "Outside IDEm"])
    }

    // MARK: Layout and focus mode (Task 3)

    func testHostedPanelStacksListAboveConversation() {
        let (p, _) = panel([record("One")])
        XCTAssertFalse(p.isSideBySide, "list above the conversation in the dock")
        XCTAssertGreaterThanOrEqual(p.detailPane.frame.minY, p.listPane.frame.maxY - 1, "conversation below the list (split views are flipped)")
        XCTAssertFalse(p.listPane.isHidden)
        XCTAssertTrue(p.tabStripForTesting.isHidden)
    }

    func testFocusModeHidesListAndShowsTabsInListOrder() {
        let (p, _) = panel([record("Ask", .needsInput, ago: 50), record("Busy", .working, ago: 10), record("Old", .done)])
        p.focusMode = true
        settle(p)
        XCTAssertTrue(p.listPane.isHidden)
        XCTAssertFalse(p.tabStripForTesting.isHidden)
        XCTAssertEqual(p.tabStripForTesting.tabTitles, ["Ask", "Busy"])
        p.focusMode = false
        settle(p)
        XCTAssertFalse(p.listPane.isHidden)
        XCTAssertTrue(p.tabStripForTesting.isHidden)
    }

    func testTabSelectsSession() {
        let busy = record("Busy", .working)
        let (p, _) = panel([record("Ask", .needsInput), busy])
        p.focusMode = true
        settle(p)
        p.tabStripForTesting.clickTabForTesting("Busy")
        XCTAssertEqual(p.selectedSessionID, busy.id)
        XCTAssertEqual(p.tabStripForTesting.selectedTitle, "Busy")
    }

    func testSelectedDoneSessionIsATabToo() {
        let old = record("Old", .done)
        let (p, _) = panel([record("Busy", .working), old])
        p.select(old.id)
        p.focusMode = true
        settle(p)
        XCTAssertEqual(p.tabStripForTesting.tabTitles, ["Busy", "Old"])
    }

    func testFocusModeWithNoSessionsShowsOnlyControls() {
        let (p, _) = panel([])
        p.focusMode = true
        settle(p)
        XCTAssertEqual(p.tabStripForTesting.tabTitles, [])
        XCTAssertFalse(p.tabStripForTesting.isHidden)
        XCTAssertTrue(p.tabStripForTesting.overflowMenu.items.contains { $0.title == "New Session" })
    }

    func testFocusModeChangeCallbackFiresFromButtons() throws {
        let (p, _) = panel([record("Busy", .working)])
        var got: [Bool] = []
        p.onFocusModeChange = { got.append($0) }
        p.focusButtonForTesting.performClick(nil)
        XCTAssertTrue(p.focusMode)
        p.tabStripForTesting.exitButtonForTesting.performClick(nil)
        XCTAssertFalse(p.focusMode)
        XCTAssertEqual(got, [true, false])
    }

    func testOverflowMenuListsTabsAndDoneSessions() {
        let (p, _) = panel([record("Busy", .working), record("Old", .done)])
        p.focusMode = true
        settle(p)
        let titles = p.tabStripForTesting.overflowMenu.items.map(\.title)
        XCTAssertTrue(titles.contains("Busy"))
        XCTAssertTrue(titles.contains("Old"))
    }

    // MARK: Conversation header (Task 4)

    func testHeaderSubtitleForInPlaceSession() {
        var r = record("Fix rounding", inPlace: true)
        r.costUSD = 0.42
        XCTAssertEqual(SessionDetailView.headerSubtitle(r, agent: "Claude", inPlace: true, model: "Opus", cost: r.costUSD, changedFiles: 3),
                       "Claude · Opus · Current checkout · $0.42 · 3 files")
        XCTAssertEqual(SessionDetailView.headerSubtitle(r, agent: "Claude", inPlace: true, model: nil, cost: nil, changedFiles: 1),
                       "Claude · Current checkout · 1 file")
    }

    func testHeaderSubtitleForWorktreeSessionShowsBranch() {
        let r = record("Fix rounding")
        XCTAssertEqual(SessionDetailView.headerSubtitle(r, agent: "Codex", inPlace: false, model: nil, cost: nil, changedFiles: 0),
                       "Codex · agent/fix-rounding")
    }

    func testPanelHeaderShowsWhereItWorks() {
        let here = record("Here one", inPlace: true)
        let (p, _) = panel([here])
        p.select(here.id)
        settle(p)
        XCTAssertTrue(p.detailView.subtitleText.contains("Current checkout"), p.detailView.subtitleText)
    }

    func testHeaderClickShowsDetailsPopover() throws {
        let r = record("Busy", .working)
        let (p, _) = panel([r])
        let details = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 420))
        var asked: UUID?
        p.detailView.makeDetails = { asked = $0; return details }
        p.select(r.id)
        p.window?.orderFront(nil)   // a popover needs its anchor on screen
        settle(p)
        p.detailView.detailsButtonForTesting.performClick(nil)
        XCTAssertEqual(asked, r.id)
        XCTAssertTrue(p.detailView.detailsPopoverForTesting?.isShown ?? false)
        XCTAssertTrue(p.detailView.detailsPopoverForTesting?.contentViewController?.view === details)
    }

    func testMoreMenuHasTerminalRenameAndDelete() {
        let r = record("Busy")
        let (p, _) = panel([r])
        p.detailView.onOpenTerminal = { _ in }
        p.select(r.id)
        settle(p)
        let titles = p.detailView.moreMenuTitlesForTesting
        XCTAssertTrue(titles.contains("Open Terminal"))
        XCTAssertTrue(titles.contains("Rename…"))
        XCTAssertTrue(titles.contains("Delete…"))
    }

    func testMoreMenuHidesDeleteForAWorkflowRunsSession() {
        let r = record("Run · Code", origin: .workflow)
        let (p, _) = panel([r])
        p.select(r.id)
        settle(p)
        XCTAssertFalse(p.detailView.moreMenuTitlesForTesting.contains("Delete…"))
    }
}
