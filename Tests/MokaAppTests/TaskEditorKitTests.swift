import XCTest
import AppKit
@testable import MokaApp
@testable import MokaCore
import MokaTasks

/// The task sheet is built from the shared form kit: the same boxes, pop-ups and heading as every other sheet. Images
/// dropped on it wait in the draft as thumbnails until Save; Cancel throws them away.
@MainActor final class TaskEditorKitTests: XCTestCase {
    private func descendants<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        view.subviews.flatMap { ($0 as? T).map { [$0] } ?? [] + descendants(type, in: $0) }
    }

    private func present(_ task: TaskRecord? = nil,
                         onSave: @escaping @MainActor (TaskRecord) async throws -> Void = { _ in }) -> (TaskEditorSheet, NSWindow) {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        let sheet = TaskEditorSheet(task: task, onSave: onSave)
        sheet.present(in: win)
        settle(sheet)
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

    // MARK: Images

    func testDroppedImagesBecomeThumbnailsAndSaveWithTheTask() throws {
        var saved: [TaskRecord] = []
        try RoastTestTheme.with(dark: true, roast: true) {
            let (sheet, win) = present(onSave: { saved.append($0) })
            defer { dismiss(sheet, in: win) }
            try type("Ship it", into: titleField(in: sheet))
            let file = try write(png(.systemRed), named: "shot.png")
            try dropZone(in: sheet).drop([file])
            settle(sheet)

            XCTAssertEqual(sheet.imageDraft.images.map(\.filename), ["shot.png"])
            XCTAssertEqual(sheet.imageDraft.images.first?.data, try Data(contentsOf: file))
            XCTAssertNotNil(try removeButton("shot.png", in: sheet), "the thumbnail offers a way out")

            try button("Create Task", in: sheet).performClick(nil)
            settle(sheet)
            XCTAssertEqual(saved.count, 1)
            XCTAssertEqual(saved.first?.images.map(\.filename), ["shot.png"])
            XCTAssertEqual(saved.first?.images.first?.data, try Data(contentsOf: file))
        }
    }

    func testACorruptFileAndAnOversizedOneAreRefusedInline() throws {
        var saved: [TaskRecord] = []
        try RoastTestTheme.with(dark: true, roast: true) {
            let (sheet, win) = present(onSave: { saved.append($0) })
            defer { dismiss(sheet, in: win) }
            try type("Ship it", into: titleField(in: sheet))
            let corrupt = try write(Data("this is not an image".utf8), named: "notes.txt")
            let huge = try write(oversizedPNG(), named: "huge.png")

            try dropZone(in: sheet).drop([corrupt])
            settle(sheet)
            XCTAssertTrue(sheet.imageDraft.images.isEmpty)
            XCTAssertEqual(sheet.imageDraft.message?.contains("notes.txt"), true)

            try dropZone(in: sheet).drop([huge])
            settle(sheet)
            XCTAssertTrue(sheet.imageDraft.images.isEmpty)
            XCTAssertEqual(sheet.imageDraft.message?.contains("huge.png does not fit"), true)

            try button("Create Task", in: sheet).performClick(nil)
            settle(sheet)
            XCTAssertEqual(saved.first?.images, [], "a refused drop adds nothing to the task")
        }
    }

    func testRemovingAThumbnailKeepsItOutOfTheSavedTask() throws {
        var saved: [TaskRecord] = []
        try RoastTestTheme.with(dark: true, roast: true) {
            let (sheet, win) = present(onSave: { saved.append($0) })
            defer { dismiss(sheet, in: win) }
            try type("Ship it", into: titleField(in: sheet))
            try dropZone(in: sheet).drop([try write(png(.systemRed), named: "shot.png"),
                                          try write(png(.systemBlue), named: "second.png")])
            settle(sheet)
            XCTAssertEqual(sheet.imageDraft.images.map(\.filename), ["shot.png", "second.png"])

            try removeButton("second.png", in: sheet).performClick(nil)
            settle(sheet)
            XCTAssertEqual(sheet.imageDraft.images.map(\.filename), ["shot.png"])
            XCTAssertFalse(dialogButtons(in: try XCTUnwrap(sheet.hostForTesting))
                .contains { $0.accessibilityLabel() == "Remove second.png" }, "its thumbnail is gone")

            try button("Create Task", in: sheet).performClick(nil)
            settle(sheet)
            XCTAssertEqual(saved.first?.images.map(\.filename), ["shot.png"])
        }
    }

    func testEditingATaskKeepsItsImagesAndDropsTheRemovedOne() throws {
        var saved: [TaskRecord] = []
        try RoastTestTheme.with(dark: true, roast: true) {
            var task = TaskRecord(title: "Ship it")
            task.images = [TaskImage(filename: "kept.png", data: png(.systemRed)),
                           TaskImage(filename: "dropped.png", data: png(.systemBlue))]
            let (sheet, win) = present(task, onSave: { saved.append($0) })
            defer { dismiss(sheet, in: win) }
            XCTAssertEqual(sheet.imageDraft.images.map(\.filename), ["kept.png", "dropped.png"], "the task's images open with it")

            try removeButton("dropped.png", in: sheet).performClick(nil)
            settle(sheet)
            try button("Save Changes", in: sheet).performClick(nil)
            settle(sheet)
            XCTAssertEqual(saved.first?.images.map(\.filename), ["kept.png"])
        }
    }

    func testSaveWaitsForImportsThatAreStillBeingRead() throws {
        var saved: [TaskRecord] = []
        try RoastTestTheme.with(dark: true, roast: true) {
            let (sheet, win) = present(onSave: { saved.append($0) })
            defer { dismiss(sheet, in: win) }
            try type("Ship it", into: titleField(in: sheet))
            settle(sheet)
            let save = try button("Create Task", in: sheet)
            XCTAssertTrue(save.isEnabled)

            sheet.imageDraft.beginImport()
            settle(sheet)
            XCTAssertFalse(save.isEnabled, "an import in flight holds Save back")
            save.performClick(nil)
            settle(sheet)
            XCTAssertTrue(saved.isEmpty)

            sheet.imageDraft.endImport()
            settle(sheet)
            XCTAssertTrue(save.isEnabled)
        }
    }

    func testCancelDiscardsTheDroppedImages() throws {
        var saved: [TaskRecord] = []
        try RoastTestTheme.with(dark: true, roast: true) {
            let (sheet, win) = present(onSave: { saved.append($0) })
            defer { dismiss(sheet, in: win) }
            try type("Ship it", into: titleField(in: sheet))
            try dropZone(in: sheet).drop([try write(png(.systemRed), named: "shot.png")])
            settle(sheet)
            XCTAssertEqual(sheet.imageDraft.images.count, 1)

            try button("Cancel", in: sheet).performClick(nil)
            settle(sheet)
            XCTAssertTrue(saved.isEmpty, "Cancel saves nothing")
            XCTAssertNil(sheet.panelForTesting.sheetParent)
        }
    }

    /// A drag from Finder carries file URLs on the pasteboard; the drop zone hands those to the draft.
    func testTheDropZoneReadsFileURLsFromADrag() throws {
        let file = try write(png(.systemRed), named: "shot.png")
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("moka-task-drop-\(UUID())"))
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([file as NSURL]))
        XCTAssertEqual(TaskImageDropView.fileURLs(in: pasteboard), [file])
    }

    func testTheDropZoneSitsUnderDescriptionAndCoversTheForm() throws {
        try RoastTestTheme.with(dark: true, roast: true) {
            let (sheet, win) = present()
            defer { dismiss(sheet, in: win) }
            let host = try XCTUnwrap(sheet.hostForTesting)
            let zone = try dropZone(in: sheet)
            let description = try XCTUnwrap(descendants(FieldTextArea.self, in: host).first)
            let zoneRect = zone.convert(zone.bounds, to: nil)   // window space, where y grows upwards
            XCTAssertGreaterThan(zoneRect.width, 300, "the zone spans the form, so a drop anywhere on it lands")
            XCTAssertGreaterThan(zoneRect.height, 20)
            XCTAssertLessThanOrEqual(zoneRect.maxY, description.convert(description.bounds, to: nil).minY + 1,
                                     "the zone sits under Description")
        }
    }

    // MARK: Helpers

    private func settle(_ sheet: TaskEditorSheet, _ times: Int = 6) {
        for _ in 0..<times { RunLoop.current.run(until: Date().addingTimeInterval(0.05)); sheet.hostForTesting?.layoutSubtreeIfNeeded() }
    }

    private func dismiss(_ sheet: TaskEditorSheet, in window: NSWindow) {
        if sheet.panelForTesting.sheetParent != nil { window.endSheet(sheet.panelForTesting) }
        window.close()
    }

    private func dropZone(in sheet: TaskEditorSheet) throws -> TaskImageDropView {
        try XCTUnwrap(descendants(TaskImageDropView.self, in: try XCTUnwrap(sheet.hostForTesting)).first)
    }

    private func titleField(in sheet: TaskEditorSheet) throws -> NSTextField {
        try XCTUnwrap(descendants(FieldTextBox.self, in: try XCTUnwrap(sheet.hostForTesting))
            .map(\.field).first { ($0.placeholderAttributedString?.string ?? $0.placeholderString) == "Task title" })
    }

    private func type(_ text: String, into field: NSTextField) {
        field.stringValue = text
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
    }

    private func button(_ title: String, in sheet: TaskEditorSheet) throws -> NSButton {
        try XCTUnwrap(dialogButtons(in: try XCTUnwrap(sheet.hostForTesting)).first { $0.title == title })
    }

    private func removeButton(_ filename: String, in sheet: TaskEditorSheet) throws -> NSButton {
        try XCTUnwrap(dialogButtons(in: try XCTUnwrap(sheet.hostForTesting))
            .first { $0.accessibilityLabel() == "Remove \(filename)" })
    }

    private func write(_ data: Data, named name: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("moka-task-editor-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func png(_ colour: NSColor) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        colour.setFill()
        NSRect(x: 0, y: 0, width: 8, height: 8).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }

    /// A real PNG over the per-task budget: noise compresses badly, so 1600×1600 is enough.
    private func oversizedPNG() -> Data {
        let side = 1600
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let pixels = rep.bitmapData!
        for index in stride(from: 0, to: side * side * 4, by: 4) {
            pixels[index] = .random(in: 0...255)
            pixels[index + 1] = .random(in: 0...255)
            pixels[index + 2] = .random(in: 0...255)
            pixels[index + 3] = 255
        }
        let data = rep.representation(using: .png, properties: [:])!
        precondition(data.count > TaskImage.budgetBytes)
        return data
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
