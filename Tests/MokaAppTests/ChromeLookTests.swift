import XCTest
import AppKit
import SwiftUI
@testable import MokaApp
@testable import MokaCore

/// Pieces of the window chrome that follow the one look: tool-window titles, the Welcome search box.
@MainActor final class ChromeLookTests: XCTestCase {
    private func all<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        view.subviews.flatMap { ($0 as? T).map { [$0] } ?? [] + all(type, in: $0) }
    }

    /// Every tool window's title is in the Fraunces heading face, in every theme.
    func testToolWindowTitleUsesTheHeadingFace() {
        RoastTestTheme.registerRepoFonts()
        for roast in [true, false] {
            RoastTestTheme.with(dark: true, roast: roast) {
                XCTAssertEqual(ToolDock(anchor: .bottom).titleFontForTesting.familyName, "Inter Variable")
            }
        }
    }

    /// The Welcome window searches with the form kit's box, not the system rounded field.
    func testWelcomeSearchIsTheKitBox() {
        RoastTestTheme.with(dark: true, roast: true) {
            let host = NSHostingView(rootView: WelcomeView(model: WelcomeModel(), open: { _ in }, browse: {}))
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 460), styleMask: [.titled], backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            win.contentView = host
            for _ in 0..<5 { host.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            let boxes = all(FieldTextBox.self, in: host)
            XCTAssertEqual(boxes.count, 1)
            XCTAssertEqual(boxes.first?.field.placeholderAttributedString?.string, "Search projects")
            win.close()
        }
    }

    /// The terminal draws its own Folio header (Terminal / Tests / Problems): the dock's title steps aside, other tools keep it.
    func testTerminalDockShowsOneHeader() {
        let dock = ToolDock(anchor: .bottom)
        dock.show(.terminal, view: NSView())
        XCTAssertTrue(dock.headerHiddenForTesting)
        dock.show(.problems, view: NSView())
        XCTAssertFalse(dock.headerHiddenForTesting)
    }
}
