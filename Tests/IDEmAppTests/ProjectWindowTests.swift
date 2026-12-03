import XCTest
import AppKit
@testable import IDEmApp
import IDEmCore

@MainActor
final class ProjectWindowTests: XCTestCase {
    /// Opening a project must survive the window setup. The review banner and the inline review cards both run there,
    /// and both used to read the active worktree before it existed.
    func testOpeningAProjectBuildsTheWindow() {
        let root = NSTemporaryDirectory() + "idem-window-" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        let record = ProjectRecord(name: "scratch", rootPath: root)
        defer {
            try? FileManager.default.removeItem(atPath: root)
            let state = AppEnvironment.shared.store.baseURL
                .appendingPathComponent("projects/\(record.id.uuidString).json")
            try? FileManager.default.removeItem(at: state)
        }
        let controller = ProjectWindowController(project: record)
        XCTAssertNotNil(controller.window)
        controller.close()
    }
}
