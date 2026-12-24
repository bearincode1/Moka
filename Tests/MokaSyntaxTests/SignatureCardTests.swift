import XCTest
import AppKit
import MokaCore
@testable import MokaEditor

/// The card with the parameters of the call being written.
@MainActor
final class SignatureCardTests: XCTestCase {
    private final class Server: CodeEditorDelegate {
        var asked: [Int] = []
        var help: SignatureHelp?
        /// Answers in the order the test takes them, instead of at once.
        var waiting: [() -> Void]?
        func editorTextDidChange(_ editor: CodeEditorView) {}
        func editor(_ editor: CodeEditorView, signatureHelpAt offset: Int, completion: @escaping (SignatureHelp?) -> Void) {
            asked.append(offset)
            let help = help
            if waiting != nil { waiting?.append { completion(help) } } else { completion(help) }
        }
    }
    private let server = Server()
    private var window: NSWindow!
    private let total = SignatureHelp(signatures: [.init(label: "(int $tax, string $currency)",
                                                         parameters: [NSRange(location: 1, length: 8), NSRange(location: 11, length: 16)], activeParameter: 0)])

    private func editor(_ text: String) -> CodeEditorView {
        let e = CodeEditorView(language: .php, settings: AppSettings())
        window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = e
        e.delegate = server
        e.text = text
        window.layoutIfNeeded()
        e.selectedRange = NSRange(location: (text as NSString).length, length: 0)
        window.makeFirstResponder(e.textView)
        server.help = total
        return e
    }
    override func tearDown() async throws { await MainActor.run { window?.close() } }
    private func settle() async throws { try await Task.sleep(nanoseconds: 250_000_000) }
    private func type(_ s: String, in e: CodeEditorView) { e.textView.insertText(s, replacementRange: NSRange(location: NSNotFound, length: 0)) }

    func testOpensWithTheParenthesisAndFollowsTheCall() async throws {
        let e = editor("<?php\n$a->total")
        type("(", in: e)
        try await settle()
        XCTAssertTrue(e.signature.isVisible)
        XCTAssertEqual(server.asked.last, 16, "inside the pair the editor closed")
        XCTAssertEqual(e.signature.boldForTesting, ["int $tax"])

        server.help?.signatures[0].activeParameter = 1
        type("1", in: e); type(",", in: e)
        try await settle()
        XCTAssertEqual(e.signature.boldForTesting, ["string $currency"])

        server.help = nil
        e.selectedRange = NSRange(location: 0, length: 0)
        try await settle()
        XCTAssertFalse(e.signature.isVisible, "the caret left the call")
    }

    func testOrdinaryTypingAsksNothing() async throws {
        let e = editor("<?php\n")
        for c in ["$", "a", " ", "=", ";", "\n"] { type(c, in: e) }
        try await settle()
        XCTAssertEqual(server.asked, [])
    }

    func testEscapeClosesItAndItStaysClosed() async throws {
        let e = editor("<?php\n$a->total")
        type("(", in: e)
        try await settle()
        let esc = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                 context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        XCTAssertTrue(e.signature.handleKey(esc))
        XCTAssertFalse(e.signature.isVisible)
        type("1", in: e)
        try await settle()
        XCTAssertFalse(e.signature.isVisible)
        XCTAssertFalse(e.signature.handleKey(esc), "closed, the key is the editor's")
        e.signature.request(explicit: true)
        try await settle()
        XCTAssertTrue(e.signature.isVisible, "asked for by name it comes back")
    }

    func testLeavingTheEditorClosesIt() async throws {
        let e = editor("<?php\n$a->total")
        window.makeFirstResponder(e.textView)
        type("(", in: e)
        try await settle()
        XCTAssertTrue(e.signature.isVisible)
        window.makeFirstResponder(nil)
        XCTAssertFalse(e.signature.isVisible)
    }

    /// Another tab takes its place, or the file closes: the text view goes without giving up the focus first.
    func testTheCardGoesWithItsEditor() async throws {
        let e = editor("<?php\n$a->total")
        type("(", in: e)
        try await settle()
        XCTAssertTrue(e.signature.isVisible)
        window.contentView = NSView()
        XCTAssertFalse(e.signature.isVisible)
        XCTAssertEqual(window.childWindows ?? [], [])
    }

    /// Typed on while the server was answering: that answer was for where the caret was.
    func testAnAnswerThatComesAfterTheCaretHasLeft() async throws {
        let e = editor("<?php\n$a->total")
        server.waiting = []
        type("(", in: e)
        try await settle()
        XCTAssertEqual(server.asked.count, 1)
        type(")", in: e)
        server.help = nil
        try await settle()
        while let next = server.waiting?.first { server.waiting?.removeFirst(); next() }
        XCTAssertFalse(e.signature.isVisible)
        XCTAssertEqual(server.asked.count, 2)
    }

    func testTextThatChangesWithoutTheFocusOpensNothing() async throws {
        let e = editor("<?php\n$a->total(")
        window.makeFirstResponder(nil)
        e.replaceText(in: NSRange(location: 6, length: 2), with: "$invoice")
        try await settle()
        XCTAssertEqual(server.asked, [])
    }

    func testOverloadsAndCallsWithoutParameters() {
        let many = SignatureHelp(signatures: (0..<8).map { .init(label: "f\($0)(a)", parameters: [NSRange(location: 3, length: 1)], activeParameter: 0) }, active: 6)
        let text = SignatureController.render(many, theme: EditorTheme.current(for: NSAppearance(named: .aqua)!)).string
        XCTAssertEqual(text.components(separatedBy: "\n"), ["f6(a)", "f0(a)", "f1(a)", "f2(a)", "f3(a)", "3 more"], "the one in use first")
        let none = SignatureHelp(signatures: [.init(label: "()")])
        XCTAssertEqual(SignatureController.render(none, theme: EditorTheme.current(for: NSAppearance(named: .aqua)!)).string, "No parameters")
    }

    func testFindsWhereTheCallStarts() {
        func start(_ s: String) -> Int? {
            let caret = (s as NSString).range(of: "|").location
            return SignatureController.callStart(in: s.replacingOccurrences(of: "|", with: "") as NSString, at: caret)
        }
        XCTAssertEqual(start("foo(|"), 3)
        XCTAssertEqual(start("foo(bar(1, 2), [3, 4], |"), 3)
        XCTAssertEqual(start("foo(\"a) b\", ')', |"), 3)
        XCTAssertNil(start("foo(1); $b|"))
        XCTAssertNil(start("|"))
    }

    func testSnapshot() async throws {
        guard ProcessInfo.processInfo.environment["MOKA_SNAPSHOT_DIR"] != nil else { return }
        for dark in [false, true] {
            let e = editor("<?php\n$a->total")
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            e.viewDidChangeEffectiveAppearance()
            server.help?.signatures.append(.init(label: "(Order $order, ?Coupon $coupon = null, bool $dryRun = false)", parameters: [NSRange(location: 1, length: 12)]))
            server.help?.signatures[0].activeParameter = 1
            type("(", in: e)
            try await settle()
            let card = try XCTUnwrap(e.signature.viewForTesting)
            ViewSnapshot.write(card, size: card.frame.size, dark: dark, name: "signature-\(dark ? "dark" : "light")")
            window.close()
        }
    }
}
