import XCTest
import AppKit
import MokaCore
@testable import MokaEditor

/// Keys typed in an editor with Vim keys. `|` marks the caret, before and after.
@MainActor final class VimTests: XCTestCase {
    private var window: NSWindow!
    private var actions: [String] = []

    private func editor(_ text: String, _ language: Language = .php) -> CodeEditorView {
        var s = AppSettings(); s.vimKeys = true
        let e = CodeEditorView(language: language, settings: s)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = e
        let at = (text as NSString).range(of: "|")
        e.text = text.replacingOccurrences(of: "|", with: "")
        window.contentView?.layoutSubtreeIfNeeded()
        window.makeFirstResponder(e.textView)
        e.selectedRange = NSRange(location: at.location == NSNotFound ? 0 : at.location, length: 0)
        e.vim!.perform = { [weak self] in self?.actions.append(NSStringFromSelector($0)); return true }
        return e
    }
    private func shown(_ e: CodeEditorView) -> String {
        (e.text as NSString).replacingCharacters(in: NSRange(location: e.vim!.mode == .insert ? e.selectedRange.location : e.vim!.head, length: 0), with: "|")
    }
    private func check(_ cases: [(String, String, String)], line: UInt = #line) {
        for (before, keys, after) in cases {
            let e = editor(before)
            e.vim!.feed(keys)
            XCTAssertEqual(shown(e), after, "“\(keys)” on “\(before)”", line: line)
        }
    }

    func testMotions() {
        check([
            ("|one two", "l", "o|ne two"), ("o|ne two", "h", "|one two"), ("|ab\ncd", "5l", "a|b\ncd"), ("a|b\ncd", "j", "ab\nc|d"),
            ("abc|d\ne\nfghi", "jj", "abcd\ne\nfgh|i"), ("|a\nb\nc", "2j", "a\nb\n|c"), ("|abc", "$", "ab|c"), ("ab|c\nabcdef", "$j", "abc\nabcde|f"),
            ("    a|b", "0", "|    ab"), ("    a|b", "^", "    |ab"), ("|one, two", "w", "one|, two"), ("|one, two", "W", "one, |two"),
            ("|one\n\ntwo", "w", "one\n|\ntwo"), ("one t|wo", "b", "one |two"), ("one |two", "b", "|one two"), ("|one two", "e", "on|e two"),
            ("on|e two", "e", "one tw|o"), ("one tw|o", "ge", "on|e two"), ("|a b c d", "3w", "a b c |d"), ("|a\nb\n  c", "G", "a\nb\n  |c"),
            ("a\nb\n|c", "gg", "|a\nb\nc"), ("|a\nb\nc", "2G", "a\n|b\nc"), ("|foo(bar)", "fb", "foo(|bar)"), ("|foo(bar)", "tb", "foo|(bar)"),
            ("|a,b,c", "f,;", "a,b|,c"), ("|a,b,c", "f,;,", "a|,b,c"), ("a,b,|c", "F,", "a,b|,c"), ("|f(a[1])", "%", "f(a[1]|)"), ("f(a[1]|)", "%", "f|(a[1])"),
            ("|a\nb\n\nc", "}", "a\nb\n|\nc"), ("a\nb\n\n|c", "{", "a\nb\n|\nc"), ("|a\n  b", "<CR>", "a\n  |b"), ("|año ñu", "w", "año |ñu"),
        ])
    }

