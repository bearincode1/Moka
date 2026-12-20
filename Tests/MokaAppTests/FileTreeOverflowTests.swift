import XCTest
import AppKit
import MokaCore
@testable import MokaApp

/// Long names in the Project tree stay on one line and in full; a narrow panel scrolls sideways to show them.
@MainActor
final class FileTreeOverflowTests: XCTestCase {
    func testLongNamesStayOneLineAndScrollSidewaysWhenNarrow() throws {
        let dir = NSTemporaryDirectory() + "overflow-tree-\(UUID().uuidString)"
        let long = "2026-12-05-roast-themes-redesign-design-with-a-really-long-name.md"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        FileManager.default.createFile(atPath: dir + "/" + long, contents: Data())
        FileManager.default.createFile(atPath: dir + "/a.md", contents: Data())

        _ = NSApplication.shared
        let tree = FileTreeView(frame: NSRect(x: 0, y: 0, width: 180, height: 320))
        let window = NSWindow(contentRect: tree.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = tree
        tree.setRoot(path: dir, title: "main", excluded: [], expanded: [])
        let outline = tree.outlineForTesting
        let clip = try XCTUnwrap(outline.enclosingScrollView?.contentView)
        XCTAssertEqual(outline.enclosingScrollView?.hasHorizontalScroller, true)

        for width in [180, 900, 180] {
            window.setContentSize(NSSize(width: width, height: 320))
            tree.layoutSubtreeIfNeeded()
            outline.layoutSubtreeIfNeeded()
            let row = try XCTUnwrap((0..<outline.numberOfRows).first { (outline.item(atRow: $0) as? FileNode)?.name == long })
            let cell = try XCTUnwrap(outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView)
            cell.layoutSubtreeIfNeeded()
            let label = try XCTUnwrap(cell.textField)
            XCTAssertEqual(outline.rect(ofRow: row).height, 30, accuracy: 0.5, "Folio rows are 30 pt")
            XCTAssertGreaterThanOrEqual(label.frame.width + 0.5, label.intrinsicContentSize.width, "name shown in full at \(width)")
            if width == 180 {
                XCTAssertGreaterThan(outline.frame.width, clip.bounds.width, "long name scrolls sideways")
            } else {
                XCTAssertEqual(outline.frame.width, clip.bounds.width, accuracy: 1, "fills the panel when everything fits")
            }
        }
    }
}
