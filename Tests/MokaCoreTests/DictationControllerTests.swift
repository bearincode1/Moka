import XCTest
import AppKit
@testable import MokaCore

/// A dictation engine the tests drive by hand.
@MainActor final class FakeDictationEngine: DictationEngine {
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private var onEvent: (@MainActor (DictationEvent) -> Void)?
    func start(onEvent: @escaping @MainActor (DictationEvent) -> Void) { startCount += 1; self.onEvent = onEvent }
    func stop() { stopCount += 1 }
    func send(_ event: DictationEvent) { onEvent?(event) }
}

/// The dictation run: where words go, what ends it, and that it never touches text it did not insert.
@MainActor final class DictationControllerTests: XCTestCase {
    private var engine: FakeDictationEngine!
    private var controller: DictationController!
    private var window: NSWindow!
    private var textView: NSTextView!
    private let owner = NSView()

    override func setUp() async throws {
        engine = FakeDictationEngine()
        controller = DictationController(engine: engine, isAvailable: { true })
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        textView.isRichText = false
        window.contentView?.addSubview(textView)
        window.makeFirstResponder(textView)
    }

    override func tearDown() async throws {
        controller.stop()
        window.close()
    }

    /// Puts `text` in the view with the given selection and starts a run on it.
    private func begin(_ text: String, selection: NSRange? = nil, singleLine: Bool = false, started: Bool = true) {
        textView.string = text
        textView.setSelectedRange(selection ?? NSRange(location: (text as NSString).length, length: 0))
        controller.toggle(owner: owner, singleLine: singleLine) { [textView] in textView }
        if started { engine.send(.started) }
    }

    func testPartialsReplaceEachOtherAtTheCursor() {
        begin("Fix bug", selection: NSRange(location: 3, length: 0))
        XCTAssertEqual(controller.state(for: owner), .listening)
        engine.send(.partial("the"))
        XCTAssertEqual(textView.string, "Fix the bug")
        engine.send(.partial("the login"))
        XCTAssertEqual(textView.string, "Fix the login bug")
    }

    func testLeadingSpaceOnlyAfterNonWhitespace() {
        begin("Fix"); engine.send(.partial("it"))
        XCTAssertEqual(textView.string, "Fix it")
        controller.stop()
        begin("Fix "); engine.send(.partial("it"))
        XCTAssertEqual(textView.string, "Fix it")
        controller.stop()
        begin(""); engine.send(.partial("it"))
        XCTAssertEqual(textView.string, "it")
    }

    func testSelectionIsReplaced() {
        begin("Fix old bug", selection: NSRange(location: 4, length: 3))
        engine.send(.partial("new"))
        XCTAssertEqual(textView.string, "Fix new bug")
    }

    func testTextOutsideTheDictatedRangeIsUntouched() {
        begin("before  after", selection: NSRange(location: 7, length: 0))
        for t in ["a", "a longer", "a longer phrase"] { engine.send(.partial(t)) }
        engine.send(.final("a longer phrase, done"))
        XCTAssertEqual(textView.string, "before a longer phrase, done after")
    }

    func testFinalEndsTheRun() {
        begin("")
        engine.send(.final("done"))
        XCTAssertEqual(textView.string, "done")
        XCTAssertEqual(controller.state(for: owner), .idle)
        XCTAssertEqual(engine.stopCount, 0)
    }

    func testToggleAgainStopsAndKeepsText() {
        begin("")
        engine.send(.partial("hello"))
        controller.toggle(owner: owner, singleLine: false) { [textView] in textView }
        XCTAssertEqual(engine.stopCount, 1)
        XCTAssertEqual(engine.startCount, 1)
        XCTAssertEqual(textView.string, "hello")
        XCTAssertEqual(controller.state(for: owner), .idle)
    }

    func testTypingEndsTheRunAndKeepsText() {
        begin("")
        engine.send(.partial("hello"))
        textView.insertText("!", replacementRange: textView.selectedRange())
        XCTAssertEqual(controller.state(for: owner), .idle)
        XCTAssertEqual(engine.stopCount, 1)
        engine.send(.partial("x"))
        XCTAssertEqual(textView.string, "hello!")
    }

    func testMovingTheCursorEndsTheRun() {
        begin("")
        engine.send(.partial("hello"))
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertEqual(controller.state(for: owner), .idle)
        engine.send(.partial("hello there"))
        XCTAssertEqual(textView.string, "hello")
    }

    func testOneRunAtATime() {
        let other = NSView()
        begin("")
        controller.toggle(owner: other, singleLine: false) { [textView] in textView }
        XCTAssertEqual(engine.stopCount, 1)
        XCTAssertEqual(engine.startCount, 2)
        XCTAssertEqual(controller.state(for: owner), .idle)
        XCTAssertEqual(controller.state(for: other), .starting)
    }

    func testSecondClickWhileStartingDoesNotStartTwice() {
        begin("", started: false)
        XCTAssertEqual(controller.state(for: owner), .starting)
        controller.toggle(owner: owner, singleLine: false) { [textView] in textView }
        XCTAssertEqual(engine.startCount, 1)
        XCTAssertEqual(engine.stopCount, 1)
        XCTAssertEqual(controller.state(for: owner), .idle)
    }

