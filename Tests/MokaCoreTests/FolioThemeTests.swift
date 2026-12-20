import AppKit
import XCTest
import MokaCore

/// Copy into Tests/MokaCoreTests when starting the native implementation.
final class FolioThemeTests: XCTestCase {
    let accents = ["light-roast": "#AC3821", "dark-roast": "#FF9272",
                   "moka-glass-light": "#33645F", "moka-glass-dark": "#9ECFC0",
                   "terracotta": "#994923", "tundra": "#A0BFDA"]

    func testOneDesignAcrossAllPalettes() throws {
        let themes = BuiltInThemes.all
        XCTAssertEqual(themes.count, accents.count)
        XCTAssertEqual(Set(themes.map(\.id)), Set(accents.keys))
        for raw in themes {
            let theme = ThemeDerivation.complete(raw)
            XCTAssertEqual(theme.chrome["accent"], accents[theme.id], raw.id)
            XCTAssertEqual(theme.style.cornerRadius, 17, raw.id)
            XCTAssertEqual(theme.style.gap, 9, raw.id)
            XCTAssertTrue(theme.style.islands, raw.id)
            XCTAssertEqual(theme.style.material, "none", raw.id)
            XCTAssertEqual(theme.style.chromeOpacity, 1, raw.id)
            XCTAssertEqual(theme.style.editorOpacity, 1, raw.id)
            let frame = try XCTUnwrap(theme.style.windowBackground.flatMap(ThemeColor.parse))
            for key in ["panel", "editor"] {
                let surface = try XCTUnwrap(theme.chrome[key].flatMap(ThemeColor.parse))
                XCTAssertGreaterThanOrEqual(Contrast.ratio(frame, surface), ThemeDerivation.backdropFloor, raw.id)
            }
        }
    }

    func testSameTypographyBeforeUserOverrides() {
        let saved = UITokens.interface
        defer { UITokens.interface = saved }
        UITokens.interface = nil
        for raw in BuiltInThemes.all {
            let tokens = UITokens.tokens(for: raw)
            XCTAssertEqual(tokens.headingFamily, "Inter Variable", raw.id)
            XCTAssertEqual(tokens.uiFamily, "Inter Variable", raw.id)
            XCTAssertEqual(tokens.monoFamily, "JetBrains Mono", raw.id)
            XCTAssertEqual(tokens.radiusIsland, 17, raw.id)
        }
    }

    func testFreshSettingsAndReversibleOverrides() {
        let registry = ThemeRegistry()
        var settings = AppSettings()
        XCTAssertEqual(settings.lightThemeID, "light-roast")
        XCTAssertEqual(settings.darkThemeID, "dark-roast")
        registry.apply(settings: settings)
        for dark in [false, true] {
            let style = registry.resolvedStyle(dark: dark, settings: settings)
            XCTAssertEqual(style.gap, 9)
            XCTAssertEqual(style.cornerRadius, 17)
            XCTAssertEqual(style.editorOpacity, 1)
            XCTAssertEqual(style.chromeOpacity, 1)
        }
        settings.gapOverride = 4
        settings.islandsOverride = false
        let changed = registry.resolvedStyle(dark: true, settings: settings)
        XCTAssertFalse(changed.islands)
        XCTAssertEqual(changed.gap, 4)
        settings.gapOverride = nil
        settings.islandsOverride = nil
        XCTAssertEqual(registry.resolvedStyle(dark: true, settings: settings).gap, 9)
        XCTAssertTrue(registry.resolvedStyle(dark: false, settings: settings).islands)
    }
}
