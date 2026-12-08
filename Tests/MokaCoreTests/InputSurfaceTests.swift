import XCTest
import AppKit
@testable import MokaCore

/// Every boxed input shares one surface: `inputFill` inside an `inputRim` hairline, so a field never melts into its sheet.
@MainActor
final class InputSurfaceTests: XCTestCase {
    private func rgba(_ c: NSColor) -> [CGFloat] {
        let s = c.usingColorSpace(.deviceRGB)!
        return [s.redComponent, s.greenComponent, s.blueComponent, s.alphaComponent]
    }

    func testInputSurfaceFollowsTheFieldStyleRule() {
        for (dark, roast) in [(true, true), (false, true), (true, false), (false, false)] {
            RoastTestTheme.with(dark: dark, roast: roast) {
                let t = ThemeRegistry.shared.resolvedChrome(dark: dark)
                XCTAssertEqual(rgba(t.inputFill), rgba(dark ? t.fill : t.editor))
                XCTAssertEqual(rgba(t.inputRim), rgba(dark ? t.rim : t.border))
            }
        }
    }

    func testInputSurfaceIsNotThePanelUnderRoast() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let t = ThemeRegistry.shared.resolvedChrome(dark: dark)
                XCTAssertNotEqual(rgba(t.inputFill), rgba(t.panel))
                XCTAssertNotEqual(rgba(t.inputRim), rgba(t.panel))
            }
        }
    }

    func testFlatScrollViewUsesTheInputSurface() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let t = ThemeRegistry.shared.resolvedChrome(dark: dark)
                let s = FlatScrollView(frame: NSRect(x: 0, y: 0, width: 100, height: 60))
                s.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                s.viewDidChangeEffectiveAppearance()
                XCTAssertEqual(s.layer?.backgroundColor.flatMap { NSColor(cgColor: $0) }.map(rgba), rgba(t.inputFill))
                XCTAssertEqual(s.layer?.borderColor.flatMap { NSColor(cgColor: $0) }.map(rgba), rgba(t.inputRim))
            }
        }
    }
}
