import XCTest
import AppKit
@testable import MokaCore
@testable import MokaAgents

/// The new-session form takes the shared sheet title and button row.
@MainActor final class NewSessionKitTests: XCTestCase {
    private func draft() -> NewSessionDraftView {
        let d = NewSessionDraftView(profiles: [AgentProfile(id: "claude", name: "Claude Code", icon: "sparkles", command: "npx")],
                                    defaultProfileID: "claude", isolationDefault: (false, nil), prefill: DraftPrefill())
        d.frame = NSRect(x: 0, y: 0, width: 760, height: 620)
        d.layoutSubtreeIfNeeded()
        return d
    }

    func testRoast() {
        RoastTestTheme.with(dark: true, roast: true) {
            let d = draft()
            XCTAssertTrue(d.dialogButtons.visibleButtons.allSatisfy { $0 is RoastButton })
            XCTAssertEqual(d.dialogButtons.visibleButtons.map(\.title), ["Cancel", "Start"])
            XCTAssertEqual(d.dialogButtons.confirm.visible.keyEquivalent, "\r")
            XCTAssertEqual(d.dialogButtons.confirm.visible.keyEquivalentModifierMask, [.command])
            XCTAssertEqual(d.dialogButtons.cancel?.visible.keyEquivalent, "", "the composer owns Escape")
            XCTAssertEqual(d.heading.font?.familyName, "Inter Variable")
        }
    }

    func testOtherThemes() {
        RoastTestTheme.with(dark: true, roast: false) {
            let d = draft()
            XCTAssertTrue(d.dialogButtons.visibleButtons.allSatisfy { $0 is RoastButton }, "Folio buttons in every theme")
            XCTAssertEqual(d.heading.font?.familyName, "Inter Variable")
        }
    }

    /// The prompt box is an input like the pickers above it: the raised fill, the field radius and the input rim.
    func testComposerIsAFieldBox() {
        for (dark, roast) in [(true, true), (false, true), (true, false)] {
            RoastTestTheme.with(dark: dark, roast: roast) {
                let d = draft()
                let frame = d.composerFrameForTesting
                let t = ChromeTheme.current(for: frame)
                XCTAssertEqual(frame.layer?.backgroundColor, t.inputFill.cgColor, "dark \(dark) roast \(roast)")
                XCTAssertEqual(frame.layer?.borderColor, t.inputRim.cgColor)
                XCTAssertEqual(frame.layer?.cornerRadius, FieldStyle.radius)
                frame.focused = true
                XCTAssertEqual(frame.layer?.borderColor, t.accent.cgColor)
            }
        }
    }
}
