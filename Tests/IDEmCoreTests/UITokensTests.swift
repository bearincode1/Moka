import XCTest
import AppKit
import CoreText
@testable import IDEmCore

final class UITokensTests: XCTestCase {
    func testRoastTokens() {
        let t = UITokens.tokens(for: BuiltInThemes.darkRoast)
        XCTAssertEqual(t.uiFamily, "Instrument Sans"); XCTAssertEqual(t.headingFamily, "Fraunces")
        XCTAssertEqual(t.monoFamily, "IBM Plex Mono")
        XCTAssertEqual(t.radiusSmall, 6); XCTAssertEqual(t.radiusMedium, 10)
        XCTAssertEqual(t.radiusIsland, 22); XCTAssertEqual(t.radiusLarge, 16)
    }

    func testOtherThemesKeepToday() {
        let t = UITokens.tokens(for: BuiltInThemes.phpstormDark)
        XCTAssertNil(t.uiFamily); XCTAssertNil(t.headingFamily); XCTAssertNil(t.monoFamily)
        XCTAssertEqual(t.radiusSmall, 4); XCTAssertEqual(t.radiusMedium, 6); XCTAssertEqual(t.radiusLarge, 10)
        XCTAssertEqual(t.radiusIsland, CGFloat(BuiltInThemes.phpstormDark.style.cornerRadius))
    }

    func testMissingFamilyFallsBackToSystem() {
        let f = UI.Font.make(family: "No Such Family 123", size: 13, weight: .medium)
        XCTAssertEqual(f, NSFont.systemFont(ofSize: 13, weight: .medium))
    }

    func testNilFamilyAndMonoFallbacks() {
        XCTAssertEqual(UI.Font.make(family: nil, size: 12, weight: .regular), NSFont.systemFont(ofSize: 12, weight: .regular))
        XCTAssertEqual(UI.Font.make(family: "No Such Family 123", size: 12, weight: .bold, monospacedFallback: true),
                       NSFont.monospacedSystemFont(ofSize: 12, weight: .bold))
    }

    func testInstalledFamilyIsUsed() {
        let f = UI.Font.make(family: "Helvetica", size: 13, weight: .regular)
        XCTAssertEqual(f.familyName, "Helvetica"); XCTAssertEqual(f.pointSize, 13)
    }

    func testDefaultThemePublicFontsAreSystem() {
        XCTAssertEqual(UI.Font.heading(18), NSFont.systemFont(ofSize: 18, weight: .semibold))
        XCTAssertEqual(UI.Radius.large, UITokens.current.radiusLarge)
    }

    /// The bundled fonts are registered by the app at launch; register them from the repo for this test process.
    private func registerBundledFonts() {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/Fonts")
        let fonts = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "ttf" }
        CTFontManagerRegisterFontURLs(fonts as CFArray, .process, true, nil)
    }

    @MainActor func testUIFontFollowsRoast() {
        registerBundledFonts()
        RoastTestTheme.with(dark: true, roast: true) {
            let f = UI.Font.ui(14, .medium)
            XCTAssertEqual(f.familyName, "Instrument Sans"); XCTAssertEqual(f.pointSize, 14)
        }
        RoastTestTheme.with(dark: true, roast: false) {
            XCTAssertEqual(UI.Font.ui(14, .medium), NSFont.systemFont(ofSize: 14, weight: .medium))
        }
    }

    @MainActor func testMonoUIFollowsRoast() {
        registerBundledFonts()
        RoastTestTheme.with(dark: false, roast: true) {
            let f = UI.Font.monoUI(11)
            XCTAssertEqual(f.familyName, "IBM Plex Mono"); XCTAssertEqual(f.pointSize, 11)
        }
        RoastTestTheme.with(dark: false, roast: false) {
            XCTAssertEqual(UI.Font.monoUI(11, .semibold), NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold))
        }
    }

    @MainActor func testRoastTestThemeRestoresSelection() {
        let before = ThemeRegistry.shared.selection
        let appearance = NSApplication.shared.appearance
        RoastTestTheme.with(dark: true, roast: true) {
            XCTAssertEqual(ThemeRegistry.shared.selection.dark, BuiltInThemes.darkRoastID)
            XCTAssertEqual(NSApp.appearance?.name, .darkAqua)
        }
        XCTAssertEqual(ThemeRegistry.shared.selection.light, before.light)
        XCTAssertEqual(ThemeRegistry.shared.selection.dark, before.dark)
        XCTAssertEqual(NSApp.appearance, appearance)
    }
}
