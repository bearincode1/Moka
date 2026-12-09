import XCTest
import AppKit
import MokaCore
@testable import MokaEditor

/// The Git Blame column in the gutter: width, hit areas, clicks and the right-click menu hook.
@MainActor
final class GutterAnnotationTests: XCTestCase {
    private var windows: [NSWindow] = []

    override func tearDown() async throws {
        windows.forEach { $0.close() }
        windows = []
    }

    private func makeEditor(text: String) -> CodeEditorView {
        let e = CodeEditorView(language: .php, settings: AppSettings())
        e.text = text
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = e
        e.layoutSubtreeIfNeeded()
        windows.append(win)
        return e
    }

    /// A mouse event at `x` (gutter coordinates) on the first line.
    private func event(_ type: NSEvent.EventType, in gutter: NSView, x: CGFloat) -> NSEvent {
        let p = gutter.convert(NSPoint(x: x, y: 5), to: nil)
        return NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: 0,
                                  windowNumber: gutter.window!.windowNumber, context: nil,
                                  eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    func testColumnWidensGutterAndKeepsBreakpointArea() {
        let e = makeEditor(text: "a\nb\nc\n")
        let before = e.gutter.ruleThickness
        XCTAssertEqual(e.gutter.region(atX: 2), .breakpoint)
        e.gutterAnnotations = [0: GutterAnnotation(text: "18.11.25 Yusifli", tooltip: "t", group: "abc")]
        XCTAssertGreaterThan(e.gutter.annotationWidth, 0)
        XCTAssertEqual(e.gutter.ruleThickness, before + e.gutter.annotationWidth, accuracy: 0.5)
        XCTAssertEqual(e.gutter.region(atX: 2), .annotation)
        XCTAssertEqual(e.gutter.region(atX: e.gutter.annotationWidth + 2), .breakpoint)
        XCTAssertEqual(e.gutter.region(atX: e.gutter.ruleThickness - 4), .fold)
        e.gutterAnnotations = nil
        XCTAssertEqual(e.gutter.annotationWidth, 0)
        XCTAssertEqual(e.gutter.ruleThickness, before, accuracy: 0.5)
    }

    func testRightClickAsksProviderWithLineAndRegion() {
        let e = makeEditor(text: "a\nb\n")
        e.gutterAnnotations = [0: GutterAnnotation(text: "x", tooltip: "", group: "g")]
        var got: (Int, Bool)?
        e.gutterMenuProvider = { line, onAnn in got = (line, onAnn); return NSMenu() }
        _ = e.gutter.menu(for: event(.rightMouseDown, in: e.gutter, x: 2))
        XCTAssertEqual(got?.0, 0)
        XCTAssertEqual(got?.1, true)
        _ = e.gutter.menu(for: event(.rightMouseDown, in: e.gutter, x: e.gutter.annotationWidth + 20))
        XCTAssertEqual(got?.1, false)
    }

    func testClickOnAnnotationOpensCommitNotBreakpoint() {
        let e = makeEditor(text: "a\nb\n")
        e.gutterAnnotations = [0: GutterAnnotation(text: "x", tooltip: "", group: "g")]
        var clicked: Int?
        e.onGutterAnnotationClicked = { clicked = $0 }
        e.gutter.mouseDown(with: event(.leftMouseDown, in: e.gutter, x: 2))
        XCTAssertEqual(clicked, 0)
        XCTAssertTrue(e.breakpointLines.isEmpty)
    }

    func testClickInBreakpointAreaStillTogglesBreakpointWithColumnOn() {
        let e = makeEditor(text: "a\nb\n")
        e.gutterAnnotations = [0: GutterAnnotation(text: "x", tooltip: "", group: "g")]
        var clicked: Int?
        e.onGutterAnnotationClicked = { clicked = $0 }
        e.gutter.mouseDown(with: event(.leftMouseDown, in: e.gutter, x: e.gutter.annotationWidth + 4))
        XCTAssertNil(clicked)
        XCTAssertEqual(e.breakpointLines, [0])
    }
}
