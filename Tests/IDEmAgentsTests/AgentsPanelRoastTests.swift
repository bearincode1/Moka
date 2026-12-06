import AppKit
import IDEmCore
import XCTest
@testable import IDEmAgents

@MainActor
final class AgentsPanelRoastTests: XCTestCase {
    private var tempRoot = ""
    private var managers: [SessionManager] = []
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        tempRoot = NSTemporaryDirectory() + "roastpanel-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempRoot + "/store", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: tempRoot + "/proj", withIntermediateDirectories: true)
    }
    override func tearDown() async throws {
        for m in managers { m.shutdown() }
        managers = []
        for w in windows { w.orderOut(nil) }
        windows = []
        try? FileManager.default.removeItem(atPath: tempRoot)
    }

    private func record(_ title: String, _ status: SessionStatus, ago: TimeInterval) -> AgentSessionRecord {
        var r = AgentSessionRecord(title: title, profileID: "claude", worktreePath: tempRoot + "/wt-" + title, branch: "", baseBranch: "main", status: status)
        r.lastActivity = Date().addingTimeInterval(-ago)
        return r
    }

    /// One finished-unreviewed session (a stored working one is reset to idle on load) and eight idle ones, most recent first: idle0 ... idle7.
    private func seed() -> [AgentSessionRecord] {
        [record("busy", .doneUnreviewed, ago: 5)] + (0..<8).map { record("idle\($0)", .idle, ago: 600 + Double($0) * 600) }
    }

    private func makePanel(_ recs: [AgentSessionRecord]) -> AgentsPanel {
        let store = SessionStore(directory: URL(fileURLWithPath: tempRoot + "/store"))
        store.save(recs)
        let m = SessionManager(projectRoot: tempRoot + "/proj", store: store, settings: AppSettings(), projectSettings: ProjectSettings(), profiles: [])
        managers.append(m)
        let panel = AgentsPanel(manager: m, settings: AppSettings(), externalScanner: nil)
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 900), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        win.contentView = panel
        panel.frame = NSRect(x: 0, y: 0, width: 400, height: 900)
        windows.append(win)
        settle(panel)
        return panel
    }

    private func settle(_ v: NSView) {
        for _ in 0..<4 { v.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.06)) }
        v.layoutSubtreeIfNeeded()
    }
    private func allViews(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(allViews) }

    private func setTheme(roast: Bool, _ panel: AgentsPanel) {
        var s = AppSettings()
        s.lightThemeID = roast ? BuiltInThemes.lightRoastID : BuiltInThemes.lightID
        s.darkThemeID = roast ? BuiltInThemes.darkRoastID : BuiltInThemes.darkID
        ThemeRegistry.shared.apply(settings: s)
        settle(panel)
    }

    /// The heights of the session rows only (headers and project rows keep their own).
    private func sessionHeights(_ panel: AgentsPanel) -> Set<CGFloat> {
        let titles = Set(seed().map(\.title))
        let heights = panel.tableRowHeights
        let rows = panel.rowTitlesInTableOrder
        return Set(zip(rows, heights).compactMap { titles.contains($0.0 ?? "") ? $0.1 : nil })
    }

    func testIdleIndexIsPerGroupMostRecentFirst() {
        RoastTestTheme.with(dark: true, roast: true) {
            let recs = seed()
            let panel = makePanel(recs)
            let idx = panel.idleIndexForTesting
            for i in 0..<8 { XCTAssertEqual(idx[recs[i + 1].id], i, "idle\(i)") }
            XCTAssertNil(idx[recs[0].id], "a working session has no idle index")
        }
    }

    func testHeightsFollowTheThemeBothWaysEvenWhenBuiltUnderRoast() {
        RoastTestTheme.with(dark: true, roast: true) {
            let panel = makePanel(seed())
            XCTAssertEqual(sessionHeights(panel), [SessionRowView.roastBaseHeight], "built under roast")
            setTheme(roast: false, panel)
            XCTAssertEqual(sessionHeights(panel), [SessionRowView.baseHeight], "roast -> plain, with no row change in between")
            setTheme(roast: true, panel)
            XCTAssertEqual(sessionHeights(panel), [SessionRowView.roastBaseHeight], "plain -> roast")
        }
        RoastTestTheme.with(dark: true, roast: false) {
            let panel = makePanel(seed())
            XCTAssertEqual(sessionHeights(panel), [SessionRowView.baseHeight], "built plain")
            setTheme(roast: true, panel)
            XCTAssertEqual(sessionHeights(panel), [SessionRowView.roastBaseHeight])
        }
    }

    func testTickerRefreshDoesNotKeepStaleHeightsAfterAFlip() {
        RoastTestTheme.with(dark: true, roast: true) {
            let panel = makePanel(seed())
            setTheme(roast: false, panel)
            panel.refreshForTesting()   // what the 30-s ticker does
            settle(panel)
            XCTAssertEqual(sessionHeights(panel), [SessionRowView.baseHeight])
        }
    }

    private func hasCard(_ v: PillRowView?) -> Bool {
        v?.layer?.sublayers?.contains { $0.borderWidth == 1 && $0.cornerRadius == 16 } == true
    }

    func testRowsFadeAndSelectedCardDrawsRimAndSelectionSurvivesAFlip() throws {
        try RoastTestTheme.with(dark: true, roast: true) {
            let recs = seed()
            let panel = makePanel(recs)
            @MainActor func alpha(_ t: String) throws -> CGFloat { try XCTUnwrap(panel.sessionCellForTesting(t), t).alphaValue }
            XCTAssertEqual(try alpha("idle2"), 1)
            XCTAssertEqual(try alpha("idle3"), 0.62, accuracy: 0.001)
            XCTAssertEqual(try alpha("idle6"), 0.40, accuracy: 0.001)
            XCTAssertEqual(try alpha("busy"), 1)
            XCTAssertFalse(hasCard(panel.pillRowForTesting("idle7")))
            // Selecting the faded idle7 un-fades it and gives its row view the card layer.
            panel.select(recs[8].id)
            settle(panel)
            XCTAssertEqual(try alpha("idle7"), 1, "selected rows never fade")
            XCTAssertTrue(hasCard(panel.pillRowForTesting("idle7")), "selected card: fill + 1-px rim, radius 16")
            XCTAssertFalse(hasCard(panel.pillRowForTesting("idle6")), "only the selected row has the card")
            // Flip to plain and back: the selection stays, the card goes and returns.
            setTheme(roast: false, panel)
            XCTAssertEqual(panel.selectedSessionID, recs[8].id)
            XCTAssertGreaterThanOrEqual(panel.selectedTableRowForTesting, 0, "table selection re-synced after the reload")
            XCTAssertFalse(hasCard(panel.pillRowForTesting("idle7")))
            XCTAssertEqual(try alpha("idle6"), 1, "no fade outside the roasts")
            setTheme(roast: true, panel)
            XCTAssertGreaterThanOrEqual(panel.selectedTableRowForTesting, 0)
            XCTAssertTrue(hasCard(panel.pillRowForTesting("idle7")))
            XCTAssertEqual(try alpha("idle6"), 0.40, accuracy: 0.001)
        }
    }
}
