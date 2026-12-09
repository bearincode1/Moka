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

    private func present(_ task: TaskRecord? = nil, onSave: @escaping @MainActor (TaskRecord) -> Void = { _ in }) -> (TaskEditorSheet, NSWindow) {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        let sheet = TaskEditorSheet(task: task) { onSave($0) }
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

    // MARK: Dictation

    /// The sheet with dictation on, driven by a fake engine. `body` gets the engine, the form and what was saved.
    private func withDictation(_ body: (FakeTaskDictationEngine, NSView, () -> [TaskRecord]) -> Void) {
        let engine = FakeTaskDictationEngine()
        let saved = DictationController.shared
        DictationController.shared = DictationController(engine: engine, isAvailable: { true })
        defer { DictationController.shared.stop(); DictationController.shared = saved }
        RoastTestTheme.with(dark: true, roast: true) {
            var records: [TaskRecord] = []
            let (sheet, win) = present(onSave: { records.append($0) })
            defer { if win.attachedSheet != nil { win.endSheet(sheet.panelForTesting) }; win.close() }
            body(engine, sheet.hostForTesting!, { records })
        }
    }

    private func box(_ placeholder: String, in host: NSView) -> FieldTextBox? {
        descendants(FieldTextBox.self, in: host).first { ($0.field.placeholderAttributedString?.string ?? $0.field.placeholderString) == placeholder }
    }

    private func press(_ title: String, in host: NSView) {
        // Let SwiftUI catch up with the binding first: Create Task is disabled until it has seen a title.
        for _ in 0..<4 { RunLoop.current.run(until: Date().addingTimeInterval(0.02)); host.layoutSubtreeIfNeeded() }
        descendants(RoastButton.self, in: host).first { $0.title == title }?.performClick(nil)
        for _ in 0..<4 { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    }

    func testTitleAndDescriptionHaveTheMic() {
        withDictation { _, host, _ in
            XCTAssertNotNil(box("Task title", in: host)?.dictationButton)
            XCTAssertNotNil(descendants(FieldTextArea.self, in: host).first?.dictationButton)
        }
    }

    func testAssigneeAndSprintHaveNoMic() {
        withDictation { _, host, _ in
            XCTAssertNotNil(box("Unassigned", in: host))
            XCTAssertNil(box("Unassigned", in: host)?.dictationButton)
            XCTAssertNotNil(box("No sprint", in: host))
            XCTAssertNil(box("No sprint", in: host)?.dictationButton)
        }
    }

    func testNoMicWhereDictationIsUnavailable() {
        RoastTestTheme.with(dark: true, roast: true) {
            let (sheet, win) = present()
            defer { win.endSheet(sheet.panelForTesting); win.close() }
            XCTAssertTrue(descendants(DictationButton.self, in: sheet.hostForTesting!).isEmpty)
        }
    }

    func testCreateTaskStopsDictationAndSavesWhatIsShown() {
        withDictation { engine, host, saved in
            let title = box("Task title", in: host)!
            title.dictationButton?.click()
            engine.send(.started)
            engine.send(.partial("Fix login"))
            press("Create Task", in: host)
            XCTAssertEqual(engine.stopCount, 1)
            XCTAssertEqual(saved().map(\.title), ["Fix login"])
            engine.send(.partial("ghost"))
            XCTAssertEqual(title.field.stringValue, "Fix login")
        }
    }

    func testCancelStopsDictation() {
        withDictation { engine, host, saved in
            box("Task title", in: host)?.dictationButton?.click()
            engine.send(.started)
            press("Cancel", in: host)
            XCTAssertEqual(engine.stopCount, 1)
            XCTAssertTrue(saved().isEmpty)
        }
    }

    func testDictationNeverSaves() {
        withDictation { engine, host, saved in
            box("Task title", in: host)?.dictationButton?.click()
            engine.send(.started)
            engine.send(.partial("Fix login"))
            engine.send(.final("Fix login now"))
            for _ in 0..<4 { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
            XCTAssertTrue(saved().isEmpty)
            XCTAssertEqual(box("Task title", in: host)?.field.stringValue, "Fix login now")
        }
    }
}

/// A dictation engine the tests drive by hand.
@MainActor private final class FakeTaskDictationEngine: DictationEngine {
    private(set) var stopCount = 0
    private var onEvent: (@MainActor (DictationEvent) -> Void)?
    func start(onEvent: @escaping @MainActor (DictationEvent) -> Void) { self.onEvent = onEvent }
    func stop() { stopCount += 1 }
    func send(_ event: DictationEvent) { onEvent?(event) }
}
