import XCTest
import AppKit
@testable import MokaCore

/// Settings › Editor › Typography: the interface font and size, applied once at launch through `UITokens.interface`.
final class InterfaceTypographyTests: XCTestCase {
    override func tearDown() {
        UITokens.interface = nil
        super.tearDown()
    }

    func testNewSettingsDefaultToInterAtElevenPoints() {
        let s = AppSettings()
        XCTAssertEqual(s.interfaceFontFamily, "Inter Variable")
        XCTAssertEqual(s.interfaceFontSize, 11)
        XCTAssertEqual(s.fontSize, 13)
        XCTAssertEqual(s.fontName, "JetBrainsMono-Regular", "the editor keeps JetBrains Mono")
    }

    func testAnOlderSettingsFileGetsTheDefaults() throws {
        let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"fontName":"Menlo-Regular","fontSize":15}"#.utf8))
        XCTAssertEqual(old.fontName, "Menlo-Regular")
        XCTAssertEqual(old.interfaceFontFamily, "Inter Variable")
        XCTAssertEqual(old.interfaceFontSize, 11)
    }

    func testSettingsValuesBecomeFamilyAndScale() {
        XCTAssertEqual(UITokens.Interface(settingsFamily: "Inter Variable", size: 13), .init(family: "Inter Variable", scale: 1))
        XCTAssertNil(UITokens.Interface(settingsFamily: "System", size: 13).family, "System means SF Pro")
        XCTAssertNil(UITokens.Interface(settingsFamily: "  ", size: 13).family)
        XCTAssertEqual(UITokens.Interface(settingsFamily: "Inter Variable", size: 26).scale, 16.0 / 13.0, accuracy: 0.0001,
                       "sizes are clamped to the range rows are laid out for")
        XCTAssertEqual(UITokens.Interface(settingsFamily: "Inter Variable", size: 4).scale, 11.0 / 13.0, accuracy: 0.0001)
    }

    func testTheInterfaceFamilyReplacesHeadingsAndTextInEveryThemeButNotMonospacedChrome() {
        UITokens.interface = .init(family: "Inter Variable", scale: 1)
        for theme in BuiltInThemes.all {
            let t = UITokens.tokens(for: theme)
            XCTAssertEqual(t.uiFamily, "Inter Variable", theme.name)
            XCTAssertEqual(t.headingFamily, "Inter Variable", theme.name)
            XCTAssertEqual(t.monoFamily, "JetBrains Mono", theme.name)
        }
        UITokens.interface = .init(family: nil, scale: 1)
        XCTAssertNil(UITokens.tokens(for: BuiltInThemes.glassLight).uiFamily, "the system font")
    }

    func testTheScaleGrowsFontsAndControlHeights() {
        RoastTestTheme.registerRepoFonts()
        XCTAssertEqual(UI.Font.make(family: "Inter Variable", size: 13, weight: .regular).pointSize, 13)
        XCTAssertEqual(UI.Control.row, 24)

        UITokens.interface = .init(settingsFamily: "Inter Variable", size: 15)
        let font = UI.Font.make(family: "Inter Variable", size: 13, weight: .regular)
        XCTAssertEqual(font.pointSize, 15)
        XCTAssertEqual(font.familyName, "Inter Variable", "the bundled Inter is used")
        XCTAssertEqual(UI.Font.make(family: nil, size: 12, weight: .regular).pointSize, 14, "rounded to half points")
        XCTAssertGreaterThan(UI.Control.row, 24)

        UITokens.interface = .init(settingsFamily: "Inter Variable", size: 11)
        XCTAssertEqual(UI.Control.row, 24, "smaller text keeps the rows' height")
    }

    func testInterHeadingsUseTheSemiboldFace() {
        RoastTestTheme.registerRepoFonts()
        XCTAssertEqual(UI.Font.headingFont(family: "Inter Variable", size: 18).fontName, "InterVariable-SemiBold")
        XCTAssertEqual(UI.Font.headingFont(family: "JetBrains Mono", size: 18).fontName, "JetBrainsMono-Bold")
    }
}
