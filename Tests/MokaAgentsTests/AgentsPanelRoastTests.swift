import AppKit
import MokaCore
import XCTest
@testable import MokaAgents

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

    private func showOutside(_ panel: AgentsPanel) {
        panel.setExternalSessionsForTesting([ExternalSession(id: "abc", title: "CLI work", cwd: tempRoot, branch: nil,
                                                             lastActivity: Date(), messageCount: 3, path: tempRoot + "/x.jsonl")])
        panel.sources = [.mine, .outside]
        settle(panel)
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

    // MARK: Chrome (Task 7)

    private func doneRecord() -> AgentSessionRecord { record("finished", .done, ago: 900) }

    func testRoastSearchRowAndFlatList() throws {
        try RoastTestTheme.with(dark: true, roast: true) {
            let panel = makePanel(seed() + [doneRecord()])
            XCTAssertFalse(panel.searchFieldForTesting.isHiddenOrHasHiddenAncestor)
            XCTAssertFalse(panel.listModeControlForTesting.isHiddenOrHasHiddenAncestor)
            XCTAssertTrue(panel.rowTitles.contains("finished"), "a recent done session is listed with the others")
            XCTAssertEqual(panel.sectionTitles, [])
        }
    }

    func testRoastPanelLaysOutAtNarrowSidebarWidth() throws {
        try RoastTestTheme.with(dark: true, roast: true) {
            let panel = makePanel(seed())
            let win = try XCTUnwrap(panel.window)
            win.setContentSize(NSSize(width: 220, height: 900))
            panel.frame = NSRect(x: 0, y: 0, width: 220, height: 900)
            settle(panel)
            XCTAssertEqual(panel.frame.width, 220, "the tabs must not force the panel wider")
            XCTAssertLessThanOrEqual(panel.listPane.frame.width, 220.5)
            let search = panel.searchFieldForTesting
            XCTAssertLessThanOrEqual(search.frame.width, 220)
            XCTAssertGreaterThanOrEqual(search.frame.width, 220 - 24 - 0.5, "the search has a row of its own")
            assertFilterRowAboveSearch(panel, width: 220)
        }
    }

    /// Recent / History on the left and the sources filter on the right share one row; the search sits under it.
    private func assertFilterRowAboveSearch(_ panel: AgentsPanel, width: CGFloat, file: StaticString = #filePath, line: UInt = #line) {
        let mode = panel.listModeControlForTesting
        guard let filter = panel.visibleSourcesButtonForTesting else { return XCTFail("no filter", file: file, line: line) }
        func inPanel(_ v: NSView) -> NSRect { v.convert(v.bounds, to: panel) }
        let m = inPanel(mode), f = inPanel(filter), s = inPanel(panel.searchFieldForTesting)
        XCTAssertEqual(m.midY, f.midY, accuracy: 1, "same row", file: file, line: line)
        XCTAssertLessThanOrEqual(m.maxX, f.minX, file: file, line: line)
        XCTAssertLessThanOrEqual(f.maxX, width - 11.5, file: file, line: line)
        let below = panel.isFlipped ? s.minY >= max(m.maxY, f.maxY) : s.maxY <= min(m.minY, f.minY)
        XCTAssertTrue(below, "the search is under the filter row", file: file, line: line)
    }

    func testFilterRowAndSearchRowInBothThemes() throws {
        for roast in [true, false] {
            try RoastTestTheme.with(dark: true, roast: roast) {
                let panel = makePanel(seed())
                assertFilterRowAboveSearch(panel, width: 400)
            }
        }
    }

    func testRoastHeaderCollapsesWhenTheDockShowsTheTitle() throws {
        try RoastTestTheme.with(dark: true, roast: true) {
            let panel = makePanel(seed())
            XCTAssertEqual(panel.headerBox.frame.height, 44)
            panel.showsTitle = false
            settle(panel)
            XCTAssertEqual(panel.headerBox.frame.height, 0, "no row left holding only the filter")
            setTheme(roast: false, panel)
            settle(panel)
            XCTAssertGreaterThan(panel.headerBox.frame.height, 0, "today's header keeps its + button")
        }
    }

    func testNonRoastKeepsTodaysHeader() throws {
        try RoastTestTheme.with(dark: true, roast: false) {
            let panel = makePanel(seed())
            XCTAssertFalse(panel.searchFieldForTesting.isHiddenOrHasHiddenAncestor)
            XCTAssertTrue(panel.bottomBarForTesting.isHidden)
            XCTAssertEqual(panel.titleFontForTesting.pointSize, 13)
            XCTAssertEqual(panel.titleFontForTesting, NSFont.systemFont(ofSize: 13, weight: .semibold))
            XCTAssertFalse(panel.headerPlusForTesting.isHidden)
            XCTAssertTrue(panel.visibleSourcesButtonForTesting is FlatButton, "today's sources filter")
            showOutside(panel)
            XCTAssertEqual(panel.groupHeaderForTesting("Outside Moka")?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont, NSFont.systemFont(ofSize: 11, weight: .medium))
        }
    }

    func testRoastHeaderBottomBarAndSentenceCaseHeaders() throws {
        try RoastTestTheme.with(dark: false, roast: true) {
            let panel = makePanel(seed())
            XCTAssertEqual(panel.titleFontForTesting, UI.Font.heading(19))
            XCTAssertEqual(panel.titleFontForTesting.pointSize, 19)
            XCTAssertFalse(panel.bottomBarForTesting.isHidden)
            XCTAssertTrue(panel.headerPlusForTesting.isHidden, "new session lives in the bottom bar under a roast")
            let b = try XCTUnwrap(panel.newSessionButtonForTesting)
            if case .primary(let shortcut) = b.kind { XCTAssertEqual(shortcut, "\u{2303}\u{21E7}\u{2318}N") } else { XCTFail("primary") }
            var fired = 0
            panel.onNewSession = { fired += 1 }
            b.performClick(nil)
            XCTAssertEqual(fired, 1)
            // Section headers (only the outside sessions have one): sentence case, secondary text, mono counts.
            showOutside(panel)
            let h = try XCTUnwrap(panel.groupHeaderForTesting("Outside Moka"))
            XCTAssertEqual(h.string, "Outside Moka  1")
            XCTAssertEqual(h.attribute(.font, at: 0, effectiveRange: nil) as? NSFont, UI.Font.ui(12, .medium))
            XCTAssertEqual(h.attribute(.font, at: h.length - 1, effectiveRange: nil) as? NSFont, UI.Font.monoUI(11))
            XCTAssertNotNil(panel.visibleSourcesButtonForTesting as? RoastButton, "the sources filter is a RoastButton under a roast")
        }
    }

    func testEmptyStateRoastAndPlain() throws {
        try RoastTestTheme.with(dark: true, roast: true) {
            let panel = makePanel([])
            XCTAssertEqual(panel.emptyTitleForTesting, RoastWording.emptyAgents)
            XCTAssertFalse(panel.roastEmptyHiddenForTesting)
            XCTAssertTrue(panel.plainEmptyHiddenForTesting)
            XCTAssertEqual(panel.roastEmptyFontForTesting, UI.Font.ui(13, .medium))
            XCTAssertEqual(panel.roastEmptyImageSizeForTesting, NSSize(width: 32, height: 32))
            XCTAssertEqual(panel.roastEmptyImageAlphaForTesting, 0.55, accuracy: 0.001)
            setTheme(roast: false, panel)
            XCTAssertEqual(panel.plainEmptyTextForTesting, "No agent sessions yet.\nClick + to start one.")
            XCTAssertFalse(panel.plainEmptyHiddenForTesting)
            XCTAssertTrue(panel.roastEmptyHiddenForTesting)
        }
    }

    func testFlipBothWaysSwapsChromeAndKeepsSources() throws {
        try RoastTestTheme.with(dark: true, roast: true) {
            let panel = makePanel(seed() + [doneRecord()])
            panel.sources = [.mine, .workflows]
            setTheme(roast: false, panel)
            XCTAssertEqual(panel.sources, [.mine, .workflows])
            XCTAssertEqual((panel.visibleSourcesButtonForTesting as? NSButton)?.title, "Blend ▾")
            XCTAssertTrue(panel.visibleSourcesButtonForTesting is FlatButton)
            XCTAssertTrue(panel.bottomBarForTesting.isHidden)
            XCTAssertEqual(panel.titleFontForTesting, NSFont.systemFont(ofSize: 13, weight: .semibold))
            XCTAssertFalse(panel.headerPlusForTesting.isHidden)
            panel.listMode = .history
            setTheme(roast: true, panel)
            XCTAssertEqual((panel.visibleSourcesButtonForTesting as? NSButton)?.title, "Blend ▾")
            XCTAssertNotNil(panel.visibleSourcesButtonForTesting as? RoastButton)
            XCTAssertFalse(panel.bottomBarForTesting.isHidden)
            XCTAssertEqual(panel.titleFontForTesting, UI.Font.heading(19))
        }
    }

    func testSnapshots() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let name = dark ? "dark" : "light"
                let recs = [record("needs", .needsInput, ago: 20), record("work", .working, ago: 60), record("ready", .doneUnreviewed, ago: 200),
                            record("idle0", .idle, ago: 900), record("idle1", .idle, ago: 1800), record("bad", .failed, ago: 4000), record("fin", .done, ago: 8000)]
                let panel = makePanel(recs)
                // A stored working/needs-input session is reset to idle on load, so these two are set live.
                for r in recs where ["needs", "work"].contains(r.title) { managers.last?.setStatusForTesting(r.id, r.title == "needs" ? .needsInput : .working) }
                panel.listMode = .history
                let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 960), styleMask: [.titled], backing: .buffered, defer: false)
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                host.contentView = panel.listPane
                host.setContentSize(NSSize(width: 320, height: 960))
                settle(panel.listPane)
                ViewSnapshot.write(panel.listPane, size: NSSize(width: 320, height: 960), dark: dark, name: "agents-panel-\(name)-roast")
                let empty = makePanel([])
                let host2 = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
                host2.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                host2.contentView = empty.listPane
                host2.setContentSize(NSSize(width: 320, height: 420))
                settle(empty.listPane)
                ViewSnapshot.write(empty.listPane, size: NSSize(width: 320, height: 420), dark: dark, name: "agents-empty-\(name)-roast")
                windows.append(host); windows.append(host2)
            }
        }
    }
}

@MainActor final class NeedsYouPillShapeTests: XCTestCase {
    func testPillRadiusIsHalfItsHeightUnderRoastAndUnchangedOtherwise() {
        for roast in [true, false] {
            RoastTestTheme.with(dark: true, roast: roast) {
                let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
                let host = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 60))
                win.contentView = host
                let pill = BadgeView(text: "Needs you")
                host.addSubview(pill)
                pill.leadingAnchor.constraint(equalTo: host.leadingAnchor).isActive = true
                pill.topAnchor.constraint(equalTo: host.topAnchor).isActive = true
                host.layoutSubtreeIfNeeded()
                XCTAssertEqual(pill.frame.height, 16)
                XCTAssertEqual(pill.layer?.cornerRadius, roast ? 8 : UI.Radius.large, "roast=\(roast)")
            }
        }
    }
}
