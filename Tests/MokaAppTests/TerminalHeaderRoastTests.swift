import XCTest
import AppKit
@testable import MokaCore
@testable import MokaTerminal
@testable import MokaApp

/// The terminal panel's header (tabs and "new terminal" button) under the Roast themes and today's. The terminal grid is untouched.
@MainActor
final class TerminalHeaderRoastTests: XCTestCase {
    private func panel() -> TerminalPanel {
        let p = TerminalPanel(shell: "/bin/cat", font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular))
        addTeardownBlock { @MainActor in p.terminateAll() }
        p.frame = NSRect(x: 0, y: 0, width: 700, height: 240)
        p.show(worktreePath: NSTemporaryDirectory())
        p.newSession()
        p.layoutSubtreeIfNeeded()
        return p
    }

    func testProductionTabIsMarked() {
        let p = panel()
        let before = p.sessionCount(for: NSTemporaryDirectory())
        p.runInDedicatedTab(named: "api-7f9c…-x2kzq", command: "true", reuse: false, production: true)
        XCTAssertEqual(p.sessionCount(for: NSTemporaryDirectory()), before + 1)
        XCTAssertEqual(p.activeSession?.isProduction, true)
        XCTAssertEqual(p.activeSession?.title, "PROD · api-7f9c…-x2kzq")
        p.runInDedicatedTab(named: "moka-mysql-1", command: "true", reuse: false)
        XCTAssertEqual(p.activeSession?.isProduction, false)
        XCTAssertEqual(p.activeSession?.title, "moka-mysql-1")
    }

    /// Seen in the app under Light Roast: the "PROD ·" tab was drawn in the normal text colour.
    func testProductionTabIsRedUnderRoast() {
        RoastTestTheme.with(dark: false, roast: true) {
            let p = panel()
            p.runInDedicatedTab(named: "api-x2kzq", command: "true", reuse: false, production: true)
            p.applyRoastHeader()
            let tabs = p.tabButtonsForTesting.compactMap { $0 as? RoastButton }
            XCTAssertEqual(tabs.count, 3)
            XCTAssertEqual(tabs[2].titleColorOverride, UI.Status.danger)
            XCTAssertEqual(tabs[2].titleColor(for: false), UI.Status.danger)
            XCTAssertNil(tabs[1].titleColorOverride)
        }
    }

    func testProductionTabIsRedWithoutRoast() {
        RoastTestTheme.with(dark: false, roast: false) {
            let p = panel()
            p.runInDedicatedTab(named: "api-x2kzq", command: "true", reuse: false, production: true)
            p.applyRoastHeader()
            let tab = p.tabButtonsForTesting[2]
            XCTAssertEqual(tab.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, UI.Status.danger)
        }
    }

    func testRoastHeaderUsesRoastButtons() {
        RoastTestTheme.with(dark: true, roast: true) {
            let p = panel()
            p.applyRoastHeader()
            XCTAssertEqual(p.tabButtonsForTesting.count, 2)
            XCTAssertTrue(p.tabButtonsForTesting.allSatisfy { $0 is RoastButton })
            let kinds = p.tabButtonsForTesting.compactMap { ($0 as? RoastButton)?.kind }
            if case .text(let q) = kinds[0] { XCTAssertFalse(q, "inactive tab is plain") } else { XCTFail("text kind") }
            if case .text(let q) = kinds[1] { XCTAssertTrue(q, "active tab is quiet") } else { XCTFail("text kind") }
            XCTAssertTrue(p.visibleAddButtonForTesting is RoastButton)
            XCTAssertEqual(p.headerHeightForTesting, 40)
            XCTAssertTrue(p.tabButtonsForTesting.allSatisfy { $0.keyEquivalent.isEmpty })
        }
    }

    func testNonRoastKeepsPlainButtonsAndFonts() {
        RoastTestTheme.with(dark: false, roast: false) {
            let p = panel()
            p.applyRoastHeader()
            XCTAssertTrue(p.tabButtonsForTesting.allSatisfy { !($0 is RoastButton) })
            XCTAssertFalse(p.visibleAddButtonForTesting is RoastButton)
            XCTAssertEqual(p.headerHeightForTesting, 26)
            let active = p.tabButtonsForTesting[1]
            let f = active.attributedTitle.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
            XCTAssertEqual(f, UI.Font.ui(12, .semibold))
        }
    }

    func testFlipBothWaysKeepsTerminalView() {
        var p: TerminalPanel!
        RoastTestTheme.with(dark: true, roast: false) { p = panel(); p.applyRoastHeader() }
        let view = p.activeSession?.view
        RoastTestTheme.with(dark: true, roast: true) {
            p.applyRoastHeader()
            XCTAssertTrue(p.tabButtonsForTesting.allSatisfy { $0 is RoastButton })
            XCTAssertTrue(p.activeSession?.view === view, "flip must not rebuild the grid")
            XCTAssertTrue(view?.superview != nil)
        }
        RoastTestTheme.with(dark: false, roast: false) {
            p.applyRoastHeader()
            XCTAssertTrue(p.tabButtonsForTesting.allSatisfy { !($0 is RoastButton) })
            XCTAssertEqual(p.headerHeightForTesting, 26)
        }
    }

    func testSnapshots() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let p = panel()
                p.applyRoastHeader()
                // The panel draws no background of its own (the host window does), so give it the panel colour.
                let host = ThemedView(frame: NSRect(x: 0, y: 0, width: 700, height: 240))
                p.frame = host.bounds; p.autoresizingMask = [.width, .height]
                host.addSubview(p)
                ViewSnapshot.write(host, size: NSSize(width: 700, height: 240), dark: dark, name: "screen-terminal-header-\(dark ? "dark" : "light")-roast")
            }
        }
    }
}
