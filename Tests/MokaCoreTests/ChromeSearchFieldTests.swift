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

    /// While typing, the text sits where it is drawn, after the magnifier, not over the whole box.
    func testTypingStartsAfterTheMagnifier() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        let f = ChromeSearchField()
        w.contentView?.addSubview(f)
        f.frame = NSRect(x: 10, y: 10, width: 260, height: ChromeSearchField.height)
        w.makeFirstResponder(f)
        let editor = try! XCTUnwrap(f.currentEditor())
        let inField = f.convert(editor.bounds, from: editor)
        let cell = f.cell as! NSSearchFieldCell
        XCTAssertGreaterThanOrEqual(inField.minX, cell.searchButtonRect(forBounds: f.bounds).maxX)
        XCTAssertEqual(inField.midY, f.bounds.midY, accuracy: 1)
    }

    func testThemeColours() {
        RoastTestTheme.with(dark: true, roast: true) {
            let f = ChromeSearchField()
            XCTAssertEqual(f.textColor, ChromeTheme.current(for: f).text)
        }
    }
}
