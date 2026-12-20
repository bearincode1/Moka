import XCTest
import AppKit
@testable import MokaCore
import MokaSyntax
import MokaEditor

final class ThemeTests: XCTestCase {
    private func h(_ c: NSColor) -> String { ThemeColor.hex(c) }

    /// Folio II: the Glass themes take the Folio porcelain palettes from the kit (no longer the old Darcula/Light).
    func testGlassThemesUseTheFolioPalettes() {
        let reg = ThemeRegistry.shared
        let dark = reg.theme(id: "moka-glass-dark")!.chromeTheme, light = reg.theme(id: "moka-glass-light")!.chromeTheme
        XCTAssertEqual(h(dark.panel), "#20211F"); XCTAssertEqual(h(dark.editor), "#242624"); XCTAssertEqual(h(dark.accent), "#9ECFC0")
        XCTAssertEqual(h(light.panel), "#F0F1ED"); XCTAssertEqual(h(light.text), "#272B28"); XCTAssertEqual(h(light.accent), "#33645F")
        XCTAssertTrue(dark.isDark); XCTAssertFalse(light.isDark)
    }

    func testParseColourForms() {
        XCTAssertEqual(h(ThemeColor.parse("#abc")!), "#AABBCC")
        XCTAssertEqual(h(ThemeColor.parse("#abcd")!), "#AABBCCDD")
        XCTAssertEqual(h(ThemeColor.parse("#aabbcc")!), "#AABBCC")
        XCTAssertEqual(h(ThemeColor.parse("#aabbccdd")!), "#AABBCCDD")
        for bad in ["", "abc", "#ab", "#abcde", "#ggg", "#aabbccddee", "red"] { XCTAssertNil(ThemeColor.parse(bad), bad) }
    }

    func testUnknownThemeIDFallsBack() {
        var s = AppSettings()
        s.lightThemeID = "nope"; s.darkThemeID = "also-nope"
        XCTAssertEqual(ThemeRegistry.shared.active(dark: false, settings: s).id, "moka-glass-light")
        XCTAssertEqual(ThemeRegistry.shared.active(dark: true, settings: s).id, "moka-glass-dark")
    }

    func testSettingsDecodeWithoutThemeIDs() throws {
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"fontSize": 15}"#.utf8))
        XCTAssertEqual(s.lightThemeID, "light-roast")
        XCTAssertEqual(s.darkThemeID, "dark-roast")
        XCTAssertEqual(s.fontSize, 15)
    }

    func testChromeThemeIsDark() {
        XCTAssertTrue(ChromeTheme.dark.isDark)
        XCTAssertFalse(ChromeTheme.light.isDark)
        XCTAssertTrue(ThemeRegistry.shared.theme(id: "moka-glass-dark")!.chromeTheme.isDark)
    }

    func testActiveFollowsAppearance() {
        let reg = ThemeRegistry()
        let custom = Theme(id: "mine", name: "Mine", isDark: true, chrome: ["panel": "#112233", "text": "#DFE1E5"])
        reg.userThemes = [custom]
        var s = AppSettings()
        s.darkThemeID = "mine"
        XCTAssertEqual(reg.active(dark: true, settings: s).id, "mine")
        XCTAssertEqual(reg.active(dark: false, settings: s).id, "light-roast")
        // Incomplete theme is completed, never nil.
        XCTAssertEqual(h(reg.active(dark: true, settings: s).chromeTheme.panel), "#112233")
        XCTAssertEqual(h(reg.active(dark: true, settings: s).chromeTheme.text), h(ChromeTheme.dark.text))
        reg.apply(settings: s)
        XCTAssertEqual(h(reg.resolvedChrome(dark: true).panel), "#112233")
    }

    func testInvalidateBumpsGenerationAndNotifies() {
        let reg = ThemeRegistry()
        let g = reg.generation
        let exp = expectation(forNotification: ThemeRegistry.didChange, object: nil)
        reg.invalidate()
        wait(for: [exp], timeout: 1)
        XCTAssertEqual(reg.generation, g + 1)
    }

    func testRoastChromeCarriesStripes() {
        let c = ChromeTheme(theme: BuiltInThemes.darkRoast)
        // Folio II status inks come from the kit palettes; enamels are the same inks.
        XCTAssertEqual(ThemeColor.hex(c.tangerine), "#FFCC83")
        XCTAssertEqual(ThemeColor.hex(c.enamel(.tangerine)), ThemeColor.hex(c.tangerine))
        XCTAssertEqual(ThemeColor.hex(ChromeTheme(theme: BuiltInThemes.lightRoast).lagoon), "#2E6866")
        XCTAssertEqual(ThemeColor.hex(c.rim), "#F6EEDE26")
        XCTAssertEqual(ThemeColor.hex(ChromeTheme(theme: BuiltInThemes.lightRoast).enamel(.plum)), "#A03E30")
    }

    func testOldThemesGetFallbackStripes() throws {
        let json = ##"{"id":"x","name":"X","isDark":true,"chrome":{"panel":"#202020"}}"##
        let t = try JSONDecoder().decode(Theme.self, from: Data(json.utf8))
        let c = ChromeTheme(theme: t)
        XCTAssertEqual(c.plum, c.accent)
        XCTAssertEqual(c.rim, c.border)
        XCTAssertEqual(ThemeColor.hex(c.enamel(.meadow)), ThemeColor.hex(c.meadow))
        XCTAssertEqual(ThemeColor.hex(c.meadow), "#5FB865")
    }

    func testRoastTextContrastAgainstPanel() {
        for t in [BuiltInThemes.lightRoast, BuiltInThemes.darkRoast] {
            let c = ChromeTheme(theme: t)
            // Folio's "dim" ink is for hints and keys; the kit sets it at ≥ 4.3:1 on the side panel.
            for (n, col, floor) in [("mutedText", c.mutedText, 4.3), ("secondaryText", c.secondaryText, 4.5), ("text", c.text, 4.5)] {
                XCTAssertGreaterThanOrEqual(ChromeTheme.contrast(col, c.panel), floor, "\(t.id) \(n)")
            }
        }
    }

    func testStripeKeysSurviveReadableSecondaryAndDictionary() {
        let c = ChromeTheme(theme: BuiltInThemes.darkRoast).withReadableSecondary(minimum: 12)
        XCTAssertEqual(ThemeColor.hex(c.poppy), "#FA9180")
        XCTAssertEqual(ThemeColor.hex(c.enamel(.poppy)), "#FA9180", "Folio II: no separate enamel inks")
        XCTAssertEqual(c.dictionary["lagoon"], "#84C4C0")
    }
}

final class DefaultLookTests: XCTestCase {
    /// A new install: Roast themes following macOS and no overrides, so the themes' Folio II style applies.
    func testNewInstallLook() {
        let s = AppSettings()
        XCTAssertEqual(s.theme, "system")
        XCTAssertEqual(s.lightThemeID, BuiltInThemes.lightRoastID)
        XCTAssertEqual(s.darkThemeID, BuiltInThemes.darkRoastID)
        XCTAssertFalse(s.hasAppearanceOverrides)
    }

    /// An existing file without override keys keeps "use the theme's value".
    func testExistingFileKeepsThemeValues() throws {
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"fontSize": 15}"#.utf8))
        XCTAssertNil(s.islandsOverride); XCTAssertNil(s.cornerRadiusOverride); XCTAssertNil(s.materialOverride)
    }
}
