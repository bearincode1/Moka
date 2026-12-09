import XCTest
import AppKit
@testable import MokaCore

/// Sketches for the owner: sheets that are hand-built today, rebuilt from FormPanel's shared fields. Snapshots only.
@MainActor
final class SheetSketchSnapshots: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MOKA_SNAPSHOT_DIR"] != nil,
                          "writes pictures for review and checks nothing: set MOKA_SNAPSHOT_DIR to run it")
    }

    func testNewTaskAsFormPanel() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let f = FormPanel(title: "New Task", message: "Saved to this project's Local board.", fields: [
                    .text("Title", placeholder: "Task title"),
                    .longText("Description", height: 110),
                    .choice("Status", items: ["Beans", "Brewing", "Tasting", "Served"]),
                    .choice("Priority", items: ["None", "Low", "Medium", "High"]),
                    .text("Assignee", placeholder: "Unassigned"),
                    .text("Sprint", placeholder: "No sprint"),
                ], confirm: "Create Task", width: 520)
                f.refreshRoast()
                ViewSnapshot.write(f.snapshotView, size: f.snapshotView.fittingSize, dark: dark, name: "sketch-newtask-formpanel-\(dark ? "dark" : "light")")
            }
        }
    }
}
