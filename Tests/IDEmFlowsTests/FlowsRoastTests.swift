import XCTest
import AppKit
import IDEmAgents
import IDEmCodeReview
import IDEmCore
import IDEmTasks
@testable import IDEmFlows

/// The Flows screen under the Roast themes: heading font, RoastButtons in the header and notice, quiet tabs.
@MainActor
final class FlowsRoastTests: XCTestCase {
    private var store: FlowStore!
    private var orch: FlowOrchestrator!
    private let choice = FlowStageChoice(profileID: "claude", model: "m")

    override func setUp() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("roast-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        store = FlowStore(directory: dir)
    }

    private func flow(_ title: String, _ status: FlowStatus, code: FlowStageState = .done) -> Flow {
        let start = Date().addingTimeInterval(-600)
        return Flow(title: title, task: "Do \(title)", baseCommit: "base123", createdAt: start, updatedAt: start.addingTimeInterval(300),
                    status: status, maxRounds: 3, pauseBetweenStages: false,
                    stages: [FlowStage(kind: .plan, choice: choice, sessionID: UUID(), state: .done, startedAt: start, endedAt: start.addingTimeInterval(60)),
                             FlowStage(kind: .code, choice: choice, sessionID: UUID(), state: code, startedAt: start.addingTimeInterval(60)),
                             FlowStage(kind: .review, choice: choice, state: .pending)],
                    questions: [], specVersions: 1)
    }

    private func panel(_ flows: [Flow]) -> FlowsPanel {
        for f in flows { try? store.save(f) }
        orch = FlowOrchestrator(store: store, sessions: FakeSessionHost(), reviewer: FakeReviewer(), workspace: FakeWorkspace())
        let p = FlowsPanel(orchestrator: orch, profiles: AgentProfile.builtIns.filter { ["claude", "codex"].contains($0.id) },
                           defaults: ["plan": choice, "code": choice, "review": choice], maxRounds: 3)
        p.frame = NSRect(x: 0, y: 0, width: 900, height: 520)
        p.layoutSubtreeIfNeeded()
        return p
    }

    func testHeaderUsesRoastButtonsAndFrauncesUnderRoast() {
        RoastTestTheme.with(dark: true, roast: true) {
            let p = panel([flow("Export CSV", .stopped)])
            p.applyRoastHeader()
            XCTAssertEqual(p.titleFontForTesting.familyName, "Fraunces")
            XCTAssertEqual(p.titleFontForTesting.pointSize, 17)
            let v = p.visibleHeaderButtonsForTesting
            XCTAssertEqual(v.map { $0.title }.sorted(), ["Finish…", "New flow", "Resume"])
            XCTAssertTrue(v.allSatisfy { $0 is RoastButton })
            @MainActor func kind(_ t: String) -> ButtonKind? { (v.first { $0.title == t } as? RoastButton)?.kind }
            if case .primary(let s)? = kind("Resume") { XCTAssertNil(s, "no shortcut today, none shown") } else { XCTFail("Resume is primary") }
            if case .text(let q)? = kind("Finish…") { XCTAssertTrue(q) } else { XCTFail("Finish… is quiet") }
            if case .primary? = kind("New flow") {} else { XCTFail("New flow is the primary button at the bottom, like New session") }
            XCTAssertEqual(v.filter { $0.keyEquivalent == "\r" }.count, 0, "no Return binding appears")
            XCTAssertFalse(p.quietTabsForTesting.isHidden)
            XCTAssertTrue(p.flatTabsForTesting.isHidden)
        }
    }

    func testRuntimeFlipBothWays() {
        var p: FlowsPanel!
        RoastTestTheme.with(dark: true, roast: false) {
            p = panel([flow("Export CSV", .stopped)])
            p.applyRoastHeader()
            XCTAssertNotEqual(p.titleFontForTesting.familyName, "Fraunces")
            XCTAssertEqual(p.titleFontForTesting, RV.sans(UI.Font.title, .semibold))
            let v = p.visibleHeaderButtonsForTesting
            XCTAssertEqual(v.map { $0.title }.sorted(), ["+ New Flow", "Finish…", "Resume"])
            XCTAssertTrue(v.allSatisfy { $0 is FlatButton && !($0 is RoastButton) })
            XCTAssertTrue(p.quietTabsForTesting.isHidden)
            XCTAssertFalse(p.flatTabsForTesting.isHidden)
        }
        RoastTestTheme.with(dark: true, roast: true) {
            p.applyRoastHeader()
            XCTAssertEqual(p.titleFontForTesting.familyName, "Fraunces")
            XCTAssertTrue(p.visibleHeaderButtonsForTesting.allSatisfy { $0 is RoastButton })
        }
        RoastTestTheme.with(dark: false, roast: false) {
            p.applyRoastHeader()
            XCTAssertNotEqual(p.titleFontForTesting.familyName, "Fraunces")
            XCTAssertTrue(p.visibleHeaderButtonsForTesting.allSatisfy { !($0 is RoastButton) })
        }
    }

    func testListUsesCardsAndCountsUnderRoast() {
        RoastTestTheme.with(dark: false, roast: true) {
            let p = panel([flow("Export CSV", .stopped), flow("Dark mode", .needsUser(.specApproval))])
            p.applyRoastHeader()
            XCTAssertEqual(p.sidebarCountsForTesting, "1 needs you")
            let rows = p.listRowsForTesting
            XCTAssertTrue(rows.allSatisfy(\.isCard))
            let waiting = rows.first { $0.cardTitle.stringValue == "Dark mode" }
            XCTAssertEqual(waiting?.disc.stripe, .marigold)
            XCTAssertEqual(waiting?.cardStages.stringValue.contains("Code"), true)
            XCTAssertEqual(FlowListRow.discLook(.coding).stripe, .tangerine)
        }
        RoastTestTheme.with(dark: false, roast: false) {
            let p = panel([flow("Export CSV", .stopped)])
            p.applyRoastHeader()
            XCTAssertTrue(p.listRowsForTesting.allSatisfy { !$0.isCard })
        }
    }

    func testTabsMirrorSelection() {
        RoastTestTheme.with(dark: false, roast: true) {
            let p = panel([flow("Export CSV", .stopped)])
            p.applyRoastHeader()
            p.showTab(2)
            XCTAssertEqual(p.quietTabsForTesting.selectedSegment, 2)
            XCTAssertEqual(p.flatTabsForTesting.selectedIndex, 2)
            p.quietTabsForTesting.select(1)
            XCTAssertEqual(p.quietTabsForTesting.selectedSegment, 1); XCTAssertEqual(p.flatTabsForTesting.selectedIndex, 1)
        }
    }

    func testSnapshots() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                store = FlowStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("roast-\(UUID().uuidString)"))
                let p = panel([flow("Export CSV", .stopped), flow("Dark mode", .needsUser(.specApproval)), flow("Search", .passed)])
                // The list sits straight on the window backdrop in the app; give the snapshot one.
                let backdrop = ThemedView(frame: p.frame)
                backdrop.addSubview(p)
                p.applyRoastHeader()
                ViewSnapshot.write(backdrop, size: NSSize(width: 900, height: 520), dark: dark, name: "screen-flows-\(dark ? "dark" : "light")-roast")
            }
        }
    }
}
