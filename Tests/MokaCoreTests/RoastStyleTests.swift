import XCTest
@testable import MokaCore

final class RoastStyleTests: XCTestCase {
    /// Folio II: every theme, built-in or a user's file, gets the one presentation.
    func testEveryThemeHasTheFolioPresentation() {
        XCTAssertNotNil(RoastStyle.for(BuiltInThemes.darkRoast))
        XCTAssertEqual(RoastStyle.for(BuiltInThemes.lightRoast)?.isDark, false)
        XCTAssertEqual(RoastStyle.for(BuiltInThemes.glassDark)?.isDark, true)
        var shadow = BuiltInThemes.darkRoast; shadow.source = nil          // as a user file would decode
        XCTAssertNotNil(RoastStyle.for(shadow))
        XCTAssertEqual(RoastStyle.for(shadow)?.fonts.heading, "Inter Variable")
    }

    func testBackdropRecipe() {
        let b = RoastStyle.for(BuiltInThemes.darkRoast)!.backdrop
        XCTAssertEqual(b.arcBands, ["#6E93B0", "#9A7896", "#B87A72", "#C49270", "#C8AE74", "#88A87A"])
        XCTAssertEqual(b.arcOpacity, 0.30, accuracy: 0.001)
        XCTAssertEqual(RoastStyle.for(BuiltInThemes.lightRoast)!.backdrop.arcOpacity, 0.38, accuracy: 0.001)
        XCTAssertEqual(b.gradient.map(\.color), ["#221C18", "#171411", "#19151A"])
    }

    func testFullRecipe() {
        let d = RoastStyle.for(BuiltInThemes.darkRoast)!.backdrop
        let l = RoastStyle.for(BuiltInThemes.lightRoast)!.backdrop
        XCTAssertEqual(d.glows, [.init(color: "#506E8C38", centerX: 1.0, centerY: 1.0, radiusX: 0.60, radiusY: 0.55),
                                 .init(color: "#78507333", centerX: 0.65, centerY: 0.0, radiusX: 0.55, radiusY: 0.60)])
        XCTAssertEqual(l.glows, [.init(color: "#5078A024", centerX: 1.0, centerY: 1.0, radiusX: 0.60, radiusY: 0.55),
                                 .init(color: "#965F8C1F", centerX: 0.65, centerY: 0.0, radiusX: 0.55, radiusY: 0.60)])
        XCTAssertEqual(l.gradient.map(\.color), ["#F2E9DC", "#ECE2D4", "#EBE2E4"])
        XCTAssertEqual(l.gradient.map(\.location), [0, 0.55, 1])
        XCTAssertEqual(d.gradient.map(\.location), [0, 0.55, 1])
        for b in [d, l] {
            XCTAssertEqual(b.gradientAngle, 165)
            XCTAssertEqual(b.arcInnerRadius, 0.375, accuracy: 0.0001)
            XCTAssertEqual(b.arcBandWidth, 30)
            XCTAssertEqual(b.arcCenter.x, 190); XCTAssertEqual(b.arcCenter.y, 60)
            XCTAssertEqual(b.arcBlur, 26)
        }
    }

    func testOverridesStillWin() {
        var s = AppSettings(); s.darkThemeID = "dark-roast"; s.cornerRadiusOverride = 6; s.islandsOverride = false
        let r = ThemeRegistry(); r.apply(settings: s)
        let style = r.resolvedStyle(dark: true, settings: s)
        XCTAssertEqual(style.cornerRadius, 6); XCTAssertFalse(style.islands)
        var plain = AppSettings(); plain.darkThemeID = "dark-roast"
        plain.islandsOverride = nil; plain.cornerRadiusOverride = nil; plain.gapOverride = nil
        plain.materialOverride = nil; plain.chromeOpacityOverride = nil; plain.editorOpacityOverride = nil
        r.apply(settings: plain)
        XCTAssertEqual(r.resolvedStyle(dark: true, settings: plain).cornerRadius, 17)     // the Folio island radius
        XCTAssertEqual(r.resolvedStyle(dark: true, settings: plain).chromeOpacity, 1, accuracy: 0.001)
    }
}
