import XCTest
import AppKit
@testable import MokaCore

@MainActor final class DialogButtonRowTests: XCTestCase {
    @objc private func noop() {}

    func testRoastThemeShowsRoastButtonsWithOneOwnerPerKey() {
        RoastTestTheme.with(dark: true, roast: true) {
            let row = DialogButtonRow(confirm: "OK", target: self, confirmAction: #selector(noop), cancelAction: #selector(noop))
            XCTAssertTrue(row.visibleButtons.allSatisfy { $0 is RoastButton })
            XCTAssertEqual(row.visibleButtons.map(\.keyEquivalent), ["\u{1b}", "\r"])
            XCTAssertEqual(row.visibleButtons.map(\.title), ["Cancel", "OK"])
            row.confirm.isEnabled = false
            XCTAssertFalse(row.confirm.visible.isEnabled)
            XCTAssertEqual(UI.Font.sheetTitle(for: row).familyName, "Inter Variable")
        }
    }

    func testEveryThemeShowsTheFolioButtons() {
        RoastTestTheme.with(dark: true, roast: false) {
            let row = DialogButtonRow(confirm: "OK", target: self, confirmAction: #selector(noop), cancelAction: #selector(noop))
            XCTAssertTrue(row.visibleButtons.allSatisfy { $0 is RoastButton })
            XCTAssertEqual(row.visibleButtons.map(\.keyEquivalent), ["\u{1b}", "\r"])
            XCTAssertEqual(UI.Font.sheetTitle(for: row).familyName, "Inter Variable")
        }
    }
}
