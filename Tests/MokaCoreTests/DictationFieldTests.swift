import XCTest
import AppKit
import SwiftUI
@testable import MokaCore

/// The mic button and the form kit's boxes that host it.
@MainActor final class DictationFieldTests: XCTestCase {
    private var engine: FakeDictationEngine!
    private var controller: DictationController!
    private var window: NSWindow!
    private var savedShared: DictationController!

    override func setUp() async throws {
        engine = FakeDictationEngine()
        controller = DictationController(engine: engine, isAvailable: { true })
        savedShared = DictationController.shared
        DictationController.shared = controller
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
    }

    override func tearDown() async throws {
        controller.stop()
        DictationController.shared = savedShared
        window.close()
    }

    private func descendants<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        view.subviews.flatMap { (($0 as? T).map { [$0] } ?? []) + descendants(type, in: $0) }
    }

    private func show(_ view: NSView) {
        view.frame = NSRect(x: 0, y: 0, width: 300, height: view.fittingSize.height)
        window.contentView?.addSubview(view)
        view.layoutSubtreeIfNeeded()
    }

    private func box(dictation: Bool = true) -> FieldTextBox {
        let b = FieldTextBox(placeholder: "Task title")
        if dictation { b.enableDictation(controller: controller) }
        show(b)
        return b
    }

    private func area() -> FieldTextArea {
        let a = FieldTextArea(editable: true, mono: false, height: 120)
        a.enableDictation(controller: controller)
        show(a)
        return a
    }

    // MARK: Hosting

    func testBoxHasNoButtonByDefault() {
        XCTAssertNil(box(dictation: false).dictationButton)
        XCTAssertNil(FieldTextArea(editable: true, mono: false, height: 80).dictationButton)
    }

    func testEnableAddsAButtonAndInsetsTheText() {
        let b = box()
        XCTAssertNotNil(b.dictationButton)
        XCTAssertEqual(b.trailingPadding, 6 + 22 + 4)
        XCTAssertEqual(DictationButton.side, 22)
    }

    func testEnableDoesNothingWhenUnavailable() {
        let off = DictationController(engine: engine, isAvailable: { false })
        let b = FieldTextBox(placeholder: "x")
        b.enableDictation(controller: off)
        XCTAssertNil(b.dictationButton)
        let a = FieldTextArea(editable: true, mono: false, height: 80)
        a.enableDictation(controller: off)
        XCTAssertNil(a.dictationButton)
    }

    func testSecureBoxNeverGetsAButton() {
        let b = FieldTextBox(placeholder: "Token", secure: true)
        b.enableDictation(controller: controller)
        XCTAssertNil(b.dictationButton)
    }

    // MARK: Dictating

    func testClickDictatesIntoTheField() {
        let b = box()
        b.dictationButton?.click()
        engine.send(.started)
        engine.send(.partial("hello"))
        XCTAssertEqual(b.field.stringValue, "hello")
    }

    func testClickKeepsWhatWasTypedAndAddsAfterIt() {
        let b = box()
        b.field.stringValue = "Fix"
        b.dictationButton?.click()
        engine.send(.started)
        engine.send(.partial("login"))
        XCTAssertEqual(b.field.stringValue, "Fix login")
    }

    func testClickWhileEditingDictatesAtTheCursor() {
        let b = box()
        b.field.stringValue = "Fix bug"
        window.makeFirstResponder(b.field)
        (b.field.currentEditor() as? NSTextView)?.setSelectedRange(NSRange(location: 3, length: 0))
        b.dictationButton?.click()
        engine.send(.started)
        engine.send(.partial("the"))
        XCTAssertEqual(b.field.stringValue, "Fix the bug")
    }

    func testNewlinesBecomeSpacesInTheSingleLineBox() {
        let b = box()
        b.dictationButton?.click()
        engine.send(.started)
        engine.send(.partial("one\ntwo"))
        XCTAssertEqual(b.field.stringValue, "one two")
    }

    func testAreaClickDictatesIntoTheTextView() {
        let a = area()
        a.dictationButton?.click()
        engine.send(.started)
        engine.send(.partial("hello\nthere"))
        XCTAssertEqual(a.textView.string, "hello\nthere")
    }

    func testClickDoesNotStealFocus() {
        let b = box()
        b.dictationButton?.click()
        XCTAssertNotNil(b.field.currentEditor())
        XCTAssertTrue(window.firstResponder === b.field.currentEditor())
        XCTAssertFalse(b.dictationButton!.acceptsFirstResponder)
        let a = area()
        a.dictationButton?.click()
        XCTAssertTrue(window.firstResponder === a.textView)
    }

    func testLeavingTheFieldStopsTheRun() {
        let b = box()
        let other = FieldTextBox(placeholder: "Other")
        show(other)
        b.dictationButton?.click()
        engine.send(.started)
        engine.send(.partial("hello"))
        window.makeFirstResponder(other.field)
        XCTAssertEqual(engine.stopCount, 1)
        engine.send(.partial("hello ghost"))
        XCTAssertEqual(b.field.stringValue, "hello")
        XCTAssertEqual(other.field.stringValue, "")
    }

    // MARK: Button state

    func testLabelsFollowState() {
        let button = box().dictationButton!
        XCTAssertEqual(button.toolTip, "Dictate")
        XCTAssertEqual(button.accessibilityLabel(), "Dictate")
        XCTAssertEqual(button.accessibilityRole(), .button)
        button.click()
        XCTAssertEqual(button.toolTip, "Stop dictation")
        engine.send(.started)
        XCTAssertEqual(button.toolTip, "Stop dictation")
        XCTAssertEqual(button.accessibilityLabel(), "Stop dictation")
        button.click()
        XCTAssertEqual(button.toolTip, "Dictate")
    }

    func testFailureShowsMessageAsTooltipAndGoesIdle() {
        let b = box()
        let button = b.dictationButton!
        button.click()
        engine.send(.started)
        engine.send(.partial("hello"))
        engine.send(.failed("No microphone"))
        XCTAssertEqual(button.toolTip, "No microphone")
        XCTAssertEqual(button.accessibilityLabel(), "Dictate")
        XCTAssertFalse(button.isPulsing)
        XCTAssertEqual(b.field.stringValue, "hello")
    }

    func testPulsesWhileListeningUnlessReduceMotion() {
        let button = box().dictationButton!
        XCTAssertFalse(button.isPulsing)
        button.click()
        engine.send(.started)
        XCTAssertTrue(button.isPulsing)
        button.click()
        XCTAssertFalse(button.isPulsing)

        let calm = DictationButton(controller: controller, reduceMotion: { true })
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 40))
        window.contentView?.addSubview(view)
        window.contentView?.addSubview(calm)
        calm.editor = { view }
        calm.click()
        engine.send(.started)
        XCTAssertEqual(controller.state(for: calm), .listening)
        XCTAssertFalse(calm.isPulsing)
    }

    func testLeavingTheWindowStopsTheRun() {
        let b = box()
        b.dictationButton?.click()
        engine.send(.started)
        b.removeFromSuperview()
        XCTAssertEqual(engine.stopCount, 1)
    }

    // MARK: SwiftUI

    private final class Model { var text = "" }

    private func host<V: View>(_ view: V) -> NSHostingView<V> {
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 160)
        window.contentView?.addSubview(host)
        for _ in 0..<4 { RunLoop.current.run(until: Date().addingTimeInterval(0.02)); host.layoutSubtreeIfNeeded() }
        return host
    }

    func testFieldTextBindingReceivesDictatedText() throws {
        let model = Model()
        let binding = Binding(get: { model.text }, set: { model.text = $0 })
        let h = host(FieldText("Task title", text: binding, dictation: true))
        let b = try XCTUnwrap(descendants(FieldTextBox.self, in: h).first)
        try XCTUnwrap(b.dictationButton).click()
        engine.send(.started)
        engine.send(.partial("hello"))
        XCTAssertEqual(model.text, "hello")
    }

    func testFieldLongTextBindingReceivesDictatedText() throws {
        let model = Model()
        let binding = Binding(get: { model.text }, set: { model.text = $0 })
        let h = host(FieldLongText(text: binding, label: "Description", dictation: true))
        let a = try XCTUnwrap(descendants(FieldTextArea.self, in: h).first)
        try XCTUnwrap(a.dictationButton).click()
        engine.send(.started)
        engine.send(.partial("hello"))
        XCTAssertEqual(model.text, "hello")
    }

    func testRepresentablesDefaultToNoButton() throws {
        let model = Model()
        let binding = Binding(get: { model.text }, set: { model.text = $0 })
        let h = host(VStack { FieldText("Task title", text: binding); FieldLongText(text: binding, label: "Description") })
        XCTAssertNil(try XCTUnwrap(descendants(FieldTextBox.self, in: h).first).dictationButton)
        XCTAssertNil(try XCTUnwrap(descendants(FieldTextArea.self, in: h).first).dictationButton)
    }
}
