import XCTest
import AppKit
import MokaCore
@testable import MokaEditor

/// Choosing a class also writes its import, without moving the caret from the name just completed.
@MainActor
final class CompletionImportTests: XCTestCase {
    private final class Server: CodeEditorDelegate {
        /// The rest of the item, given when the test says so.
        var answer: ((CompletionItem) -> Void)?
        var lists: [(offset: Int, give: ([CompletionItem]) -> Void)] = []
        func editorTextDidChange(_ editor: CodeEditorView) {}
        func editor(_ editor: CodeEditorView, completionsAt offset: Int, explicit: Bool, completion: @escaping ([CompletionItem]) -> Void) {
            lists.append((offset, completion))
        }
        func editor(_ editor: CodeEditorView, resolve item: CompletionItem, completion: @escaping (CompletionItem) -> Void) { answer = completion }
    }
    private let server = Server()
    private var window: NSWindow!

    private func editor(_ text: String, caretAfter mark: String, language: Language = .php) -> CodeEditorView {
        let e = CodeEditorView(language: language, settings: AppSettings())
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = e
        e.delegate = server
        e.text = text
        e.selectedRange = NSRange(location: NSMaxRange((text as NSString).range(of: mark)), length: 0)
        return e
    }
    private func edit(_ line: Int, _ from: Int, _ endLine: Int, _ to: Int, _ text: String) -> TextEdit {
        TextEdit(range: TextRange(start: TextPosition(line: line, character: from), end: TextPosition(line: endLine, character: to)), newText: text)
    }
    private func beforeCaret(_ e: CodeEditorView) -> String { (e.text as NSString).substring(to: e.selectedRange.location) }

    func testTheImportComesWithTheClass() {
        let source = "<?php\nnamespace App;\n\nreturn new Invo;\n"
        let e = editor(source, caretAfter: "Invo")
        var item = CompletionItem(label: "Invoice", kind: .constructor)
        item.replaceRange = edit(3, 11, 3, 15, "").range
        item.additionalEdits = [edit(1, 14, 2, 0, "\n\nuse App\\Billing\\Invoice;\n")]
        e.completion.accept(item, replacing: NSRange(location: e.selectedRange.location - 4, length: 4))
        XCTAssertEqual(e.text, "<?php\nnamespace App;\n\nuse App\\Billing\\Invoice;\n\nreturn new Invoice;\n")
        XCTAssertTrue(beforeCaret(e).hasSuffix("return new Invoice"), beforeCaret(e))
        XCTAssertEqual(e.selectedRange.length, 0)
        e.textView.undoManager?.undo()
        XCTAssertEqual(e.text, source, "one undo takes both back")
    }

    func testAnImportWhereTheWordItselfStarts() {
        let e = editor("useSt", caretAfter: "useSt", language: .typescript)
        var item = CompletionItem(label: "useState")
        item.additionalEdits = [edit(0, 0, 0, 0, "import { useState } from 'react';\n")]
        e.completion.accept(item, replacing: NSRange(location: 0, length: 5))
        XCTAssertEqual(e.text, "import { useState } from 'react';\nuseState")
        XCTAssertEqual(beforeCaret(e), e.text)
    }

    func testAnEditBelowTheClassLeavesTheCaret() {
        let e = editor("new Invo;\n// end\n", caretAfter: "Invo", language: .javascript)
        var item = CompletionItem(label: "Invoice")
        item.additionalEdits = [edit(1, 0, 1, 6, "// done"), edit(0, 0, 0, 0, "import Invoice;\n")]
        e.completion.accept(item, replacing: NSRange(location: 4, length: 4))
        XCTAssertEqual(e.text, "import Invoice;\nnew Invoice;\n// done\n")
        XCTAssertEqual(beforeCaret(e), "import Invoice;\nnew Invoice")
    }

    func testAnImportThatComesLaterFindsItsPlace() {
        let e = editor("const a = 1;\nCar\n", caretAfter: "Car", language: .typescript)
        var item = CompletionItem(label: "Card")
        item.resolveID = 4
        e.completion.accept(item, replacing: NSRange(location: 13, length: 3))
        XCTAssertEqual(e.text, "const a = 1;\nCard\n")
        e.textView.insertText("(", replacementRange: e.selectedRange)   // the user goes on typing
        item.additionalEdits = [edit(0, 0, 0, 0, "import { Card } from './Card';\n")]
        server.answer?(item)
        XCTAssertTrue(e.text.hasPrefix("import { Card } from './Card';\nconst a = 1;\nCard("), e.text)
        XCTAssertTrue(beforeCaret(e).hasSuffix("Card("), beforeCaret(e))
    }

