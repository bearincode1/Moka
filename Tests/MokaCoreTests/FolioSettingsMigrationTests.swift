import XCTest
@testable import MokaCore

/// Moving a pre-Folio settings file onto Folio II keeps every choice the user made.
final class FolioSettingsMigrationTests: XCTestCase {
    private func decode(_ json: String) throws -> AppSettings {
        try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
    }

    func testOldFactoryStyleOverridesGoBackToTheTheme() throws {
        let s = try decode("""
        {"islandsOverride": true, "cornerRadiusOverride": 16, "gapOverride": 5, "materialOverride": "none",
         "chromeOpacityOverride": 0.5, "editorOpacityOverride": 0.5}
        """)
        XCTAssertFalse(s.hasAppearanceOverrides)
        XCTAssertTrue(s.folioAppearanceMigrated)
    }

    func testOverridesTheUserChangedStay() throws {
        let s = try decode("""
        {"islandsOverride": true, "cornerRadiusOverride": 10, "gapOverride": 5, "materialOverride": "none",
         "chromeOpacityOverride": 0.5, "editorOpacityOverride": 0.5}
        """)
        XCTAssertEqual(s.cornerRadiusOverride, 10)
        XCTAssertTrue(s.hasAppearanceOverrides)
    }

    /// Fonts are the user's: the migration leaves the interface and editor faces and sizes as they were.
    func testMigrationKeepsEveryFont() throws {
        let old = try decode(#"{"interfaceFontFamily": "Inter Variable", "interfaceFontSize": 11, "fontName": "JetBrainsMono-Regular"}"#)
        XCTAssertEqual(old.interfaceFontFamily, "Inter Variable")
        XCTAssertEqual(old.interfaceFontSize, 11)
        XCTAssertEqual(old.fontName, "JetBrainsMono-Regular", "the code editor font is the user's")
        let custom = try decode(#"{"interfaceFontFamily": "Avenir Next", "interfaceFontSize": 12}"#)
        XCTAssertEqual(custom.interfaceFontFamily, "Avenir Next")
        XCTAssertEqual(custom.interfaceFontSize, 12)
    }

    func testMigratesOnlyOnce() throws {
        let s = try decode(#"{"folioAppearanceMigrated": true, "interfaceFontFamily": "Inter Variable", "interfaceFontSize": 11}"#)
        XCTAssertEqual(s.interfaceFontFamily, "Inter Variable", "a later choice of Inter is kept")
    }

    func testRestoreFolioDefaultsClearsEveryOverride() {
        var s = AppSettings()
        s.cornerRadiusOverride = 4; s.materialOverride = "sidebar"; s.editorOpacityOverride = 0.9
        XCTAssertTrue(s.hasAppearanceOverrides)
        s.resetAppearanceOverrides()
        XCTAssertFalse(s.hasAppearanceOverrides)
    }

    func testFreshSettingsAreFolio() {
        let s = AppSettings()
        XCTAssertEqual(s.interfaceFontFamily, "Inter Variable")
        XCTAssertEqual(s.fontName, "JetBrainsMono-Regular")
        XCTAssertFalse(s.hasAppearanceOverrides)
    }
}
