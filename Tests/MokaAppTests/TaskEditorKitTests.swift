import XCTest
import AppKit
@testable import MokaApp
@testable import MokaCore
import MokaTasks

/// The task sheet is built from the shared form kit: the same boxes, pop-ups and heading as every other sheet.
@MainActor final class TaskEditorKitTests: XCTestCase {
    private func descendants<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        view.subviews.flatMap { ($0 as? T).map { [$0] } ?? [] + descendants(type, in: $0) }
    }

    private func present(_ task: TaskRecord? = nil) -> (TaskEditorSheet, NSWindow) {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        let sheet = TaskEditorSheet(task: task) { _ in }
        sheet.present(in: win)
        for _ in 0..<6 { RunLoop.current.run(until: Date().addingTimeInterval(0.05)); sheet.hostForTesting?.layoutSubtreeIfNeeded() }
        return (sheet, win)
    }

    func testUsesTheSharedFields() {
        RoastTestTheme.with(dark: true, roast: true) {
            let (sheet, win) = present()
            defer { win.endSheet(sheet.panelForTesting); win.close() }
            let host = sheet.hostForTesting!
            XCTAssertEqual(descendants(FieldTextBox.self, in: host).map { $0.field.placeholderAttributedString?.string ?? $0.field.placeholderString ?? "" }.sorted(),
                           ["No sprint", "Task title", "Unassigned"])
            XCTAssertEqual(descendants(FieldPopUpButton.self, in: host).count, 2)
            XCTAssertEqual(descendants(FieldTextArea.self, in: host).count, 1)
            XCTAssertTrue(descendants(FlatPopUpButton.self, in: host).isEmpty)
        }
    }

    func testFieldsShowTheTaskAndSitInTwoColumns() {
        RoastTestTheme.with(dark: true, roast: true) {
            var task = TaskRecord(title: "Ship it")
            task.assignee = "Ana"
            let (sheet, win) = present(task)
            defer { win.endSheet(sheet.panelForTesting); win.close() }
            let host = sheet.hostForTesting!
            let boxes = descendants(FieldTextBox.self, in: host)
            XCTAssertTrue(boxes.contains { $0.field.stringValue == "Ship it" })
            XCTAssertTrue(boxes.contains { $0.field.stringValue == "Ana" })
            let pops = descendants(FieldPopUpButton.self, in: host).map { $0.convert($0.bounds, to: nil) }
            XCTAssertEqual(pops[0].minY, pops[1].minY, accuracy: 1, "Status and Priority share a row")
            XCTAssertNotEqual(pops[0].minX, pops[1].minX, accuracy: 20)
        }
    }
}
