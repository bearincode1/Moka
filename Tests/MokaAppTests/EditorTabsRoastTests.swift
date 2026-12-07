import XCTest
import AppKit
import MokaCore
@testable import MokaApp

/// The editor tab strip under the Roast themes and today's. The editor text itself is untouched.
@MainActor
final class EditorTabsRoastTests: XCTestCase {
    private func area(active: Int = 1, dirty: Int? = 2) -> (EditorArea, [Document]) {
        let docs = ["Package.swift", "EditorArea.swift", "README.md"].map { Document(path: "/tmp/\($0)", text: "x", settings: AppSettings()) }
        let a = EditorArea(frame: NSRect(x: 0, y: 0, width: 720, height: 240))
        a.show(documents: docs, active: active)
        a.layoutSubtreeIfNeeded()
        return (a, docs)
    }

    func testRoastTabsUseUiFontAndRimmedSelectedPill() {
        RoastTestTheme.with(dark: true, roast: true) {
            let (a, _) = area()
            a.refreshRoast()
            XCTAssertEqual(a.tabViewsForTesting.count, 3)
            for t in a.tabViewsForTesting {
                XCTAssertEqual(t.labelFontForTesting.familyName, UITokens.current.uiFamily)
                XCTAssertTrue([12.0, 13.0].contains(t.labelFontForTesting.pointSize))
                XCTAssertEqual(t.cornerRadiusForTesting, 10)
            }
            XCTAssertTrue(a.tabViewsForTesting[1].drawsRimForTesting)
            XCTAssertFalse(a.tabViewsForTesting[0].drawsRimForTesting)
            XCTAssertEqual(a.stripHeightForTesting, 36)
        }
    }

    func testNonRoastKeepsTodaysTabs() {
        RoastTestTheme.with(dark: false, roast: false) {
            let (a, _) = area()
            a.refreshRoast()
            for t in a.tabViewsForTesting {
                XCTAssertEqual(t.labelFontForTesting, UI.Font.ui(UI.Font.base))
                XCTAssertFalse(t.drawsRimForTesting)
            }
            XCTAssertEqual(a.stripHeightForTesting, UI.Control.regular)
        }
    }

    func testCloseButtonsAndDirtyDotsStillWork() {
        RoastTestTheme.with(dark: true, roast: true) {
            let (a, docs) = area()
            a.refreshRoast()
            var closed: Int?
            a.onClose = { closed = $0 }
            a.show(documents: docs, active: 1)
            a.tabViewsForTesting[2].closeButtonForTesting.performClick(nil)
            XCTAssertEqual(closed, 2)
            XCTAssertTrue(a.tabViewsForTesting.allSatisfy { !$0.dirtyDotVisibleForTesting })
            a.tabViewsForTesting[0].isDirty = true
            XCTAssertTrue(a.tabViewsForTesting[0].dirtyDotVisibleForTesting)
        }
    }

    func testFlipBothWays() {
        var a: EditorArea!
        RoastTestTheme.with(dark: true, roast: false) { (a, _) = area(); a.refreshRoast() }
        RoastTestTheme.with(dark: true, roast: true) {
            a.refreshRoast()
            XCTAssertEqual(a.stripHeightForTesting, 36)
            XCTAssertTrue(a.tabViewsForTesting[1].drawsRimForTesting)
            XCTAssertEqual(a.tabViewsForTesting[1].labelFontForTesting.familyName, UITokens.current.uiFamily)
        }
        RoastTestTheme.with(dark: false, roast: false) {
            a.refreshRoast()
            XCTAssertEqual(a.stripHeightForTesting, UI.Control.regular)
            XCTAssertFalse(a.tabViewsForTesting[1].drawsRimForTesting)
            XCTAssertEqual(a.tabViewsForTesting[1].labelFontForTesting, UI.Font.ui(UI.Font.base))
        }
    }

    func testSnapshots() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let (a, docs) = area()
                a.refreshRoast()
                _ = docs
                a.tabViewsForTesting[2].isDirty = true
                ViewSnapshot.write(a, size: NSSize(width: 720, height: 240), dark: dark, name: "screen-editor-tabs-\(dark ? "dark" : "light")-roast")
            }
        }
    }
}
