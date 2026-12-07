import XCTest
import AppKit
import MokaCore
@testable import MokaAgents

/// The Agents list: one flat list, newest first, with Recent / History, a sources filter and search; the list alone in
/// the dock; and the conversation header.
@MainActor
final class AgentsListTests: XCTestCase {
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

    func testDefaultListIsFlatNewestFirstAndOnlyMine() {
        let (p, _) = panel([record("Ask", .needsInput, ago: 50), record("Busy", .working, ago: 10), record("Old", .done, ago: 90),
                            record("Flow coder", .idle, origin: .flow)])
        XCTAssertEqual(p.sectionTitles, [], "no status groups")
        XCTAssertEqual(p.rowTitles, ["Busy", "Ask", "Old"])
    }

    func testHistoryShowsSessionsOlderThanRecentKeeps() {
        let day: TimeInterval = 24 * 3600
        let (p, _) = panel([record("Fresh", .done, ago: 60), record("Last week", .done, ago: 7 * day),
                            record("Stuck asking", .needsInput, ago: 9 * day)])
        XCTAssertEqual(p.listMode, .recent)
        XCTAssertEqual(p.rowTitles, ["Fresh", "Stuck asking"], "live sessions stay in Recent however old")
        var told: SessionListMode?
        p.onListModeChange = { told = $0 }
        p.listModeControlForTesting.selectedSegment = 1
        p.listModeControlForTesting.sendAction(p.listModeControlForTesting.action, to: p.listModeControlForTesting.target)
        settle(p)
        XCTAssertEqual(told, .history)
        XCTAssertEqual(p.rowTitles, ["Fresh", "Last week", "Stuck asking"])
    }

    func testSelectingAnOldSessionSwitchesToHistory() {
        let old = record("Last week", .done, ago: 7 * 24 * 3600)
        let (p, _) = panel([record("Fresh", .idle), old])
        var told: SessionListMode?
        p.onListModeChange = { told = $0 }
        p.select(old.id)
        settle(p)
        XCTAssertEqual(p.listMode, .history)
        XCTAssertEqual(told, .history)
        XCTAssertEqual(p.listModeControlForTesting.selectedSegment, 1)
        XCTAssertTrue(p.rowTitles.contains("Last week"))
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
        XCTAssertEqual(p.sectionTitles, [], "outside sessions are hidden by default")
        p.sources = [.mine, .outside]
        settle(p)
        XCTAssertEqual(p.sectionTitles, ["Outside Moka"])
        XCTAssertEqual(p.rowTitles, ["Mine"], "Moka's own sessions first, flat")
        XCTAssertEqual(p.externalRowTitles, ["CLI work"])
    }

    func testOnSourcesChangeFiresFromMenu() throws {
        let (p, _) = panel([record("Mine")])
        var got: SessionSources?
        p.onSourcesChange = { got = $0 }
        let menu = p.sourcesMenuForTesting
        XCTAssertEqual(menu.items.map(\.title), ["My brews", "Workflows", "Outside Moka"], "Flows were removed")
        let i = try XCTUnwrap(menu.items.firstIndex { $0.title == "Workflows" })
        menu.performActionForItem(at: i)
        XCTAssertEqual(got, [.mine, .workflows])
        XCTAssertEqual(p.sources, [.mine, .workflows])
        XCTAssertEqual(menu.items.first { $0.title == "My brews" }?.state, .on)
    }

    func testSourcesFilterSpeaksCoffee() {
        XCTAssertEqual(AgentsPanel.sourcesTitle(.default), "My brews ▾")
        XCTAssertEqual(AgentsPanel.sourcesTitle([.mine, .workflows]), "Blend ▾", "more than one source is a blend")
        XCTAssertEqual(AgentsPanel.sourcesTitle([.mine, .workflows, .outside]), "Blend ▾")
        XCTAssertEqual(AgentsPanel.sourcesTitle([.workflows]), "Workflows ▾", "one source names itself")
        XCTAssertEqual(AgentsPanel.sourcesTitle([.outside]), "Outside Moka ▾")
    }

    func testSourcesMenuHidesUnavailablePlugins() {
        let (p, _) = panel([record("Mine")])
        p.workflowsAvailable = false
        XCTAssertEqual(p.sourcesMenuForTesting.items.filter { !$0.isHidden }.map(\.title), ["My brews", "Outside Moka"])
    }

    // MARK: Layout

    func testHostedPanelIsTheListAlone() {
        let (p, _) = panel([record("One")])
        XCTAssertTrue(p.listPane.superview === p, "the list fills the dock")
        XCTAssertNil(p.detailPane.superview, "the host shows the conversation in the centre")
    }

    func testDetachedPanelPutsListBesideConversationWhenWide() {
        let m = manager([record("One")])
        let p = AgentsPanel(manager: m, settings: AppSettings(), hosted: false, externalScanner: nil)
        host(p, width: 1000)
        XCTAssertTrue(p.isSideBySide)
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

    func testDetailsButtonTogglesTheSidebar() throws {
        let r = record("Busy", .working)
        let (p, _) = panel([r], hosted: false)
        var toggled = 0
        p.detailView.onToggleInspector = { toggled += 1 }
        p.select(r.id)
        settle(p)
        XCTAssertFalse(p.detailView.detailsButtonForTesting.isHidden)
        p.detailView.detailsButtonForTesting.performClick(nil)
        XCTAssertEqual(toggled, 1)
        p.detailView.inspectorShown = true
        p.detailView.showDetails()
        XCTAssertEqual(toggled, 1, "already shown: showDetails leaves it")
    }

    /// The conversation title is cut only when the header has no room left, not while there is space beside it.
    func testHeaderTitleIsNotCutWhileThereIsRoom() throws {
        try RoastTestTheme.with(dark: true, roast: true) {
            let r = record("Fix rounding in Cart totals")
            let m = manager([r])
            let p = AgentsPanel(manager: m, settings: AppSettings(), hosted: true, externalScanner: nil)
            let detail = p.detailView
            host(p, width: 320)
            // Laid out narrow first, as when the app moves the conversation into the centre, then widened.
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 700), styleMask: [.titled, .resizable],
                               backing: .buffered, defer: false)
            windows.append(win)
            win.contentView = p.detailPane
            p.select(r.id)
            settle(p.detailPane)
            let title = detail.titleLabel
            XCTAssertLessThan(title.frame.width, title.intrinsicContentSize.width, "too narrow: cut")
            win.setContentSize(NSSize(width: 640, height: 700))
            settle(p.detailPane)
            XCTAssertGreaterThanOrEqual(title.frame.width, title.intrinsicContentSize.width - 0.5, "room to spare: the whole title")
            XCTAssertEqual(title.toolTip, r.title)
        }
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
