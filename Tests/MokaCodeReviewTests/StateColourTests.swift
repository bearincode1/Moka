import XCTest
import AppKit
import MokaCore
@testable import MokaCodeReview

/// The request-state pill takes its colour from the theme: merged is the theme's plum, never a system colour.
@MainActor
final class StateColourTests: XCTestCase {
    private func rgb(_ c: NSColor, dark: Bool) -> [Int] {
        var out: [Int] = []
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            let s = c.usingColorSpace(.deviceRGB)!
            out = [s.redComponent, s.greenComponent, s.blueComponent].map { Int(($0 * 255).rounded()) }
        }
        return out
    }

    func testMergedIsPlumUnderRoast() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let plum = ThemeRegistry.shared.resolvedChrome(dark: dark).enamel(.plum)
                XCTAssertEqual(rgb(RV.stateColor("merged"), dark: dark), rgb(plum, dark: dark))
                XCTAssertEqual(rgb(RV.stateColor("open"), dark: dark), rgb(RV.green, dark: dark))
                XCTAssertEqual(rgb(RV.stateColor("closed"), dark: dark), rgb(RV.secondary, dark: dark))
            }
        }
    }

    /// Every theme: merged is the theme's own plum, never a fixed system purple.
    func testMergedIsTheThemesPlumEverywhere() {
        RoastTestTheme.with(dark: true, roast: false) {
            let plum = ThemeRegistry.shared.resolvedChrome(dark: true).plum
            XCTAssertEqual(rgb(RV.stateColor("merged"), dark: true), rgb(plum, dark: true))
        }
    }
}
