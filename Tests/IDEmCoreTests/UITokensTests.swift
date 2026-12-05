import XCTest
import AppKit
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
}
