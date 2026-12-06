import XCTest
import AppKit
import IDEmCore
@testable import IDEmApp

@MainActor
final class ScreensRoastTests: XCTestCase {
    private let snapDir = "/private/tmp/claude-502/s/971029333651/scratchpad/snaps"

    private func makeTree() -> (FileTreeView, String) {
        let dir = NSTemporaryDirectory() + "roast-tree-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir + "/Sources", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir + "/Package.swift", contents: Data())
        FileManager.default.createFile(atPath: dir + "/README.md", contents: Data())
        let tree = FileTreeView(frame: NSRect(x: 0, y: 0, width: 260, height: 320))
        tree.setRoot(path: dir, title: "main", excluded: [], expanded: [])
        return (tree, dir)
    }

    func testProjectHeaderIsFrauncesUnderRoastAndTodaysFontOtherwise() {
        let (tree, dir) = makeTree()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        RoastTestTheme.with(dark: true, roast: true) {
            tree.refreshRoastHeader()
            XCTAssertEqual(tree.headerFontForTesting.familyName, "Fraunces")
            XCTAssertEqual(tree.headerFontForTesting.pointSize, 17)
        }
        RoastTestTheme.with(dark: true, roast: false) {
            tree.refreshRoastHeader()   // runtime flip back
            XCTAssertNotEqual(tree.headerFontForTesting.familyName, "Fraunces")
            XCTAssertEqual(tree.headerFontForTesting, UI.Font.ui(UI.Font.base, .semibold))
        }
    }

    func testProjectSnapshots() {
        let (tree, dir) = makeTree()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                tree.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                tree.refreshRoastHeader()
                tree.wantsLayer = true
                tree.layer?.backgroundColor = ChromeTheme.current(for: tree).panel.cgColor
                ViewSnapshot.write(tree, size: NSSize(width: 260, height: 320), dark: dark, name: "screen-project-\(dark ? "dark" : "light")-roast")
            }
        }
    }
}
