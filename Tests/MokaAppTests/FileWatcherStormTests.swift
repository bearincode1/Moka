import XCTest
import AppKit
import MokaCore
@testable import MokaApp

@MainActor
final class FileWatcherStormTests: XCTestCase {
    func testBuildOutputAndExcludedFoldersAreIgnored() {
        let root = "/p", ex: Set<String> = ["vendor", "var/cache"]
        XCTAssertTrue(ProjectWindowController.isIgnoredChange("/p/.build/index-build/x/y.o", root: root, excluded: ex))
        XCTAssertTrue(ProjectWindowController.isIgnoredChange("/p/.swiftpm/a", root: root, excluded: ex))
        XCTAssertTrue(ProjectWindowController.isIgnoredChange("/p/vendor/lib/a.php", root: root, excluded: ex))
        XCTAssertTrue(ProjectWindowController.isIgnoredChange("/p/var/cache/prod/x", root: root, excluded: ex))
        XCTAssertFalse(ProjectWindowController.isIgnoredChange("/p/src/a.swift", root: root, excluded: ex))
        XCTAssertFalse(ProjectWindowController.isIgnoredChange("/p/vendorish/a.php", root: root, excluded: ex))
        XCTAssertFalse(ProjectWindowController.isIgnoredChange("/elsewhere/.build/a", root: root, excluded: ex))
    }

    func testDeepEventDoesNotLoadUnexpandedFolders() throws {
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("idem-storm-\(UUID().uuidString)")
        let deep = (dir as NSString).appendingPathComponent("a/b/c/d")
        try FileManager.default.createDirectory(atPath: deep, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let tree = FileTreeView(frame: .zero)
        tree.setRoot(path: canonicalPath(dir), title: "t", excluded: [], expanded: [])
        let root = canonicalPath(dir)
        XCTAssertNil(tree.loadedNode(path: root + "/a/b"), "precondition: b not loaded")
        tree.refresh(changedPaths: [root + "/a/b/c/d/file.txt"])
        XCTAssertNil(tree.loadedNode(path: root + "/a/b"), "a refresh must not load unexpanded folders")
    }
}
