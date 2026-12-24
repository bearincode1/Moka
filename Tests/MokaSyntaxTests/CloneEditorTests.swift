import XCTest
import AppKit
import MokaCore
@testable import MokaEditor
@testable import MokaSyntax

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

    /// Replace All in the find bar leaves the focus there, and ⌘Z has to take it back from there.
    func testTheFindBarUndoesInTheFile() throws {
        let p = CodeEditorView(language: .swift, settings: AppSettings())
        p.text = "let a = 1\n"
        let clone = CodeEditorView(cloneOf: p)
        for e in [p, clone] {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            defer { w.close() }
            w.contentView = e
            e.performFindReplace()
            let bar = try XCTUnwrap(e.editorTextView.enclosingScrollView?.findBarView)
            XCTAssertNotNil(bar.undoManager)
            XCTAssertTrue(bar.undoManager === e.editorTextView.undoManager)
            XCTAssertTrue(bar.undoManager === p.editorTextView.undoManager)
            w.contentView = nil
        }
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

    /// A second view colours its text from the start, not only once something is typed in it.
    func testASecondViewIsHighlightedWithoutAnEdit() throws {
        let p = CodeEditorView(language: .swift, settings: AppSettings())
        p.text = "import AppKit\n\npublic enum UI {\n    static let size = 11\n}\n"
        let c = CodeEditorView(cloneOf: p)
        c.frame = NSRect(x: 0, y: 0, width: 500, height: 300)
        c.layoutSubtreeIfNeeded()
        c.refreshVisibleHighlight()
        func ink(_ e: CodeEditorView) -> NSColor? {
            e.editorTextView.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: 0, effectiveRange: nil) as? NSColor
        }
        p.refreshVisibleHighlight()
        XCTAssertNotNil(ink(p))
        XCTAssertEqual(ink(c), ink(p))
    }

    /// A restored tab gets its caret before the editor has a size: the line must not end up cut at the top edge.
    func testACaretSetBeforeTheEditorHasASizeIsShownWhole() {
        for line in [0, 200] {
            let e = CodeEditorView(language: .swift, settings: AppSettings())
            e.text = (0..<400).map { "let a\($0) = 1" }.joined(separator: "\n")
            e.revealOffset(e.lineTable.offset(line: line, character: 0))
            e.frame = NSRect(x: 0, y: 0, width: 500, height: 300)
            e.layoutSubtreeIfNeeded()
            let visible = e.editorTextView.visibleRect
            if line == 0 { XCTAssertEqual(visible.minY, 0) }
            let caret = e.editorTextView.layoutManager!.boundingRect(forGlyphRange: NSRange(location: e.selectedRange.location, length: 1), in: e.editorTextView.textContainer!)
            if line > 0 { XCTAssertEqual(caret.midY + e.editorTextView.textContainerOrigin.y, visible.midY, accuracy: 2, "in the middle") }
        }
    }

    /// The first view of the file may be in a tab that is not showing: no change of theme reaches it there.
    func testASecondViewTakesTheNewThemeWhileTheFirstIsOutOfSight() {
        let first = CodeEditorView(language: .swift, settings: AppSettings())
        first.text = "value {}\n"
        let second = CodeEditorView(cloneOf: first)
        let other = EditorTheme.current(for: NSAppearance(named: first.theme.isDark ? .aqua : .darkAqua)!)
        XCTAssertNotEqual(other.foreground, first.theme.foreground)
        second.applyTheme(other)
        XCTAssertEqual(second.textView.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, other.foreground)
    }

    /// A large file's fold regions are worked out in the background after a pause, and match what a fresh editor finds.
    func testLargeFilesFindTheirRegionsAgainAfterAnEdit() async throws {
        let e = CodeEditorView(language: .php, settings: AppSettings())
        let unit = "function f() {\n    if (1) {\n        return 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';\n    }\n}\n"
        e.text = "<?php\n" + String(repeating: unit, count: 4_000)
        XCTAssertGreaterThan((e.text as NSString).length, CodeEditorView.backgroundRegionsLength)
        let before = e.foldRegions().count
        e.textView.setSelectedRange(NSRange(location: 6, length: 0))
        e.textView.insertText("function first() {\n    return 2;\n}\n", replacementRange: NSRange(location: 6, length: 0))
        let waited = ContinuousClock.now
        while e.foldRegions().count != before + 1, ContinuousClock.now - waited < .seconds(10) { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(e.foldRegions().count, before + 1)
        let fresh = CodeEditorView(language: .php, settings: AppSettings())
        fresh.text = e.text
        XCTAssertEqual(e.foldRegions().map(\.start), fresh.foldRegions().map(\.start))
    }
}
