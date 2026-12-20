import XCTest
import AppKit
import MokaCore
@testable import MokaApp

/// Find results mark the match with the theme's Folio highlighter wash, not a fixed blue.
@MainActor
final class FindHighlightTests: XCTestCase {
    func testMatchHighlightIsTheThemeWash() {
        for (dark, roast) in [(true, true), (false, true), (true, false)] {
            RoastTestTheme.with(dark: dark, roast: roast) {
                let t = ThemeRegistry.shared.resolvedChrome(dark: dark)
                XCTAssertEqual(ResultsPanel.matchHighlight(t), t.wash.withAlphaComponent(0.55))
            }
        }
    }
}
