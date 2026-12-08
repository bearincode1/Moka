import XCTest
import AppKit
@testable import MokaCore

final class UITokensTests: XCTestCase {
    /// One typeface for the whole app: every built-in theme draws headings, interface text and monospaced chrome in
    /// JetBrains Mono. Only the radii still differ between the Roast themes and the rest.
    func testEveryThemeUsesJetBrainsMono() {
        for theme in BuiltInThemes.all {
            let t = UITokens.tokens(for: theme)
            XCTAssertEqual(t.uiFamily, "JetBrains Mono", theme.name)
            XCTAssertEqual(t.headingFamily, "JetBrains Mono", theme.name)
            XCTAssertEqual(t.monoFamily, "JetBrains Mono", theme.name)
        }
    }

    func testRoastTokens() {
        let t = UITokens.tokens(for: BuiltInThemes.darkRoast)
        XCTAssertEqual(t.radiusSmall, 6); XCTAssertEqual(t.radiusMedium, 10)
        XCTAssertEqual(t.radiusIsland, 22); XCTAssertEqual(t.radiusLarge, 16)
    }

    func testOtherThemesKeepTheirRadii() {
        let t = UITokens.tokens(for: BuiltInThemes.glassDark)
        XCTAssertEqual(t.radiusSmall, 4); XCTAssertEqual(t.radiusMedium, 6); XCTAssertEqual(t.radiusLarge, 10)
        XCTAssertEqual(t.radiusIsland, CGFloat(BuiltInThemes.glassDark.style.cornerRadius))
    }

    /// The bundled family has a Regular and a Bold face: lighter weights draw in Regular, semibold and up in Bold,
    /// so "medium" labels do not all turn bold.
    func testWeightsMapToTheBundledFaces() {
        RoastTestTheme.registerRepoFonts()
        let face = { (w: NSFont.Weight) in UI.Font.make(family: "JetBrains Mono", size: 13, weight: w).fontName }
        XCTAssertEqual(face(.regular), "JetBrainsMono-Regular")
        XCTAssertEqual(face(.light), "JetBrainsMono-Regular")
        XCTAssertEqual(face(.medium), "JetBrainsMono-Regular")
        XCTAssertEqual(face(.semibold), "JetBrainsMono-Bold")
        XCTAssertEqual(face(.bold), "JetBrainsMono-Bold")
    }

    func testHeadingIsTheBoldFace() {
        RoastTestTheme.registerRepoFonts()
        let h = UI.Font.headingFont(family: "JetBrains Mono", size: 18)
        XCTAssertEqual(h.fontName, "JetBrainsMono-Bold"); XCTAssertEqual(h.pointSize, 18)
        XCTAssertEqual(UI.Font.headingFont(family: nil, size: 18), .systemFont(ofSize: 18, weight: .semibold))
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

    func testRadiusFollowsTheCurrentTokens() {
        XCTAssertEqual(UI.Radius.large, UITokens.current.radiusLarge)
    }

    @MainActor func testPublicFontsAreJetBrainsMonoInEveryTheme() {
        for (dark, roast) in [(true, true), (false, true), (true, false), (false, false)] {
            RoastTestTheme.with(dark: dark, roast: roast) {
                for f in [UI.Font.ui(14, .medium), UI.Font.monoUI(11), UI.Font.heading(18), UI.Font.base(), UI.Font.caption(), UI.Font.title()] {
                    XCTAssertEqual(f.familyName, "JetBrains Mono", "dark \(dark) roast \(roast)")
                }
                XCTAssertEqual(UI.Font.ui(14, .medium).pointSize, 14)
            }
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
