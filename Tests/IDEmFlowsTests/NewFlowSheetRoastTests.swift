import XCTest
import AppKit
import IDEmAgents
import IDEmCodeReview
import IDEmCore
import IDEmTasks
@testable import IDEmFlows

/// The New Flow sheet under the Roast themes and today's.
@MainActor
final class NewFlowSheetRoastTests: XCTestCase {
    private func sheet() -> NewFlowSheet {
        let c = FlowStageChoice(profileID: "claude", model: "m")
        let profiles = AgentProfile.builtIns.filter { ["claude", "codex", "xal"].contains($0.id) }
        let s = NewFlowSheet(profiles: profiles, defaults: ["plan": c, "code": c, "review": c], maxRounds: 3,
                             advertisedModels: { _ in ["opus", "sonnet"] }, task: nil, isDirty: { false })
        s.taskText = "Reports need CSV export."
        return s
    }

    func testRoastButtonsKeysAndHeading() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let s = sheet()
                s.refreshRoast()
                guard let cancel = s.visibleButtonsForTesting[0] as? RoastButton, let start = s.visibleButtonsForTesting[1] as? RoastButton else { return XCTFail("roast buttons") }
                if case .text(let quiet) = cancel.kind { XCTAssertFalse(quiet) } else { XCTFail() }
                if case .primary(let sc) = start.kind { XCTAssertEqual(sc, "⌘↩") } else { XCTFail() }
                XCTAssertEqual(start.keyEquivalent, "\r")
                XCTAssertEqual(start.keyEquivalentModifierMask, [.command])
                XCTAssertEqual(cancel.keyEquivalent, "\u{1b}")
                XCTAssertEqual(s.returnOwnersForTesting, 1)
                XCTAssertEqual(s.escapeOwnersForTesting, 1)
                XCTAssertEqual(s.startTwinForTesting.native.keyEquivalent, "")
                XCTAssertEqual(s.headingFontForTesting.familyName, "Fraunces")
                XCTAssertEqual(s.headingFontForTesting.pointSize, 20)
                XCTAssertTrue(s.isStartEnabled)
                s.taskText = ""
                XCTAssertFalse(s.isStartEnabled)
                XCTAssertFalse(start.isEnabled)
            }
        }
    }

    func testNonRoastIsUnchanged() {
        RoastTestTheme.with(dark: false, roast: false) {
            let s = sheet()
            s.refreshRoast()
            XCTAssertTrue(s.visibleButtonsForTesting.allSatisfy { $0 is FlatButton })
            XCTAssertEqual(s.startTwinForTesting.native.keyEquivalent, "\r")
            XCTAssertEqual(s.startTwinForTesting.native.keyEquivalentModifierMask, [.command])
            XCTAssertEqual(s.returnOwnersForTesting, 1)
            XCTAssertEqual(s.escapeOwnersForTesting, 1)
            XCTAssertEqual(s.headingFontForTesting, RV.sans(UI.Font.title, .semibold))
        }
    }

    func testFlipsOnABuiltInstance() {
        var s: NewFlowSheet!
        RoastTestTheme.with(dark: true, roast: false) { s = sheet(); s.refreshRoast() }
        RoastTestTheme.with(dark: true, roast: true) {
            s.refreshRoast()
            XCTAssertTrue(s.visibleButtonsForTesting.allSatisfy { $0 is RoastButton })
            XCTAssertEqual(s.returnOwnersForTesting, 1)
            XCTAssertEqual(s.headingFontForTesting.familyName, "Fraunces")
        }
        RoastTestTheme.with(dark: true, roast: false) {
            s.refreshRoast()
            XCTAssertTrue(s.visibleButtonsForTesting.allSatisfy { $0 is FlatButton })
            XCTAssertEqual(s.returnOwnersForTesting, 1)
            XCTAssertEqual(s.headingFontForTesting, RV.sans(UI.Font.title, .semibold))
        }
    }

    func testSnapshots() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let s = sheet()
                s.refreshRoast()
                ViewSnapshot.write(s.snapshotView, size: s.snapshotView.fittingSize, dark: dark, name: "sheet-newflow-\(dark ? "dark" : "light")-roast")
            }
        }
    }
}
