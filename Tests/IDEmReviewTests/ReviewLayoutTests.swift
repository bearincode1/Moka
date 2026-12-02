import XCTest
import AppKit
import IDEmCore
@testable import IDEmReview

@MainActor
final class ReviewLayoutTests: XCTestCase {
    /// Docked narrow (left/right tool window): list and details must stack, not overlap.
    func testNarrowDockStacksListAboveDetails() async throws {
        for (w, h, name) in [(500.0, 900.0, "narrow"), (1300.0, 420.0, "wide")] {
            let dir = NSTemporaryDirectory() + "idem-review-\(UUID().uuidString)"
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: w, height: h), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            let view = ReviewToolWindow(worktreePath: dir, settings: AppSettings())
            window.contentView = view
            for _ in 0..<15 { view.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 100_000_000) }
            let split = view.subviews.compactMap { $0 as? NSSplitView }.first!
            let (a, b) = (split.arrangedSubviews[0].frame, split.arrangedSubviews[1].frame)
            XCTAssertFalse(a.intersects(b), "\(name): list \(a) overlaps details \(b)")
            XCTAssertEqual(split.isVertical, w >= 760, name)
            XCTAssertLessThanOrEqual(max(a.maxX, b.maxX), w + 0.5, name)
            if let out = ProcessInfo.processInfo.environment["IDEM_SNAPSHOT_DIR"], let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out + "/review-\(name).png"))
            }
        }
    }
}
