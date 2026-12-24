import XCTest
import AppKit
import MokaCore
@testable import MokaEditor
@testable import MokaApp

@MainActor final class KeymapTests: XCTestCase {
    private func items(_ menu: NSMenu) -> [NSMenuItem] { menu.items.flatMap { [$0] + ($0.submenu.map(items) ?? []) } }

    func testNoTwoCommandsShareAShortcut() {
        for keymap in Keymap.allCases {
            var seen: [String: String] = [:]
            for i in items(MainMenu.build(keymap: keymap)) where !i.keyEquivalent.isEmpty {
                let keys = MainMenu.symbols(i)
                XCTAssertNil(seen[keys], "\(keymap): \(keys) is both \(seen[keys] ?? "") and \(i.title)")
                seen[keys] = i.title
            }
        }
    }

    func testTheKeysOfVSCode() {
        let menu = MainMenu.build(keymap: .vscode)
        for (action, keys) in [("quickOpenFile:", "⌘P"), ("searchEverywhere:", "⇧⌘P"), ("goToDefinition:", "F12"), ("findUsages:", "⇧F12"), ("renameSymbol:", "F2"),
                               ("toggleSidebar:", "⌘B"), ("toggleTerminal:", "⌃`"), ("findInProject:", "⇧⌘F"), ("replaceInProject:", "⇧⌘H"), ("addNextOccurrence:", "⌘D"),
                               ("moveLineUp:", "⌥↑"), ("duplicateLineAction:", "⌥⇧↓"), ("reformatCode:", "⌥⇧F"), ("showContextActions:", "⌘."), ("debugStepOver:", "F10"),
                               ("saveDocument:", "⌘S"), ("navigateBack:", "⌃-"), ("showParameterInfo:", "⇧⌘Space")] {
            XCTAssertEqual(MainMenu.shortcut(NSSelectorFromString(action), in: menu), keys, action)
        }
        XCTAssertNil(MainMenu.shortcut(#selector(ProjectActions.quickOpenClass(_:)), in: menu))
    }

    func testChangingItInPlaceAndBack() {
        let menu = MainMenu.build(keymap: .phpstorm), before = items(menu).map(MainMenu.symbols)
        MainMenu.apply(.vscode, to: menu)
        XCTAssertEqual(items(menu).map(MainMenu.symbols), items(MainMenu.build(keymap: .vscode)).map(MainMenu.symbols))
        MainMenu.apply(.phpstorm, to: menu)
        XCTAssertEqual(items(menu).map(MainMenu.symbols), before)
    }

    // MARK: The editor's own keys

    private var window: NSWindow!
    private func editor(_ text: String, _ keymap: Keymap) -> CodeEditorView {
        var s = AppSettings(); s.keymap = keymap
        let e = CodeEditorView(language: .php, settings: s)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = e
        e.text = text
        window.makeFirstResponder(e.textView)
        return e
    }
    private func press(_ e: CodeEditorView, _ key: String, _ code: UInt16, _ m: NSEvent.ModifierFlags) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: m, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                     characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!
        _ = e.textView.performKeyEquivalent(with: event)
    }

    func testCommandDInEach() {
        let storm = editor("one\none\n", .phpstorm)
        press(storm, "d", 2, .command)
        XCTAssertEqual(storm.text, "one\none\none\n")
        let code = editor("one\none\n", .vscode)
        press(code, "d", 2, .command); press(code, "d", 2, .command)
        XCTAssertEqual(code.text, "one\none\n")
        XCTAssertEqual(code.allSelections().ranges.count, 2)
    }

    func testLinesInVSCode() {
        let e = editor("a\nb\nc", .vscode)
        press(e, "\u{F701}", 125, .option)
        XCTAssertEqual(e.text, "b\na\nc")
        press(e, "\u{F701}", 125, [.option, .shift])
        XCTAssertEqual(e.text, "b\na\na\nc"); XCTAssertEqual(e.cursorPosition.line, 2)
        press(e, "\u{F700}", 126, [.option, .shift])
        XCTAssertEqual(e.text, "b\na\na\na\nc"); XCTAssertEqual(e.cursorPosition.line, 2, "copied up: the caret is on the upper one")
        press(e, "k", 40, [.command, .shift])
        XCTAssertEqual(e.text, "b\na\na\nc")
        press(e, "]", 30, .command)
        XCTAssertEqual(e.text, "b\na\n    a\nc")
        press(e, "[", 33, .command)
        press(e, "l", 37, .command)
        XCTAssertEqual((e.text as NSString).substring(with: e.selectedRange), "a\n")
    }
}
