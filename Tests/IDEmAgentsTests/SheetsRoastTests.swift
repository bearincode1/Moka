import XCTest
import AppKit
@testable import IDEmAgents
import IDEmCore

/// The Agents sheets under the Roast themes and today's.
@MainActor
final class SheetsRoastTests: XCTestCase {
    private let claude = AgentProfile(id: "claude", name: "Claude Code", icon: "sparkles", command: "npx", args: ["-y", "x"])
    private let codex = AgentProfile(id: "codex", name: "Codex", icon: "terminal", command: "codex-acp", args: [])

    private func newSession() -> NewSessionSheet {
        let s = NewSessionSheet(profiles: [claude, codex], defaultProfileID: "claude", initialAttachments: [], initialPrompt: "Refactor")
        s.isInstalled = { _ in true }
        return s
    }

    func testNewSessionRoastButtonsAndKeys() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let s = newSession()
                s.refreshRoast()
                let v = s.visibleButtonsForTesting
                XCTAssertTrue(v.allSatisfy { $0 is RoastButton })
                guard let cancel = v[0] as? RoastButton, let start = v[1] as? RoastButton else { return XCTFail() }
                if case .text(let quiet) = cancel.kind { XCTAssertFalse(quiet) } else { XCTFail("cancel must be a plain text button") }
                if case .primary(let sc) = start.kind { XCTAssertEqual(sc, "⌘↩") } else { XCTFail("start must be primary") }
                XCTAssertNotNil(start.leadingImage, "portafilter")
                XCTAssertEqual(start.keyEquivalent, "\r")
                XCTAssertEqual(start.keyEquivalentModifierMask, [.command])
                XCTAssertEqual(cancel.keyEquivalent, "\u{1b}")
                XCTAssertEqual(s.keyOwnersForTesting.returnKey, 1)
                XCTAssertEqual(s.keyOwnersForTesting.escape, 1)
                let native = s.startTwinForTesting.native
                XCTAssertTrue(native.isHidden); XCTAssertEqual(native.keyEquivalent, "")
                XCTAssertEqual(s.headingFontForTesting.familyName, "Fraunces")
                XCTAssertEqual(s.headingFontForTesting.pointSize, 17)
                XCTAssertTrue(s.isStartEnabled)
            }
        }
    }

    func testNewSessionNonRoastIsUnchanged() {
        RoastTestTheme.with(dark: true, roast: false) {
            let s = newSession()
            s.refreshRoast()
            XCTAssertTrue(s.visibleButtonsForTesting.allSatisfy { $0 is FlatButton })
            XCTAssertEqual(s.startTwinForTesting.native.keyEquivalent, "\r")
            XCTAssertEqual(s.startTwinForTesting.native.keyEquivalentModifierMask, [.command])
            XCTAssertEqual(s.startTwinForTesting.roast.keyEquivalent, "")
            XCTAssertEqual(s.keyOwnersForTesting.returnKey, 1)
            XCTAssertEqual(s.keyOwnersForTesting.escape, 1)
            XCTAssertEqual(s.headingFontForTesting, UI.Font.ui(15, .semibold))
        }
    }

    func testNewSessionFlipsOnABuiltInstance() {
        var s: NewSessionSheet!
        RoastTestTheme.with(dark: true, roast: false) { s = newSession(); s.refreshRoast() }
        RoastTestTheme.with(dark: true, roast: true) {
            s.refreshRoast()
            XCTAssertTrue(s.visibleButtonsForTesting.allSatisfy { $0 is RoastButton })
            XCTAssertEqual(s.keyOwnersForTesting.returnKey, 1)
            XCTAssertEqual(s.headingFontForTesting.familyName, "Fraunces")
        }
        RoastTestTheme.with(dark: true, roast: false) {
            s.refreshRoast()
            XCTAssertTrue(s.visibleButtonsForTesting.allSatisfy { $0 is FlatButton })
            XCTAssertEqual(s.keyOwnersForTesting.returnKey, 1)
            XCTAssertEqual(s.headingFontForTesting, UI.Font.ui(15, .semibold))
        }
    }

    func testNewSessionStartStillWorksUnderRoast() {
        RoastTestTheme.with(dark: true, roast: true) {
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            var got: NewSessionRequest?
            let s = newSession()
            s.onStart = { got = $0 }
            s.present(in: win)
            s.clickStart()
            XCTAssertEqual(got?.profileID, "claude")
        }
    }

    func testNewSessionSnapshots() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let s = newSession()
                s.refreshRoast()
                ViewSnapshot.write(s.snapshotView, size: s.snapshotView.fittingSize, dark: dark, name: "sheet-newsession-\(dark ? "dark" : "light")-roast")
            }
        }
    }
}
