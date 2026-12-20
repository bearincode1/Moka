import XCTest
import AppKit
import MokaCore
@testable import MokaApp

@MainActor
final class ScreensRoastTests: XCTestCase {

    private func makeTree() -> (FileTreeView, String) {
        let dir = NSTemporaryDirectory() + "roast-tree-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir + "/Sources", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir + "/Package.swift", contents: Data())
        FileManager.default.createFile(atPath: dir + "/README.md", contents: Data())
        let tree = FileTreeView(frame: NSRect(x: 0, y: 0, width: 260, height: 320))
        tree.setRoot(path: dir, title: "main", excluded: [], expanded: [])
        return (tree, dir)
    }

    /// The tree's root line is a quiet Instrument Sans 12 caption in every theme (the panel header names the project).
    func testProjectRootLineIsQuietInEveryTheme() {
        let (tree, dir) = makeTree()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        RoastTestTheme.registerRepoFonts()
        for roast in [true, false] {
            RoastTestTheme.with(dark: true, roast: roast) {
                tree.refreshRoastHeader()
                XCTAssertEqual(tree.headerFontForTesting.familyName, "Instrument Sans")
                XCTAssertEqual(tree.headerFontForTesting.pointSize, 12)
            }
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