    func testDeleting() {
        check([
            ("|abc", "x", "|bc"), ("ab|c", "x", "a|b"), ("|abcd", "2x", "|cd"), ("ab|c", "X", "a|c"), ("|one two three", "dw", "|two three"),
            ("one |two\nthree", "dw", "one| \nthree"), ("|one two three", "2dw", "|three"), ("|one two three", "d2w", "|three"), ("a |b c", "D", "a| "),
            ("a\n|b\nc", "dd", "a\n|c"), ("a\n|b", "dd", "|a"), ("|a\nb\nc", "2dd", "|c"), ("|a\nb\nc", "dj", "|c"), ("a\nb\n|c", "dk", "|a"),
            ("a\n|b\nc", "dG", "|a"), ("f(|a, b)", "di(", "f(|)"), ("f(|a, b)", "da(", "|f"), ("f(|a, b)", "dib", "f(|)"), ("x = '|abc';", "di'", "x = '|';"),
            ("|x = 'abc';", "di'", "x = '|';"), ("{\n    |a\n}", "di{", "{\n|}"), ("one |two three", "diw", "one | three"), ("one |two three", "daw", "one |three"),
            ("|foo(bar)", "dt(", "|(bar)"), ("|foo(bar)", "df(", "|bar)"), ("<b>|hi</b>", "dit", "<b>|</b>"), ("|a\nb\n\nc", "dap", "|c"), ("|", "x", "|"), ("|a\n\nb", "jdd", "a\n|b"),
        ])
    }

    func testChangingAndInserting() {
        check([
            ("|one two", "cwuno<Esc>", "un|o two"), ("|one two", "ciwuno<Esc>", "un|o two"), ("|a b", "cwx<Esc>", "|x b"), ("    |one\nb", "ccx<Esc>", "    |x\nb"),
            ("on|e", "Cx<Esc>", "on|x"), ("|bc", "ia<Esc>", "|abc"), ("a|b", "ac<Esc>", "ab|c"), ("    a|b", "Ix<Esc>", "    |xab"), ("|ab", "Ac<Esc>", "ab|c"),
            ("    |a\nb", "ox<Esc>", "    a\n    |x\nb"), ("    |a", "Ox<Esc>", "    |x\n    a"), ("|abc", "sx<Esc>", "|xbc"), ("|b", "3ia<Esc>", "aa|ab"),
            ("|abc", "rx", "|xbc"), ("|abc", "3rx", "xx|x"), ("|abc", "~~", "AB|c"), ("|one Two", "g~iw", "|ONE Two"), ("|one two", "gUU", "|ONE TWO"),
            ("|a\n    b\nc", "J", "a| b\nc"), ("|a = 7;", "<C-a>", "a = |8;"), ("|a = 7;", "10<C-x>", "a = -|3;"), ("|a\nb", ">>", "    |a\nb"), ("    |a\nb", "<<", "|a\nb"),
            ("|a\nb\nc", ">j", "    |a\n    b\nc"), ("|a();", "gcc", "|// a();"), ("|foo bar", "ihello <C-w>x<Esc>", "|xfoo bar"),
        ])
    }

    func testYankAndPut() {
        check([
            ("|a\nb", "yyp", "a\n|a\nb"), ("a\n|b", "yyP", "a\n|b\nb"), ("a\n|b", "yyp", "a\nb\n|b"), ("|one two", "yww\"0P", "one one| two"), ("|ab", "xp", "b|a"),
            ("|a\nb", "yy2p", "a\n|a\na\nb"), ("|one two", "yiwwviwp", "one on|e"), ("|a b", "\"qyiww\"qp", "a b|a"), ("|a b c", "yiwwdiw\"0P", "a |a c"), ("|ab cd", "yiw$p", "ab cda|b"),
        ])
    }

    func testVisual() {
        check([
            ("|one two", "ved", "| two"), ("|a\nb\nc", "Vjd", "|c"), ("one |two", "vbd", "|wo"), ("|abc", "vlyP", "|ababc".replacingOccurrences(of: "|ab", with: "a|b")),
            ("|one", "veU", "|ONE"), ("|a\nb\nc", "Vj>", "|    a\n    b\nc".replacingOccurrences(of: "|    ", with: "    |")), ("f(|a, b)", "vi(cx<Esc>", "f(|x)"),
            ("|one two", "viw<Esc>", "on|e two"), ("|one two", "vw<Esc>gvd", "|wo"), ("|abcd", "vlohd".replacingOccurrences(of: "oh", with: "ol"), "a|cd"),
        ])
        let e = editor("|one two")
        e.vim!.feed("ve")
        XCTAssertEqual(e.selectedRange, NSRange(location: 0, length: 3)); XCTAssertEqual(e.vim!.status, "VISUAL")
        e.vim!.feed("V")
        XCTAssertEqual(e.selectedRange, NSRange(location: 0, length: 7)); XCTAssertEqual(e.vim!.status, "V-LINE")
    }

