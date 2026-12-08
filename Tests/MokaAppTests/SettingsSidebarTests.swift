import XCTest
import AppKit
import SwiftUI
import MokaCore
@testable import MokaApp

/// The Settings category list is drawn in Moka's chrome: themed rows, not the system sidebar list whose selection
/// turned into a black bar over the Roast themes.
@MainActor
final class SettingsSidebarTests: XCTestCase {
    private func all<T: NSView>(_ type: T.Type, in v: NSView) -> [T] {
        ((v as? T).map { [$0] } ?? []) + v.subviews.flatMap { all(type, in: $0) }
    }

    func testRowColoursComeFromTheTheme() {
        for (dark, roast) in [(true, true), (false, true), (true, false)] {
            RoastTestTheme.with(dark: dark, roast: roast) {
                let t = ThemeRegistry.shared.resolvedChrome(dark: dark)
                XCTAssertEqual(SettingsSidebarStyle.fill(selected: true, hovering: false, t), t.selected)
                XCTAssertEqual(SettingsSidebarStyle.fill(selected: false, hovering: true, t), t.hover)
                XCTAssertNil(SettingsSidebarStyle.fill(selected: false, hovering: false, t))
                XCTAssertEqual(SettingsSidebarStyle.text(selected: true, t), t.text)
                XCTAssertEqual(SettingsSidebarStyle.text(selected: false, t), t.secondaryText)
                XCTAssertGreaterThanOrEqual(ChromeTheme.contrast(t.text, t.panel), 4.5)
            }
        }
    }

    func testSidebarIsNotASystemList() {
        RoastTestTheme.with(dark: false, roast: true) {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("settings-sidebar-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir) }
            var settings = AppSettings()
            let registry = ThemeRegistry()
            let appearance = AppearanceModel(store: ThemeStore(directory: dir, registry: registry), registry: registry,
                                             readSettings: { settings }, writeSettings: { $0(&settings) }, reapply: {})
            let host = NSHostingView(rootView: SettingsView(model: SettingsModel(), appearance: appearance, destination: .plugins))
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.contentView = host
            for _ in 0..<6 { RunLoop.current.run(until: Date().addingTimeInterval(0.05)); host.layoutSubtreeIfNeeded() }
            XCTAssertTrue(all(NSOutlineView.self, in: host).isEmpty)
            XCTAssertTrue(all(NSTableView.self, in: host).filter { $0.frame.width < 200 }.isEmpty)
            w.contentView = nil; w.close()
        }
    }
}
