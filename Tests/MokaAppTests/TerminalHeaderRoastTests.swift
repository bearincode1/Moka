import XCTest
import AppKit
@testable import MokaCore
@testable import MokaTerminal
@testable import MokaApp

/// The terminal panel's Folio II header: "Terminal / Tests / Problems" tabs on a 37 pt header, session tabs when
/// there is more than one shell, + and × on the right. The terminal grid is untouched by theme changes.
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
    func testProductionTabIsPoppy() {
        for dark in [false, true] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let p = panel()
                p.runInDedicatedTab(named: "api-x2kzq", command: "true", reuse: false, production: true)
                p.applyRoastHeader()
                let tabs = p.tabButtonsForTesting.compactMap { $0 as? SessionTabButton }
                XCTAssertEqual(tabs.count, 3)
                XCTAssertTrue(tabs[2].isProduction)
                XCTAssertEqual(tabs[2].titleColor, ChromeTheme.current(for: tabs[2]).poppy)
                XCTAssertFalse(tabs[1].isProduction)
            }
        }
    }

    func testFolioHeader() {
        for dark in [false, true] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let p = panel()
                p.applyRoastHeader()
                XCTAssertEqual(p.headerHeightForTesting, 37)
                XCTAssertEqual(p.toolTabsForTesting.map(\.title), ["Terminal", "Tests", "Problems"])
                let active = p.toolTabsForTesting[0].attributedTitle
                XCTAssertEqual(active.attribute(.font, at: 0, effectiveRange: nil) as? NSFont, UI.Font.ui(13, .semibold))
                let quiet = p.toolTabsForTesting[1].attributedTitle
                XCTAssertEqual(quiet.attribute(.font, at: 0, effectiveRange: nil) as? NSFont, UI.Font.ui(13))
                XCTAssertEqual(p.visibleAddButtonForTesting.toolTip, "New terminal tab")
                XCTAssertEqual(p.closeButtonForTesting.toolTip, "Close terminal tab")
                // Two plain shells: one mono session tab each, the active one marked.
                let tabs = p.tabButtonsForTesting.compactMap { $0 as? SessionTabButton }
                XCTAssertEqual(tabs.count, 2)
                XCTAssertEqual(tabs.map(\.isActive), [false, true])
                XCTAssertEqual(tabs[0].titleFont, UI.Font.monoUI(12))
                XCTAssertTrue(p.tabButtonsForTesting.allSatisfy { $0.keyEquivalent.isEmpty })
            }
        }
    }

    /// Closing a tab that is not in front leaves the one in front where it was; many tabs stay inside the header.
    func testTabsCloseWithTheirCrossAndNarrowWhenMany() throws {
        let p = panel()
        p.newSession()
        let front = try XCTUnwrap(p.activeSession)
        let tabs = p.tabButtonsForTesting.compactMap { $0 as? SessionTabButton }
        XCTAssertEqual(tabs.count, 3)
        tabs[0].onClose?()
        XCTAssertEqual(p.sessionCount(for: NSTemporaryDirectory()), 2)
        XCTAssertTrue(p.activeSession === front)
        for i in 0..<8 { p.runInDedicatedTab(named: "container-with-a-long-name-\(i)", command: "true", reuse: false) }
        p.layoutSubtreeIfNeeded()
        let last = try XCTUnwrap(p.tabButtonsForTesting.last)
        let right = last.convert(last.bounds, to: p).maxX
        XCTAssertLessThanOrEqual(right, p.visibleAddButtonForTesting.convert(p.visibleAddButtonForTesting.bounds, to: p).minX)
    }

    func testSingleShellHasNoSessionTabs() {
        let p = TerminalPanel(shell: "/bin/cat", font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular))
        addTeardownBlock { @MainActor in p.terminateAll() }
        p.show(worktreePath: NSTemporaryDirectory())
        XCTAssertEqual(p.sessionCount(for: NSTemporaryDirectory()), 1)
        XCTAssertTrue(p.tabButtonsForTesting.isEmpty)
    }

    func testCaretAndPaletteFollowTheTheme() {
        RoastTestTheme.with(dark: true, roast: true) {
            let p = panel()
            p.applyRoastHeader()
            let t = ChromeTheme.current(for: p.activeSession!.view)
            XCTAssertEqual(p.activeSession?.view.caretColor, t.accent)
            XCTAssertEqual(TerminalSession.ansiPalette(t).count, 16)
        }
    }

    func testFlipBothWaysKeepsTerminalView() {
        var p: TerminalPanel!
        RoastTestTheme.with(dark: true, roast: true) { p = panel(); p.applyRoastHeader() }
        let view = p.activeSession?.view
        RoastTestTheme.with(dark: false, roast: true) {
            p.applyRoastHeader()
            XCTAssertTrue(p.activeSession?.view === view, "flip must not rebuild the grid")
            XCTAssertTrue(view?.superview != nil)
            XCTAssertEqual(p.headerHeightForTesting, 37)
        }
    }

    func testSnapshots() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let p = panel()
                p.applyRoastHeader()
                let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 240), styleMask: [.titled], backing: .buffered, defer: false)
                w.isReleasedWhenClosed = false
                w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                w.contentView = p
                p.activeSession?.view.feed(text: "\u{1b}[2J\u{1b}[H\u{1b}[31m❯\u{1b}[0m php artisan test --filter=InvoiceTest\r\n\u{1b}[32m✓ 12 passed\u{1b}[0m · 28 assertions · 0.43s\r\n")
                for _ in 0..<5 { RunLoop.current.run(until: Date().addingTimeInterval(0.05)); p.layoutSubtreeIfNeeded() }
                ViewSnapshot.write(p, size: NSSize(width: 700, height: 240), dark: dark, name: "screen-terminal-header-\(dark ? "dark" : "light")-roast")
                w.contentView = nil; w.close()
            }
        }
    }
}
