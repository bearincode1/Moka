import AppKit
import XCTest
@testable import MokaCore

/// Install beside MokaLoadingViewTests in Tests/MokaCoreTests.
/// Keep one window and indicator alive across changes to the palette and the available space.
@MainActor final class FolioMotionTests: XCTestCase {
    func testCoffeeSurvivesAllPalettesAndSizes() throws {
        let registry = ThemeRegistry.shared
        let old = registry.selection
        let userThemes = registry.userThemes
        let app = NSApplication.shared
        let previousAppearance = app.appearance
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 120, height: 120),
                              styleMask: [], backing: .buffered, defer: true)
        let indicator = MokaLoadingView(reduceMotion: { false })
        defer {
            indicator.stopAnimation(nil)
            indicator.removeFromSuperview()
            registry.userThemes = userThemes
            var saved = AppSettings()
            saved.lightThemeID = old.light
            saved.darkThemeID = old.dark
            registry.apply(settings: saved)
            app.appearance = previousAppearance
        }
        registry.userThemes = []
        window.contentView?.addSubview(indicator)
        indicator.startAnimation(nil)
        let sizes: [(CGFloat, MokaLoadingVariant)] = [
            (12, .cup), (14, .cup), (23.9, .cup), (24, .pot), (40, .pot), (44, .pot),
            (47.9, .pot), (48, .pour), (64, .pour), (14, .cup)
        ]
        for theme in BuiltInThemes.all {
            var settings = AppSettings()
            if theme.isDark { settings.darkThemeID = theme.id } else { settings.lightThemeID = theme.id }
            registry.apply(settings: settings)
            app.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
            window.appearance = app.appearance
            XCTAssertEqual(registry.resolvedTheme(dark: theme.isDark).id, theme.id)
            for (height, expected) in sizes {
                indicator.setFrameSize(NSSize(width: 80, height: height))
                indicator.layoutSubtreeIfNeeded()
                XCTAssertEqual(indicator.variant, expected, theme.id)
                XCTAssertGreaterThan(indicator.animatedLayerCount, 0, theme.id)
                XCTAssertTrue(indicator.isAccessibilityElement())
                if expected != .pot {
                    let liquid = try XCTUnwrap(indicator.coffeeColor.flatMap { NSColor(cgColor: $0) })
                    XCTAssertEqual(ThemeColor.hex(liquid), theme.isDark ? "#C98A4B" : "#6B4226", theme.id)
                }
            }
        }
        indicator.stopAnimation(nil)
        XCTAssertEqual(indicator.animatedLayerCount, 0)
        XCTAssertFalse(indicator.isAccessibilityElement())
    }
}