    func testRepeating() {
        check([
            ("|a b c d", "dw..", "|d"), ("|a b c", "cwx<Esc>w.", "x |x c"), ("|a\nb\nc", "A;<Esc>j.j.", "a;\nb;\nc|;"), ("|abcdef", "x3.", "|ef"),
            ("|a\nb", "ox<Esc>.", "a\nx\n|x\nb"), ("|abc abc", "vlx.", "| abc".replacingOccurrences(of: "| ", with: "|")), ("|a\nb\nc\nd", "qqA;<Esc>jq2@q", "a;\nb;\nc;\n|d"),
        ])
    }

    func testSearching() {
        check([
            ("|a foo b foo", "/foo<CR>", "a |foo b foo"), ("|a foo b foo", "/foo<CR>n", "a foo b |foo"), ("|a foo b foo", "/foo<CR>nn", "a |foo b foo"),
            ("|a foo b foo", "/foo<CR>nN", "a |foo b foo"), ("|foo a foob foo", "*", "foo a foob |foo"), ("foo a |foo", "#", "|foo a foo"), ("|a foo", "d/foo<CR>", "|foo"),
            ("a foo |b", "?foo<CR>", "a |foo b"), ("|a Foo", "/foo<CR>", "a |Foo"), ("|foo Foo", "/Foo<CR>", "foo |Foo"), ("|a.b axb", "/a\\.b<CR>", "|a.b axb"),
        ])
    }

    func testCommandLine() {
        check([
            ("|a a\na a", ":s/a/b/<CR>", "|b a\na a"), ("|a a\na a", ":s/a/b/g<CR>", "|b b\na a"), ("|a a\na a", ":%s/a/b/g<CR>", "b b\n|b b"),
            ("|foo(1)", ":s/\\(\\w\\+\\)(\\(\\d\\))/\\2:\\1&/<CR>", "|1:foofoo(1)"), ("|a/b", ":s#/#$1#<CR>", "|a$1b"), ("|a\nb\nc", ":3<CR>", "a\nb\n|c"),
            ("|a\nb\nc", ":2d<CR>", "a\n|c"), ("|a\nb\nc", "Vj:s/$/;/<CR>", "a;\n|b;\nc"), ("|a\nb\nc", ":.,$s/^/- /<CR>", "- a\n- b\n|- c"), ("|foobar foo", ":s/\\<foo\\>/x/<CR>", "|foobar x"),
        ])
        actions = []
        let e = editor("|a")
        e.vim!.feed(":w<CR>:wq<CR>:q<CR>gtgd<C-o>")
        XCTAssertEqual(actions, ["saveDocument:", "saveDocument:", "closeTab:", "closeTab:", "nextTab:", "goToDefinition:", "navigateBack:"])
        e.vim!.feed(":nonsense<CR>")
        XCTAssertEqual(e.vim!.message, "Not a command here: nonsense")
        XCTAssertEqual(e.text, "a")
    }

    func testMarksAndJumps() {
        check([("|a\nb\nc", "majjd'a", "|"), ("a|bc\nd", "majx`a", "a|bc\n"), ("|a\nb\nc", "G''", "|a\nb\nc"), ("a|bc", "ma0ix<Esc>`a", "xa|bc")])
    }

