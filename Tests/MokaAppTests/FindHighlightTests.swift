import XCTest
import AppKit
import MokaCore
@testable import MokaApp

/// Find results mark the match with the theme's accent, not a fixed blue.
@MainActor
final class FindHighlightTests: XCTestCase {
    func testMatchHighlightIsTheAccent() {
        for (dark, roast) in [(true, true), (false, true), (true, false)] {
            RoastTestTheme.with(dark: dark, roast: roast) {
                let t = ThemeRegistry.shared.resolvedChrome(dark: dark)
                XCTAssertEqual(ResultsPanel.matchHighlight(t), t.accent.withAlphaComponent(0.35))
            }
        }
    }
}
