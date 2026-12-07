import XCTest
import AppKit
@testable import MokaCore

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

    private func withSnapshotDir(_ value: String?, _ body: () throws -> Void) rethrows {
        let old = getenv("IDEM_SNAPSHOT_DIR").map { String(cString: $0) }
        if let value { setenv("IDEM_SNAPSHOT_DIR", value, 1) } else { unsetenv("IDEM_SNAPSHOT_DIR") }
        defer { if let old { setenv("IDEM_SNAPSHOT_DIR", old, 1) } else { unsetenv("IDEM_SNAPSHOT_DIR") } }
        try body()
    }

    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("idem-snap-\(UUID().uuidString)")
    }

    @MainActor func testWriteIsNoOpWithoutEnv() throws {
        let dir = tempDir()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        withSnapshotDir(nil) {
            ViewSnapshot.write(RedView(frame: NSRect(x: 0, y: 0, width: 10, height: 10)), size: NSSize(width: 10, height: 10), dark: true, name: "noop")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
    }

    @MainActor func testWriteSavesPNGWhenEnvIsSet() throws {
        let dir = tempDir()   // not created: write must create it
        defer { try? FileManager.default.removeItem(at: dir) }
        withSnapshotDir(dir.path) {
            ViewSnapshot.write(RedView(frame: NSRect(x: 0, y: 0, width: 20, height: 20)), size: NSSize(width: 20, height: 20), dark: false, name: "red")
        }
        let data = try Data(contentsOf: dir.appendingPathComponent("red.png"))
        XCTAssertGreaterThan(data.count, 100)
    }
}
