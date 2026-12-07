import XCTest
import AppKit
import MokaCore
import MokaGit
@testable import MokaAgents

@MainActor
final class InspectorRoastTests: XCTestCase {
    private var tempRoot = ""
    private var repo = ""
    private var storeDir = ""
    private var managers: [SessionManager] = []
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        tempRoot = canonicalPath(NSTemporaryDirectory() + "insp-\(UUID().uuidString)")
        repo = tempRoot + "/java-backend"
        storeDir = tempRoot + "/store"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: storeDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for m in managers { m.shutdown() }
        managers = []
        for w in windows { w.orderOut(nil) }
        windows = []
        try? await Task.sleep(nanoseconds: 200_000_000)
        try? FileManager.default.removeItem(atPath: tempRoot)
    }

    private let plan: [[String: Any]] = [["content": "Reproduce the loop", "status": "completed"],
                                         ["content": "Write the failing test", "status": "completed"],
                                         ["content": "Fix the retry logic", "status": "in_progress"],
                                         ["content": "Run the whole suite", "status": "pending"]]

    /// A seeded session (no agent process) with a plan in its transcript.
    private func makeInspector(status: SessionStatus = .working, flow: Bool = true, stat: DiffStat? = DiffStat(added: 128, removed: 34, files: 5),
                               withPlan: Bool = true, width: CGFloat = 300, height: CGFloat = 760, dark: Bool = false) -> (SessionInspectorView, UUID) {
        var r = AgentSessionRecord(title: "Fix login retries", profileID: "claude", worktreePath: repo + ".worktrees/fix-login", branch: "agent/fix-login",
                                   baseBranch: "main", status: status, diffStat: stat)
        r.startedFrom = flow ? .flow : .agents
        r.costUSD = 1.84
        r.lastActivity = Date()
        let store = SessionStore(directory: URL(fileURLWithPath: storeDir))
        store.save([r])
        if withPlan { store.appendTranscript(TranscriptEvent.update(["sessionUpdate": "plan", "entries": plan]).data(), session: r.id) }
        let m = SessionManager(projectRoot: repo, store: store, settings: AppSettings(), projectSettings: ProjectSettings(), profiles: [])
        managers.append(m)
        let i = SessionInspectorView(manager: m)
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        win.contentView = i
        i.frame = NSRect(x: 0, y: 0, width: width, height: height)
        win.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        windows.append(win)
        m.setStatusForTesting(r.id, status)
        i.show(r.id)
        settle(i)
        return (i, r.id)
    }

    private func settle(_ v: NSView) {
        for _ in 0..<4 { v.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        v.layoutSubtreeIfNeeded()
    }

    // MARK: Pure helpers

    func testProgressFraction() {
        XCTAssertEqual(SessionInspectorView.progress(done: 0, total: 0), 0)
        XCTAssertEqual(SessionInspectorView.progress(done: 2, total: 4), 0.5, accuracy: 1e-9)
        XCTAssertEqual(SessionInspectorView.progress(done: 9, total: 4), 1, "clamped to 1")
        XCTAssertEqual(SessionInspectorView.progress(done: -3, total: 4), 0, "clamped to 0")
    }

    func testChangesSplit() {
        let none = SessionInspectorView.changesSplit(added: 0, removed: 0)
        XCTAssertEqual(none.added, 0); XCTAssertEqual(none.removed, 0)
        let onlyAdded = SessionInspectorView.changesSplit(added: 10, removed: 0)
        XCTAssertEqual(onlyAdded.added, 1, accuracy: 1e-9); XCTAssertEqual(onlyAdded.removed, 0, accuracy: 1e-9)
        let mixed = SessionInspectorView.changesSplit(added: 3, removed: 7)
        XCTAssertEqual(mixed.added, 0.3, accuracy: 1e-9); XCTAssertEqual(mixed.removed, 0.7, accuracy: 1e-9)
    }

    // MARK: Roast look

    func testRoastShowsEverySectionInRoastFonts() {
        RoastTestTheme.with(dark: true, roast: true) {
            let chrome = ChromeTheme.current(for: nil)
            let (i, _) = makeInspector(dark: true)
            XCTAssertTrue(i.isRoastLook)
            XCTAssertEqual(i.sectionTitles, ["Status", "Flow steps", "Agent", "Workspace", "Changes"])
            XCTAssertEqual(i.titleText, "Details")
            XCTAssertEqual(i.titleFont.fontName, UI.Font.heading(17).fontName)
            XCTAssertEqual(i.titleFont.pointSize, 17)
            XCTAssertEqual(i.sectionHeaderFont?.fontName, UI.Font.ui(12, .medium).fontName)
            XCTAssertEqual(i.sectionHeaderFont?.pointSize, 12)
            XCTAssertEqual(i.sectionHeaderStrings.first, "Status", "sentence case, not capitals")
            XCTAssertEqual(i.sectionHeaderColour?.usingColorSpace(.sRGB), chrome.secondaryText.usingColorSpace(.sRGB))
            XCTAssertEqual(i.statusLabel, "Brewing…")
            XCTAssertEqual(i.statusDotSpec, StatusDot(stripe: .tangerine, glow: true))
            XCTAssertEqual(i.progressBars.count, 1, "the steps bar")
            XCTAssertEqual(i.progressBars[0].height, 3)
            XCTAssertEqual(i.progressBars[0].fraction, 0.5, accuracy: 1e-9)
            let split = try? XCTUnwrap(i.changesBar)
            XCTAssertEqual(split?.added ?? 0, 128.0 / 162.0, accuracy: 1e-6)
            XCTAssertGreaterThan(i.changesBarWidthForTesting ?? 0, 100, "the split bar spans the column")
            XCTAssertEqual(i.costText, "Cost $1.84")
            XCTAssertTrue(i.workspacePathIsMono)
        }
    }

    func testPlanSectionKeepsItsNameForNonFlowSessions() {
        RoastTestTheme.with(dark: false, roast: true) {
            let (i, _) = makeInspector(flow: false)
            XCTAssertEqual(i.sectionTitles, ["Status", "Plan", "Agent", "Workspace", "Changes"])
        }
    }

    func testNoChangesMeansNoSplitBar() {
        RoastTestTheme.with(dark: false, roast: true) {
            let (i, _) = makeInspector(status: .idle, stat: nil, withPlan: false)
            XCTAssertNil(i.changesBar)
            XCTAssertNil(i.statusDotSpec, "idle has no dot")
            XCTAssertEqual(i.statusLabel, "Resting")
            XCTAssertEqual(i.sectionTitles, ["Status", "Agent", "Workspace", "Changes"])
        }
    }

    func testNonRoastInspectorIsUnchanged() {
        RoastTestTheme.with(dark: false, roast: false) {
            let (i, _) = makeInspector(status: .working)
            XCTAssertFalse(i.isRoastLook)
            XCTAssertEqual(i.sectionTitles, ["Status", "Plan", "Agent", "Workspace", "Changes"])
            XCTAssertEqual(i.titleFont.pointSize, UI.Font.base)
            XCTAssertEqual(i.titleFont.fontName, NSFont.systemFont(ofSize: UI.Font.base, weight: .semibold).fontName)
            XCTAssertEqual(i.sectionHeaderStrings.first, "STATUS", "today's capitals")
            XCTAssertEqual(i.sectionHeaderFont?.pointSize, UI.Font.caption)
            XCTAssertEqual(i.statusLabel, SessionFormat.statusText(.working))
            XCTAssertNil(i.statusDotSpec)
            XCTAssertEqual(i.progressBars.first?.height, 4)
            XCTAssertNil(i.changesBar)
        }
    }

    func testFlipsBothWays() {
        RoastTestTheme.with(dark: false, roast: false) {
            let (i, _) = makeInspector()
            XCTAssertFalse(i.isRoastLook)
            var s = AppSettings()
            s.lightThemeID = BuiltInThemes.lightRoastID; s.darkThemeID = BuiltInThemes.darkRoastID
            ThemeRegistry.shared.apply(settings: s)
            RoastTestTheme.registerRepoFonts()
            i.update()
            settle(i)
            XCTAssertTrue(i.isRoastLook)
            XCTAssertEqual(i.titleFont.pointSize, 17)
            XCTAssertEqual(i.sectionHeaderStrings.first, "Status")
            XCTAssertEqual(i.statusLabel, "Brewing…")
            s.lightThemeID = BuiltInThemes.lightID; s.darkThemeID = BuiltInThemes.darkID
            ThemeRegistry.shared.apply(settings: s)
            i.update()
            settle(i)
            XCTAssertFalse(i.isRoastLook)
            XCTAssertEqual(i.titleFont.pointSize, UI.Font.base)
            XCTAssertEqual(i.sectionHeaderStrings.first, "STATUS")
            XCTAssertEqual(i.statusLabel, SessionFormat.statusText(.working))
        }
    }

    func testSnapshots() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let (i, _) = makeInspector(height: 820, dark: dark)
                ViewSnapshot.write(i, size: NSSize(width: 300, height: 820), dark: dark, name: dark ? "inspector-dark-roast" : "inspector-light-roast")
            }
        }
    }
}
