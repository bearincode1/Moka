import XCTest
import AppKit
import MokaCore
@testable import MokaCodeReview

@MainActor
final class PanelLayoutTests: XCTestCase {
    /// Docked narrow (left/right tool window): list and details must stack, not overlap.
    func testNarrowDockStacksListAboveDetails() async throws {
        for (w, h, name) in [(500.0, 900.0, "narrow"), (1300.0, 420.0, "wide")] {
            let dir = NSTemporaryDirectory() + "moka-review-\(UUID().uuidString)"
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            let view = CodeReviewPanel(worktreePath: dir, projectID: "project", settings: AppSettings(),
                                       storeDirectory: URL(fileURLWithPath: dir + "/store"))
            window.contentView = view
            for _ in 0..<15 { view.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 100_000_000) }
            let split = try XCTUnwrap(view.subviews.compactMap { $0 as? PaneSplitView }.first)
            let (a, b) = (try XCTUnwrap(split.first).frame, try XCTUnwrap(split.second).frame)
            XCTAssertFalse(a.intersects(b), "\(name): list \(a) overlaps details \(b)")
            XCTAssertEqual(split.sideBySide, w >= 760, name)
            XCTAssertLessThanOrEqual(max(a.maxX, b.maxX), w + 0.5, name)
            if let out = ProcessInfo.processInfo.environment["MOKA_SNAPSHOT_DIR"],
               let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: out + "/review-\(name).png"))
            }
            view.cancelReview()
        }
    }
}
