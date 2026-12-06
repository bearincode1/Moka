import XCTest
import AppKit
import IDEmCore
@testable import IDEmApp

/// The palette, task editor and welcome window under the Roast themes and today's.
@MainActor
final class DialogsRoastTests: XCTestCase {
    // MARK: Palette

    private func palette(_ log: Log? = nil) -> PaletteController {
        let p = PaletteController()
        let items = ["AppDelegate.swift", "Palette.swift", "Package.swift"].map { name in
            PaletteItem(title: name, subtitle: "Sources/IDEmApp", icon: "doc") { log?.activated.append(name) }
        }
        p.setItemsForTesting(items)
        return p
    }
    final class Log { var activated: [String] = [] }

    func testPaletteRoastBackdropRadiusAndSelectedRow() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let p = palette()
                p.refreshRoast()
                XCTAssertTrue(p.isRoastBackdropVisibleForTesting)
                XCTAssertEqual(p.backdropRadiusForTesting, 16)
                XCTAssertTrue(p.rowViewForTesting(0) is PaletteRoastRowView)
                XCTAssertTrue(p.rowViewForTesting(1) is PaletteRoastRowView)
                XCTAssertEqual(p.selectedRowForTesting, 0)
            }
        }
    }

    func testPaletteNonRoastIsUnchanged() {
        RoastTestTheme.with(dark: true, roast: false) {
            let p = palette()
            p.refreshRoast()
            XCTAssertFalse(p.isRoastBackdropVisibleForTesting)
            XCTAssertEqual(p.backdropRadiusForTesting, 0)
            XCTAssertFalse(p.rowViewForTesting(0) is PaletteRoastRowView)
            XCTAssertEqual(p.panel.contentView?.layer?.masksToBounds ?? false, false)
        }
    }

    func testPaletteFlipsOnABuiltInstance() {
        var p: PaletteController!
        RoastTestTheme.with(dark: true, roast: false) { p = palette(); p.refreshRoast() }
        RoastTestTheme.with(dark: true, roast: true) {
            p.refreshRoast()
            XCTAssertTrue(p.isRoastBackdropVisibleForTesting)
            XCTAssertEqual(p.backdropRadiusForTesting, 16)
            XCTAssertTrue(p.rowViewForTesting(0) is PaletteRoastRowView)
        }
        RoastTestTheme.with(dark: true, roast: false) {
            p.refreshRoast()
            XCTAssertFalse(p.isRoastBackdropVisibleForTesting)
            XCTAssertEqual(p.backdropRadiusForTesting, 0)
            XCTAssertFalse(p.rowViewForTesting(0) is PaletteRoastRowView)
        }
    }

    func testPaletteKeyboardNavigationStillWorksUnderRoastAndToday() {
        for roast in [true, false] {
            RoastTestTheme.with(dark: true, roast: roast) {
                let log = Log()
                let p = palette(log)
                p.refreshRoast()
                XCTAssertTrue(p.sendCommandForTesting(#selector(NSResponder.moveDown(_:))))
                XCTAssertEqual(p.selectedRowForTesting, 1)
                XCTAssertTrue(p.sendCommandForTesting(#selector(NSResponder.moveDown(_:))))
                XCTAssertTrue(p.sendCommandForTesting(#selector(NSResponder.moveDown(_:))))   // clamps at the last row
                XCTAssertEqual(p.selectedRowForTesting, 2)
                XCTAssertTrue(p.sendCommandForTesting(#selector(NSResponder.moveUp(_:))))
                XCTAssertEqual(p.selectedRowForTesting, 1)
                XCTAssertTrue(p.sendCommandForTesting(#selector(NSResponder.insertNewline(_:))))
                XCTAssertEqual(log.activated, ["Palette.swift"])
                XCTAssertFalse(p.panel.isVisible)
                XCTAssertTrue(p.sendCommandForTesting(#selector(NSResponder.cancelOperation(_:))))
                XCTAssertFalse(p.sendCommandForTesting(#selector(NSResponder.moveLeft(_:))))
            }
        }
    }

    func testPaletteSnapshots() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let p = palette()
                p.refreshRoast()
                p.table.selectRowIndexes([1], byExtendingSelection: false)
                ViewSnapshot.write(p.effect, size: NSSize(width: 640, height: 300), dark: dark, name: "sheet-palette-\(dark ? "dark" : "light")-roast")
            }
        }
    }
}
