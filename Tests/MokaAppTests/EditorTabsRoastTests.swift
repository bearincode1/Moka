import XCTest
import AppKit
import MokaCore
@testable import MokaApp

/// The editor tab strip under the Roast themes and today's. The editor text itself is untouched.
@MainActor
final class EditorTabsRoastTests: XCTestCase {
    private func area(active: Int = 1, dirty: Int? = 2) -> (EditorArea, [Document]) {
        let docs = ["Package.swift", "EditorArea.swift", "README.md"].map { Document(path: "/tmp/\($0)", text: "x", date: nil, settings: AppSettings()) }
        let a = EditorArea(frame: NSRect(x: 0, y: 0, width: 720, height: 240))
        a.show(documents: docs, active: active)
        a.layoutSubtreeIfNeeded()
        return (a, docs)
    }

    /// Folio II tabs in every theme: Instrument Sans 14, radius 9 pills on a 44 pt strip, no rim; a path bar below.
    func testFolioTabsInEveryTheme() {
        for roast in [true, false] {
            RoastTestTheme.with(dark: roast, roast: roast) {
                let (a, docs) = area()
                a.refreshRoast()
                XCTAssertEqual(a.tabViewsForTesting.count, 3)
                for t in a.tabViewsForTesting {
                    XCTAssertEqual(t.labelFontForTesting.familyName, UITokens.current.uiFamily)
                    XCTAssertEqual(t.labelFontForTesting.pointSize, 14)
                    XCTAssertEqual(t.cornerRadiusForTesting, 9)
                    XCTAssertFalse(t.drawsRimForTesting)
                }
                XCTAssertEqual(a.stripHeightForTesting, 44)
                XCTAssertTrue(a.pathForTesting.hasSuffix("EditorArea.swift"), a.pathForTesting)
                _ = docs
            }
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

    /// Switching palettes changes colours only: the strip and tab type stay put.
    func testPaletteFlipKeepsTheTabs() {
        var a: EditorArea!
        RoastTestTheme.with(dark: true, roast: false) { (a, _) = area(); a.refreshRoast() }
        var seen: [String] = []
        for (dark, roast) in [(true, true), (false, false), (false, true)] {
            RoastTestTheme.with(dark: dark, roast: roast) {
                a.refreshRoast()
                XCTAssertEqual(a.stripHeightForTesting, 44)
                XCTAssertFalse(a.tabViewsForTesting[1].drawsRimForTesting)
                let f = a.tabViewsForTesting[1].labelFontForTesting
                seen.append("\(f.familyName ?? "") \(f.pointSize)")
            }
        }
        XCTAssertEqual(Set(seen).count, 1, "\(seen)")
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