    /// The import lands while the list for what is typed next is on its way: the list is asked for again, at its new place.
    func testALateImportKeepsTheListThatIsComing() async throws {
        let e = editor("const a = 1;\nCar\n", caretAfter: "Car", language: .typescript)
        window.makeFirstResponder(e.textView)
        var item = CompletionItem(label: "Card")
        item.resolveID = 4
        e.completion.accept(item, replacing: NSRange(location: 13, length: 3))
        e.textView.insertText(".", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(server.lists.count, 1)
        item.additionalEdits = [edit(0, 0, 0, 0, "import { Card } from './Card';\n")]
        server.answer?(item)
        XCTAssertEqual(server.lists.map(\.offset), [18, 18 + 31])
        server.lists.first?.give([CompletionItem(label: "stale")])
        XCTAssertFalse(e.completion.isVisible)
        server.lists.last?.give([CompletionItem(label: "title")])
        XCTAssertTrue(e.completion.isVisible)
        e.completion.dismiss()
    }

    /// Text that changes while the user is elsewhere (Replace in Project) opens nothing.
    func testNoListWithoutTheFocus() async throws {
        let e = editor("const a = 1;\nCar\n", caretAfter: "Car", language: .typescript)
        window.makeFirstResponder(nil)
        e.replaceText(in: NSRange(location: 6, length: 1), with: "abc")
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(server.lists.count, 0)
    }

    func testALateImportInAFileThatStartsWithTheWord() {
        let e = editor("descr", caretAfter: "descr", language: .typescript)
        var item = CompletionItem(label: "describe")
        item.resolveID = 4
        e.completion.accept(item, replacing: NSRange(location: 0, length: 5))
        item.additionalEdits = [edit(0, 0, 0, 0, "import { describe } from 'vitest';\n")]
        server.answer?(item)
        XCTAssertEqual(e.text, "import { describe } from 'vitest';\ndescribe")
        XCTAssertEqual(beforeCaret(e), e.text)
    }

    func testAnImportForAWordThatWasTakenBack() async throws {
        let e = editor("const a = 1;\nCar\n", caretAfter: "Car", language: .typescript)
        try await Task.sleep(nanoseconds: 50_000_000)
        var item = CompletionItem(label: "Card")
        item.resolveID = 4
        e.completion.accept(item, replacing: NSRange(location: 13, length: 3))
        try await Task.sleep(nanoseconds: 50_000_000)
        e.textView.undoManager?.undo()
        XCTAssertEqual(e.text, "const a = 1;\nCar\n")
        item.additionalEdits = [edit(0, 0, 0, 0, "import { Card } from './Card';\n")]
        server.answer?(item)
        XCTAssertEqual(e.text, "const a = 1;\nCar\n")
        XCTAssertEqual(e.textView.undoManager?.canRedo, true)
    }

    func testALateImportKeepsTheOtherCarets() {
        let e = editor("foo Car\nfoo\n", caretAfter: "Car", language: .typescript)
        var item = CompletionItem(label: "Card")
        item.resolveID = 4
        e.completion.accept(item, replacing: NSRange(location: 4, length: 3))
        e.commitSelections([NSRange(location: 8, length: 0), NSRange(location: 12, length: 0)], primary: 1)
        e.multiInsert("1")
        item.additionalEdits = [edit(0, 0, 0, 0, "import { Card } from './Card';\n")]
        server.answer?(item)
        e.multiInsert("2")
        XCTAssertEqual(e.text, "import { Card } from './Card';\nfoo Card12\nfoo12\n")
        XCTAssertEqual(e.extraSelections.count, 1)
    }

    /// The lines that come in are coloured, and those under them keep their colours.
    func testColoursAfterAnEditAboveOthers() async throws {
        func colours(_ e: CodeEditorView) -> [NSColor?] {
            (0..<(e.text as NSString).length).map {
                e.editorTextView.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: $0, effectiveRange: nil) as? NSColor
            }
        }
        func turn() async throws { try await Task.sleep(nanoseconds: 50_000_000) }
        let e = editor("const a = 'x';\nfunction card(b) { return 12; }\n// end\n", caretAfter: "const a", language: .typescript)
        window.layoutIfNeeded()
        try await turn()
        e.textView.insertText("import { Card } from './Card';\nlet z = 1;\n", replacementRange: NSRange(location: 0, length: 0))
        e.textView.insertText("let y = 'q';\n", replacementRange: NSRange(location: 0, length: 0))
        try await turn()
        for c in ["b", "c"] { e.textView.insertText(c, replacementRange: NSRange(location: 4, length: 0)) }
        try await turn()
        let after = colours(e), text = e.text
        let fresh = editor(text, caretAfter: "let", language: .typescript)
        window.layoutIfNeeded()
        try await turn()
        XCTAssertEqual(after, colours(fresh))
        XCTAssertTrue(after.contains { $0 != nil })
    }

    func testAnImportThatComesTooLateIsLeftOut() {
        let e = editor("const a = 1;\nCar\n", caretAfter: "Car", language: .typescript)
        var item = CompletionItem(label: "Card")
        item.resolveID = 4
        e.completion.accept(item, replacing: NSRange(location: 13, length: 3))
        e.textView.insertText("// top\n", replacementRange: NSRange(location: 0, length: 0))
        let before = e.text
        item.additionalEdits = [edit(0, 0, 0, 0, "import { Card } from './Card';\n")]
        server.answer?(item)
        XCTAssertEqual(e.text, before, "the lines it was meant for have changed")
    }
}
