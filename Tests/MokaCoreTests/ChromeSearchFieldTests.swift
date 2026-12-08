import XCTest
import AppKit
@testable import MokaCore

/// The tool windows' search box: a real search field, drawn as the theme's input box.
@MainActor final class ChromeSearchFieldTests: XCTestCase {
    func testDrawsItsOwnBoxAndKeepsSearchBehaviour() {
        let f = ChromeSearchField()
        XCTAssertFalse(f.isBezeled)
        XCTAssertFalse(f.drawsBackground)
        XCTAssertTrue(f.cell is ChromeSearchFieldCell)
        XCTAssertEqual(f.intrinsicContentSize.height, ChromeSearchField.height)
        f.placeholderString = "Search runs"
        XCTAssertEqual(f.placeholderAttributedString?.string, "Search runs")
        f.frame = NSRect(x: 0, y: 0, width: 220, height: ChromeSearchField.height)
        let cell = f.cell as! NSSearchFieldCell
        let text = cell.searchTextRect(forBounds: f.bounds), glass = cell.searchButtonRect(forBounds: f.bounds)
        XCTAssertGreaterThanOrEqual(text.minX, glass.maxX, "the text starts after the magnifier")
        XCTAssertEqual(text.midY, f.bounds.midY, accuracy: 1, "the text is centred in the box")
    }

    func testThemeColours() {
        RoastTestTheme.with(dark: true, roast: true) {
            let f = ChromeSearchField()
            XCTAssertEqual(f.textColor, ChromeTheme.current(for: f).text)
        }
    }
}
