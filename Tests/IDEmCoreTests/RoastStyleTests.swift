import XCTest
@testable import IDEmCore

final class RoastStyleTests: XCTestCase {
    func testOnlyBuiltInRoastsHaveRoastStyle() {
        XCTAssertNotNil(RoastStyle.for(BuiltInThemes.darkRoast))
        XCTAssertEqual(RoastStyle.for(BuiltInThemes.lightRoast)?.isDark, false)
        XCTAssertNil(RoastStyle.for(BuiltInThemes.phpstormDark))
        var shadow = BuiltInThemes.darkRoast; shadow.source = nil          // as a user file would decode
        XCTAssertNil(RoastStyle.for(shadow))
    }

    func testBackdropRecipe() {
        let b = RoastStyle.for(BuiltInThemes.darkRoast)!.backdrop
        XCTAssertEqual(b.arcBands, ["#6E93B0", "#9A7896", "#B87A72", "#C49270", "#C8AE74", "#88A87A"])
        XCTAssertEqual(b.arcOpacity, 0.30, accuracy: 0.001)
        XCTAssertEqual(RoastStyle.for(BuiltInThemes.lightRoast)!.backdrop.arcOpacity, 0.38, accuracy: 0.001)
        XCTAssertEqual(b.gradient.map(\.color), ["#221C18", "#171411", "#19151A"])
    }

    func testOverridesStillWin() {
        var s = AppSettings(); s.darkThemeID = "dark-roast"; s.cornerRadiusOverride = 6; s.islandsOverride = false
        let r = ThemeRegistry(); r.apply(settings: s)
        let style = r.resolvedStyle(dark: true, settings: s)
        XCTAssertEqual(style.cornerRadius, 6); XCTAssertFalse(style.islands)
        var plain = AppSettings(); plain.darkThemeID = "dark-roast"; r.apply(settings: plain)
        XCTAssertEqual(r.resolvedStyle(dark: true, settings: plain).cornerRadius, 22)     // not clamped to 16
        XCTAssertEqual(r.resolvedStyle(dark: true, settings: plain).chromeOpacity, 0.55, accuracy: 0.001)
    }
}
