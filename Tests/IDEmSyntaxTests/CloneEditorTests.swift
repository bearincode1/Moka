import XCTest
import AppKit
import IDEmCore
@testable import IDEmEditor
@testable import IDEmSyntax

@MainActor
final class CloneEditorTests: XCTestCase {
    final class Counter: CodeEditorDelegate {
        var changes: [ObjectIdentifier] = []
        func editorTextDidChange(_ editor: CodeEditorView) { changes.append(ObjectIdentifier(editor)) }
    }

    func make() -> (CodeEditorView, CodeEditorView, Counter) {
        let p = CodeEditorView(language: .php, settings: AppSettings())
        p.text = "<?php\nfunction a() {\n  return 1;\n}\n"
        let c = CodeEditorView(cloneOf: p)
        let d = Counter()
        p.delegate = d; c.delegate = d
        return (p, c, d)
    }

    func testCloneSharesTextAndTokensMatchFreshLex() {
        let (p, c, d) = make()
        XCTAssertTrue(c.isClone); XCTAssertFalse(p.isClone)
        XCTAssertTrue(c.primaryEditor === p)
        XCTAssertEqual(c.text, p.text)
        p.textView.insertText("// hi\n", replacementRange: NSRange(location: 6, length: 0))
        XCTAssertEqual(c.text, p.text)
        XCTAssertEqual(d.changes, [ObjectIdentifier(p)])
        c.textView.insertText("$x = 'a';\n", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(c.text, p.text)
        XCTAssertEqual(d.changes, [ObjectIdentifier(p), ObjectIdentifier(c)])
        let fresh = SyntaxHighlighter(language: .php)
        let ns = c.text as NSString
        fresh.reset(text: ns)
        let full = NSRange(location: 0, length: ns.length)
        XCTAssertEqual(c.highlighter.tokens(in: full), fresh.tokens(in: full))
        XCTAssertEqual(p.highlighter.tokens(in: full), fresh.tokens(in: full))
        XCTAssertEqual(c.lineTable.starts, p.lineTable.starts)
        XCTAssertTrue(c.textView.layoutManager !== p.textView.layoutManager)
        XCTAssertTrue(c.textView.textStorage === p.textView.textStorage)
    }

    func testUndoSharedAndDetach() {
        let (p, c, _) = make()
        // Text views only get an undo manager from a window (or delegate).
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        w.contentView = p
        let orig = p.text
        c.textView.insertText("zz", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(p.text, "zz" + orig)
        XCTAssertTrue(c.textView.undoManager === p.textView.undoManager)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05)) // close the event undo group
        p.textView.undoManager?.undo()
        XCTAssertEqual(c.text, orig)
        let st = p.textView.textStorage!
        let before = st.layoutManagers.count
        c.detach()
        XCTAssertEqual(st.layoutManagers.count, before - 1)
        p.textView.insertText("q", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(p.text.hasPrefix("q"))
    }

    func testPrimaryTextReplaceResetsClone() {
        let (p, c, _) = make()
        p.text = "<?php\n$a = 1;\n"
        XCTAssertEqual(c.text, p.text)
        XCTAssertEqual(c.lineTable.starts, p.lineTable.starts)
        c.text = "<?php\n"
        XCTAssertEqual(p.text, "<?php\n")
        XCTAssertEqual(c.lineTable.lineCount, 2)
    }
}
