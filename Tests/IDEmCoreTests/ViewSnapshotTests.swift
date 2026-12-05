import XCTest
import AppKit
@testable import IDEmCore

final class ViewSnapshotTests: XCTestCase {
    private final class RedView: NSView {
        override func draw(_ dirtyRect: NSRect) { NSColor.red.setFill(); bounds.fill() }
    }

    @MainActor func testSnapshotRendersNonEmptyPNG() throws {
        _ = NSApplication.shared
        let data = ViewSnapshot.png(RedView(frame: NSRect(x: 0, y: 0, width: 40, height: 40)), size: NSSize(width: 40, height: 40), dark: false)
        XCTAssertGreaterThan(data.count, 100)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: data))
        XCTAssertEqual(rep.pixelsWide, 80)
        let c = try XCTUnwrap(rep.colorAt(x: 40, y: 40)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(c.redComponent, 0.9); XCTAssertLessThan(c.greenComponent, 0.2); XCTAssertLessThan(c.blueComponent, 0.2)
    }

    @MainActor func testWriteIsNoOpWithoutEnv() {
        // IDEM_SNAPSHOT_DIR is unset in normal runs; write must not crash.
        ViewSnapshot.write(RedView(frame: NSRect(x: 0, y: 0, width: 10, height: 10)), size: NSSize(width: 10, height: 10), dark: true, name: "noop")
    }
}