    func testLateEventsAfterStopAreIgnored() {
        begin("kept")
        controller.stop()
        engine.send(.partial("ghost"))
        engine.send(.final("ghost"))
        XCTAssertEqual(textView.string, "kept")
        XCTAssertEqual(controller.state(for: owner), .idle)
    }

    func testEmptyPartialLeavesNoStraySpace() {
        begin("Fix")
        engine.send(.partial(""))
        engine.send(.final(""))
        XCTAssertEqual(textView.string, "Fix")
    }

    func testEmptyPartialDoesNotDeleteTheSelection() {
        begin("Fix old bug", selection: NSRange(location: 4, length: 3))
        engine.send(.partial(""))
        XCTAssertEqual(textView.string, "Fix old bug")
    }

    func testFailureKeepsTextAndReportsMessage() {
        begin("")
        engine.send(.partial("hello"))
        engine.send(.failed("No microphone"))
        XCTAssertEqual(textView.string, "hello")
        XCTAssertEqual(controller.state(for: owner), .failed("No microphone"))
        engine.send(.partial("ghost"))
        XCTAssertEqual(textView.string, "hello")
    }

    func testDeniedCallsOnDeniedAndReturnsToIdle() {
        var denied = 0
        controller.onDenied = { denied += 1 }
        begin("", started: false)
        engine.send(.denied)
        XCTAssertEqual(denied, 1)
        XCTAssertEqual(controller.state(for: owner), .idle)
    }

    func testSingleLineTurnsNewlinesIntoSpaces() {
        begin("", singleLine: true)
        engine.send(.partial("one\ntwo"))
        XCTAssertEqual(textView.string, "one two")
    }

    func testResignActiveStopsListeningButNotStarting() {
        begin("", started: false)
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        XCTAssertEqual(controller.state(for: owner), .starting)
        engine.send(.started)
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        XCTAssertEqual(controller.state(for: owner), .idle)
        XCTAssertEqual(engine.stopCount, 1)
    }

    func testStateChangePostsNotification() {
        var posts = 0
        let token = NotificationCenter.default.addObserver(forName: DictationController.stateDidChange, object: controller, queue: nil) { _ in posts += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        begin("")                 // starting, listening
        controller.stop()         // idle
        XCTAssertEqual(posts, 3)
    }

    func testUnavailableControllerDoesNothing() {
        let off = DictationController(engine: engine, isAvailable: { false })
        off.toggle(owner: owner, singleLine: false) { [textView] in textView }
        XCTAssertEqual(engine.startCount, 0)
        XCTAssertEqual(off.state(for: owner), .idle)
    }

    func testSharedControllerIsInertByDefault() {
        XCTAssertFalse(DictationController.shared.isAvailable)
    }

    func testBundleAllowsNeedsAnAppWithBothStrings() {
        let app = URL(fileURLWithPath: "/x/Moka.app")
        let both: [String: Any] = ["NSMicrophoneUsageDescription": "mic", "NSSpeechRecognitionUsageDescription": "speech"]
        XCTAssertTrue(DictationAvailability.bundleAllows(bundleURL: app, info: both))
        XCTAssertFalse(DictationAvailability.bundleAllows(bundleURL: app, info: ["NSMicrophoneUsageDescription": "mic"]))
        XCTAssertFalse(DictationAvailability.bundleAllows(bundleURL: app, info: ["NSSpeechRecognitionUsageDescription": "speech"]))
        XCTAssertFalse(DictationAvailability.bundleAllows(bundleURL: app, info: ["NSMicrophoneUsageDescription": "", "NSSpeechRecognitionUsageDescription": "speech"]))
        XCTAssertFalse(DictationAvailability.bundleAllows(bundleURL: app, info: nil))
        XCTAssertFalse(DictationAvailability.bundleAllows(bundleURL: URL(fileURLWithPath: "/x/Moka"), info: both))
    }

    /// The test runner is not an app with usage strings: nothing here may reach for the microphone.
    func testTheTestRunnerMayNotDictate() {
        XCTAssertFalse(DictationAvailability.bundleAllows(bundleURL: Bundle.main.bundleURL, info: Bundle.main.infoDictionary))
    }

    func testWhitespaceOnlyPartialLeavesNoStraySpace() {
        begin("Fix")
        engine.send(.partial(" "))
        XCTAssertEqual(textView.string, "Fix")
        engine.send(.final(" \n"))
        XCTAssertEqual(textView.string, "Fix")
    }

    /// A view that refuses an edit holds none of the run's words: the next words must not replace typed ones.
    func testARefusedInsertNeverEatsTypedText() {
        final class Gate: NSObject, NSTextViewDelegate {
            var allow = false
            func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool { allow }
        }
        let gate = Gate()
        begin("abcdefghijkl", selection: NSRange(location: 3, length: 0))
        textView.delegate = gate
        engine.send(.partial("hello"))
        XCTAssertEqual(textView.string, "abcdefghijkl")
        gate.allow = true
        engine.send(.partial("hi"))
        XCTAssertEqual(textView.string, "abc hidefghijkl")
    }

}
