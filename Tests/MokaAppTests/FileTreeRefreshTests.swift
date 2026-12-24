import XCTest
import AppKit
@testable import MokaApp
@testable import MokaCore

/// What disk events and git status do to the project tree: only what changed, and never the user's selection.
@MainActor final class FileTreeRefreshTests: XCTestCase {
    private var dir = ""
    private var tree: FileTreeView!
    private var window: NSWindow!
    private var outline: NSOutlineView { find(NSOutlineView.self, in: tree)! }

    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        (view as? T) ?? view.subviews.lazy.compactMap { self.find(type, in: $0) }.first
    }

    override func setUp() async throws {
        dir = canonicalPath(NSTemporaryDirectory() + "tree-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: dir + "/src/deep", withIntermediateDirectories: true)
        for f in ["src/a.php", "src/b.php", "src/deep/c.php", "z.md"] { try write(f) }
        tree = FileTreeView(frame: NSRect(x: 0, y: 0, width: 300, height: 600))
        window = NSWindow(contentRect: tree.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = tree
        tree.setRoot(path: dir, title: "t", excluded: [], expanded: [dir + "/src", dir + "/src/deep"])
        tree.layoutSubtreeIfNeeded()
    }

    override func tearDown() async throws {
        window.close()
        try? FileManager.default.removeItem(atPath: dir)
    }

    private func write(_ rel: String, _ text: String = "x") throws {
        try text.write(toFile: dir + "/" + rel, atomically: true, encoding: .utf8)
    }

    private var names: [String] {
        (0..<outline.numberOfRows).compactMap { (outline.item(atRow: $0) as? FileNode)?.name }
    }

    private func label(_ name: String) throws -> NSTextField {
        let row = try XCTUnwrap(names.firstIndex(of: name))
        return try XCTUnwrap((outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView)?.textField)
    }

    /// The row's ink, resolved: dynamic colours are never equal to each other.
    private func ink(_ name: String) throws -> NSColor? {
        let label = try label(name)
        var color: NSColor?
        label.effectiveAppearance.performAsCurrentDrawingAppearance { color = label.textColor?.usingColorSpace(.sRGB) }
        return color
    }

    func testANewFileKeepsTheSelectionAndWhatIsExpanded() throws {
        XCTAssertEqual(names, ["src", "deep", "c.php", "a.php", "b.php", "z.md"])
        tree.reveal(path: dir + "/src/b.php")
        try write("src/aa.php")
        tree.refresh(changedPaths: [dir + "/src/aa.php"])
        XCTAssertEqual(names, ["src", "deep", "c.php", "a.php", "aa.php", "b.php", "z.md"])
        XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? FileNode)?.name, "b.php")

        try FileManager.default.removeItem(atPath: dir + "/src/aa.php")
        tree.refresh(changedPaths: [dir + "/src/aa.php"])
        XCTAssertEqual(names, ["src", "deep", "c.php", "a.php", "b.php", "z.md"])
        XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? FileNode)?.name, "b.php")
    }

    func testAFileWrittenInPlaceLeavesTheRowsAlone() throws {
        let node = try XCTUnwrap(tree.loadedNode(path: dir + "/src"))
        try write("src/a.php", "changed")
        XCTAssertFalse(node.childrenChanged(touched: [dir + "/src/a.php"], excluded: [], root: dir))

        // The same name, now a folder.
        try FileManager.default.removeItem(atPath: dir + "/src/a.php")
        try FileManager.default.createDirectory(atPath: dir + "/src/a.php", withIntermediateDirectories: true)
        XCTAssertTrue(node.childrenChanged(touched: [dir + "/src/a.php"], excluded: [], root: dir))
        tree.refresh(changedPaths: [dir + "/src/a.php"])
        XCTAssertEqual(tree.loadedNode(path: dir + "/src/a.php")?.isDirectory, true)
    }

    func testGitMarkersColourTheirRowsAndClear() throws {
        let plain = try ink("a.php")
        tree.gitStatuses = [dir + "/src/a.php": "M"]
        XCTAssertNotEqual(try ink("a.php"), plain)
        XCTAssertEqual(try ink("b.php"), plain)
        tree.gitStatuses = [dir + "/src/b.php": "M"]
        XCTAssertEqual(try ink("a.php"), plain)
        XCTAssertNotEqual(try ink("b.php"), plain)
    }

    /// Another folder in the place of one: nothing names what is in it.
    func testAFolderThatWasSwapped() throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: dir + "/new/deep", withIntermediateDirectories: true)
        for f in ["new/a.php", "new/n.php", "new/deep/d.php"] { try write(f) }
        try fm.moveItem(atPath: dir + "/src", toPath: dir + "/old")
        try fm.moveItem(atPath: dir + "/new", toPath: dir + "/src")
        try fm.removeItem(atPath: dir + "/old")
        let folders = ["src", "old", "new"].map { dir + "/" + $0 }
        tree.refresh(changedPaths: folders, whole: Set(folders))
        XCTAssertEqual(names, ["src", "deep", "d.php", "a.php", "n.php", "z.md"])
    }
}
