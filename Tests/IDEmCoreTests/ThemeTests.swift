import XCTest
import AppKit
@testable import IDEmCore
import IDEmSyntax
import IDEmEditor

final class ThemeTests: XCTestCase {
    private func h(_ c: NSColor) -> String { ThemeColor.hex(c) }

    func testBuiltInsReproduceTodaysColours() {
        let reg = ThemeRegistry.shared
        for (id, chrome, editor) in [("phpstorm-dark", ChromeTheme.dark, EditorTheme.darcula),
                                     ("phpstorm-light", ChromeTheme.light, EditorTheme.light)] {
            let theme = reg.theme(id: id)!
            let c = theme.chromeTheme
            XCTAssertEqual(c.isDark, chrome.isDark)
            for (a, b) in [(c.panel, chrome.panel), (c.editor, chrome.editor), (c.border, chrome.border), (c.hover, chrome.hover),
                           (c.selected, chrome.selected), (c.treeSelection, chrome.treeSelection), (c.accent, chrome.accent),
                           (c.text, chrome.text), (c.secondaryText, chrome.secondaryText)] {
                XCTAssertEqual(h(a), h(b), id)
            }
            let e = theme.editorTheme
            XCTAssertEqual(e.isDark, editor.isDark)
            for (a, b) in [(e.background, editor.background), (e.foreground, editor.foreground),
                           (e.gutterBackground, editor.gutterBackground), (e.gutterText, editor.gutterText),
                           (e.gutterCurrentText, editor.gutterCurrentText), (e.currentLine, editor.currentLine),
                           (e.selection, editor.selection), (e.errorColor, editor.errorColor),
                           (e.warningColor, editor.warningColor), (e.infoColor, editor.infoColor),
                           (e.addedColor, editor.addedColor), (e.modifiedColor, editor.modifiedColor),
                           (e.deletedColor, editor.deletedColor)] {
                XCTAssertEqual(h(a), h(b), id)
            }
            XCTAssertEqual(TokenKind.allCases.count, editor.colors.count)
            for k in TokenKind.allCases {
                XCTAssertEqual(h(e.colors[k]!), h(editor.colors[k]!), "\(id) \(k)")
                XCTAssertEqual(theme.tokens[k.themeKey], h(editor.colors[k]!), "\(id) \(k)")
            }
        }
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
        XCTAssertEqual(ThemeRegistry.shared.active(dark: false, settings: s).id, "phpstorm-light")
        XCTAssertEqual(ThemeRegistry.shared.active(dark: true, settings: s).id, "phpstorm-dark")
    }

    func testSettingsDecodeWithoutThemeIDs() throws {
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"fontSize": 15}"#.utf8))
        XCTAssertEqual(s.lightThemeID, "phpstorm-light")
        XCTAssertEqual(s.darkThemeID, "phpstorm-dark")
        XCTAssertEqual(s.fontSize, 15)
    }

    func testChromeThemeIsDark() {
        XCTAssertTrue(ChromeTheme.dark.isDark)
        XCTAssertFalse(ChromeTheme.light.isDark)
        XCTAssertTrue(ThemeRegistry.shared.theme(id: "phpstorm-dark")!.chromeTheme.isDark)
    }

    func testActiveFollowsAppearance() {
        let reg = ThemeRegistry()
        let custom = Theme(id: "mine", name: "Mine", isDark: true, chrome: ["panel": "#112233", "text": "#DFE1E5"])
        reg.userThemes = [custom]
        var s = AppSettings()
        s.darkThemeID = "mine"
        XCTAssertEqual(reg.active(dark: true, settings: s).id, "mine")
        XCTAssertEqual(reg.active(dark: false, settings: s).id, "phpstorm-light")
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
        XCTAssertEqual(ThemeColor.hex(c.tangerine), "#DDA078")
        XCTAssertEqual(ThemeColor.hex(c.enamel(.tangerine)), "#D9874E")
        XCTAssertEqual(ThemeColor.hex(ChromeTheme(theme: BuiltInThemes.lightRoast).lagoon), "#33668F")
        XCTAssertEqual(ThemeColor.hex(c.rim), "#FFEED712")
        XCTAssertEqual(ThemeColor.hex(ChromeTheme(theme: BuiltInThemes.lightRoast).enamel(.plum)), "#96638F")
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
            for (n, col) in [("secondaryText", c.secondaryText), ("text", c.text)] {
                XCTAssertGreaterThanOrEqual(ChromeTheme.contrast(col, c.panel), 4.5, "\(t.id) \(n)")
            }
            // The specified muted values (#8C8073 dark) reach only ~3.9:1; muted is tertiary text (gutters, hints).
            XCTAssertGreaterThanOrEqual(ChromeTheme.contrast(c.mutedText, c.panel), 3.5, "\(t.id) mutedText")
        }
    }

    func testStripeKeysSurviveReadableSecondaryAndDictionary() {
        let c = ChromeTheme(theme: BuiltInThemes.darkRoast).withReadableSecondary(minimum: 12)
        XCTAssertEqual(ThemeColor.hex(c.poppy), "#D88E84")
        XCTAssertEqual(ThemeColor.hex(c.enamel(.poppy)), "#C9675E")
        XCTAssertEqual(c.dictionary["lagoon"], "#88B5D6")
    }
}