    func testUndoTakesAWholeInsertBack() {
        let e = editor("|one two")
        for k in ["cwuno<Esc>", "wx"] { e.vim!.feed(k); RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertEqual(e.text, "uno wo")
        e.vim!.feed("u"); XCTAssertEqual(e.text, "uno two")
        e.vim!.feed("u"); XCTAssertEqual(e.text, "one two"); XCTAssertEqual(e.vim!.mode, .normal); XCTAssertEqual(e.selectedRange.length, 0)
        e.vim!.feed("<C-r>"); XCTAssertEqual(e.text, "uno two")
    }

    // MARK: Through the window

    private func press(_ e: CodeEditorView, _ key: String, code: UInt16 = 0, _ m: NSEvent.ModifierFlags = []) {
        e.textView.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: m, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                  characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!)
    }

    func testRealKeysAndTypingWithPairs() {
        let e = editor("|x")
        press(e, "i"); XCTAssertEqual(e.vim!.status, "INSERT")
        e.textView.insertText("f", replacementRange: NSRange(location: NSNotFound, length: 0))
        e.textView.insertText("(", replacementRange: NSRange(location: NSNotFound, length: 0))
        press(e, "\u{1B}", code: 53)
        XCTAssertEqual(e.vim!.status, "NORMAL"); XCTAssertEqual(e.text, "f(x")
        press(e, "d"); XCTAssertEqual(e.vim!.status, "NORMAL  d")
        press(e, "d"); XCTAssertEqual(e.text, "")
    }

    func testTheLineForCommandsTakesAndGivesBackTheKeys() throws {
        let e = editor("|a\nb\nc")
        press(e, "V"); press(e, "j"); press(e, ":")
        let line = try XCTUnwrap(e.vimLine)
        XCTAssertFalse(line.isHidden); XCTAssertEqual(line.sign.stringValue, ":"); XCTAssertEqual(line.field.stringValue, "'<,'>")
        XCTAssertTrue(line.field.currentEditor() != nil && window.firstResponder === line.field.currentEditor())
        line.field.currentEditor()?.insertText("s/$/;/")
        line.field.currentEditor()?.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(e.text, "a;\nb;\nc"); XCTAssertTrue(window.firstResponder === e.textView); XCTAssertEqual(line.sign.stringValue, "2 replaced")
        press(e, "/")
        XCTAssertEqual(line.sign.stringValue, "/"); XCTAssertEqual(line.field.stringValue, "")
        line.field.currentEditor()?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertTrue(line.isHidden); XCTAssertTrue(window.firstResponder === e.textView); XCTAssertEqual(e.vim!.pending, [])
        press(e, "x"); XCTAssertEqual(e.text, "a;\n;\nc")
    }

    func testControlKeysOfVimAndOfTheMenu() {
        let e = editor("|a = 1;")
        func control(_ key: String, _ code: UInt16) -> Bool {
            e.textView.performKeyEquivalent(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .control, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!)
        }
        XCTAssertTrue(control("a", 0)); XCTAssertEqual(e.text, "a = 2;")
        XCTAssertFalse(control("t", 17), "not one of Vim's here")
        press(e, "i")
        XCTAssertFalse(control("d", 2), "only a command outside insert mode")
    }

    func testASelectionMadeWithTheMouseIsVisual() {
        let e = editor("|one two")
        e.textView.setSelectedRange(NSRange(location: 4, length: 3))
        XCTAssertEqual(e.vim!.mode, .visual)
        e.vim!.feed("d"); XCTAssertEqual(e.text, "one ")
        e.reveal(TextRange(start: TextPosition(line: 0, character: 0), end: TextPosition(line: 0, character: 3)), select: true)
        XCTAssertEqual(e.vim!.mode, .normal, "shown by Moka, not chosen")
    }

    func testTurnedOffItTypes() {
        let e = editor("|a")
        var s = e.settings; s.vimKeys = false
        e.apply(settings: s)
        XCTAssertNil(e.vim)
        XCTAssertEqual(e.textView.insertionPointColor, e.currentTheme.foreground)
    }
}
