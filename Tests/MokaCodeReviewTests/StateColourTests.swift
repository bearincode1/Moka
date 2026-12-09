import XCTest
import AppKit
import MokaCore
@testable import MokaCodeReview

/// The request-state pill takes its colour from the theme: merged is the plum enamel under Roast, never a system colour.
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

    func testMergedKeepsAPurpleOutsideRoast() {
        RoastTestTheme.with(dark: true, roast: false) {
            XCTAssertEqual(rgb(RV.stateColor("merged"), dark: true), [0xA3, 0x71, 0xF7])
        }
    }
}
