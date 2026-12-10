import XCTest
import AppKit
import MokaCore
@testable import MokaDatabase

/// The Database screens (console header, tab strip, connection tree) under the Roast themes and today's.
@MainActor
final class DatabaseRoastTests: XCTestCase {
    private func makeStore() -> (ConnectionStore, ConnectionConfig) {
        let dir = NSTemporaryDirectory() + "moka-roast-\(UUID().uuidString)"
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
        let store = ConnectionStore(fileURL: URL(fileURLWithPath: dir).appendingPathComponent("p-databases.json"))
        let cfg = ConnectionConfig(name: "local", kind: .mysql, color: "red")
        store.upsert(cfg)
        return (store, cfg)
    }

    private func console() -> ConsoleView {
        let (store, cfg) = makeStore()
        let c = ConsoleView(service: DatabaseService(store: store), settings: AppSettings(), connectionID: cfg.id, database: nil, initialSQL: "select * from users")
        c.frame = NSRect(x: 0, y: 0, width: 900, height: 420)
        c.layoutSubtreeIfNeeded()
        return c
    }

    func testConsoleHeaderUsesRoastButtonsUnderRoast() {
        RoastTestTheme.with(dark: true, roast: true) {
            let c = console()
            c.applyRoastHeader()
            let v = c.visibleRunButtonsForTesting
            XCTAssertEqual(v.count, 2)
            XCTAssertTrue(v.allSatisfy { $0 is RoastButton })
            let kinds = v.compactMap { ($0 as? RoastButton)?.kind }
            if case .icon(let i, _) = kinds[0] { XCTAssertEqual(i, .run) } else { XCTFail("run is an icon button") }
            if case .icon(let i, _) = kinds[1] { XCTAssertEqual(i, .stop) } else { XCTFail("stop is an icon button") }
            // Exactly one visible button owns ⌘↩, so nothing is double-handled.
            XCTAssertEqual(c.keyEquivalentOwnersForTesting, 1)
        }
    }

    func testConsoleNonRoastKeepsToolbarButtons() {
        RoastTestTheme.with(dark: false, roast: false) {
            let c = console()
            c.applyRoastHeader()
            let v = c.visibleRunButtonsForTesting
            XCTAssertEqual(v.count, 2)
            XCTAssertTrue(v.allSatisfy { $0 is ToolbarIconButton && !($0 is RoastButton) })
            XCTAssertEqual(c.keyEquivalentOwnersForTesting, 1)
        }
    }

    func testConsoleFlipBothWays() {
        var c: ConsoleView!
        RoastTestTheme.with(dark: true, roast: false) {
            c = console(); c.applyRoastHeader()
            XCTAssertTrue(c.visibleRunButtonsForTesting.allSatisfy { $0 is ToolbarIconButton })
        }
        RoastTestTheme.with(dark: true, roast: true) {
            c.applyRoastHeader()
            XCTAssertTrue(c.visibleRunButtonsForTesting.allSatisfy { $0 is RoastButton })
            XCTAssertEqual(c.keyEquivalentOwnersForTesting, 1)
        }
        RoastTestTheme.with(dark: false, roast: false) {
            c.applyRoastHeader()
            XCTAssertTrue(c.visibleRunButtonsForTesting.allSatisfy { $0 is ToolbarIconButton })
            XCTAssertEqual(c.keyEquivalentOwnersForTesting, 1)
        }
    }

    func testTabStripFontsAndFlip() {
        var bar: ConsoleTabBar!
        RoastTestTheme.with(dark: true, roast: false) {
            bar = ConsoleTabBar()
            bar.add(.init(id: UUID(), title: "console"))
            XCTAssertEqual(bar.tabFontForTesting(selected: true), UI.Font.ui(UI.Font.body, .semibold))
            XCTAssertEqual(bar.tabFontForTesting(selected: false), UI.Font.ui(UI.Font.body, .regular))
            XCTAssertEqual(bar.tabRadiusForTesting, UI.Radius.medium)
        }
        RoastTestTheme.with(dark: true, roast: true) {
            bar.refreshRoast()
            XCTAssertEqual(bar.tabFontForTesting(selected: true).familyName, UITokens.current.uiFamily)
            XCTAssertEqual(bar.tabFontForTesting(selected: true).pointSize, 13)
            XCTAssertEqual(bar.tabRadiusForTesting, 10)
        }
    }

    func testTreeDatabaseRowUsesEnamelUnderRoastOnly() {
        let (store, _) = makeStore()
        var tree: ConnectionTreeView!
        RoastTestTheme.with(dark: true, roast: false) {
            tree = ConnectionTreeView(service: DatabaseService(store: store))
            XCTAssertFalse(tree.usesEnamelRowIconsForTesting)
        }
        RoastTestTheme.with(dark: true, roast: true) {
            tree.refreshRoast()
            XCTAssertTrue(tree.usesEnamelRowIconsForTesting)
        }
    }

    // MARK: Shortcuts

    private func keyEvent(_ code: UInt16, _ mods: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: 0, context: nil,
                         characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: code)!
    }

    private func consoleWith(_ sql: String) -> ConsoleView {
        let c = console()
        let w = NSWindow(contentRect: c.frame, styleMask: [.titled], backing: .buffered, defer: true)
        w.contentView = c
        addTeardownBlock { w.contentView = nil }
        c.sqlTextViewForTesting.string = sql
        w.makeFirstResponder(c.sqlTextViewForTesting)
        return c
    }

    func testRunAndFormatShortcutsIgnoredWhenFocusIsOutsideConsole() {
        let c = console()
        c.sqlTextViewForTesting.string = "select a,b from t"
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let other = NSTextView(frame: NSRect(x: 0, y: 0, width: 50, height: 20))
        let w = NSWindow(contentRect: root.frame, styleMask: [.titled], backing: .buffered, defer: true)
        w.contentView = root
        root.addSubview(c); root.addSubview(other)
        addTeardownBlock { w.contentView = nil }
        XCTAssertTrue(w.makeFirstResponder(c.sqlTextViewForTesting))
        XCTAssertTrue(c.focusIsInsideForTesting)
        XCTAssertTrue(w.makeFirstResponder(other))
        XCTAssertFalse(c.focusIsInsideForTesting)
        for mods: NSEvent.ModifierFlags in [[.command, .shift], [.command, .option], [.command]] {
            XCTAssertFalse(c.performKeyEquivalent(with: keyEvent(36, mods)))
        }
        XCTAssertEqual(c.sqlTextViewForTesting.string, "select a,b from t")
    }

    func testReformatCodeActionFormatsConsole() {
        let c = consoleWith("select a,b from t")
        XCTAssertTrue(c.responds(to: #selector(ConsoleView.reformatCode(_:))))
        c.sqlTextViewForTesting.setSelectedRange(NSRange(location: 3, length: 0))
        _ = NSApp.sendAction(#selector(ConsoleView.reformatCode(_:)), to: c, from: nil)
        XCTAssertNotEqual(c.sqlTextViewForTesting.string, "select a,b from t")
    }

    func testRunScriptKeyIsOptionCommandReturn() {
        let c = console()
        XCTAssertEqual(c.runScriptButtonForTesting.keyEquivalentModifierMask, [.command, .option])
        XCTAssertTrue(c.runScriptButtonForTesting.toolTip?.contains("⌥⌘↩") ?? false)
        XCTAssertTrue(c.statusTextForTesting.contains("⌥⌘↩ runs the whole script"), c.statusTextForTesting)
    }

    func testCommandShiftReturnFormatsStatementUnderCursor() {
        let c = consoleWith("select 1;\nselect a,b from t")
        let tv = c.sqlTextViewForTesting
        tv.allowsUndo = true
        tv.setSelectedRange(NSRange(location: 20, length: 0))
        XCTAssertTrue(c.performKeyEquivalent(with: keyEvent(36, [.command, .shift])))
        let out = tv.string
        XCTAssertTrue(out.hasPrefix("select 1;\n"), out)
        XCTAssertNotEqual(out, "select 1;\nselect a,b from t")
        XCTAssertFalse(out.hasSuffix(";"), out)
        XCTAssertEqual(tv.selectedRange.length, 0)
        XCTAssertGreaterThanOrEqual(tv.selectedRange.location, 10)
        tv.undoManager?.undo()
        XCTAssertEqual(tv.string, "select 1;\nselect a,b from t")
    }

    func testFormatSelectionOnly() {
        let c = consoleWith("select a,b from t; select c,d from u")
        let tv = c.sqlTextViewForTesting
        tv.allowsUndo = true
        let sel = NSRange(location: 0, length: 19) // "select a,b from t; "
        tv.setSelectedRange(sel)
        c.formatSQL()
        XCTAssertTrue(tv.string.hasSuffix("select c,d from u"), tv.string)
        XCTAssertNotEqual(tv.string, "select a,b from t; select c,d from u")
    }

    func testFormatCommentTerminatedStatementIsIdempotent() {
        let c = consoleWith("select 1 -- c\n;\nselect 2")
        let tv = c.sqlTextViewForTesting
        tv.setSelectedRange(NSRange(location: 3, length: 0))
        c.formatSQL()
        let first = tv.string
        tv.setSelectedRange(NSRange(location: 3, length: 0))
        c.formatSQL()
        XCTAssertEqual(tv.string, first)
        XCTAssertTrue(first.contains("-- c"), first)
        XCTAssertTrue(first.lowercased().contains("select 2"), first)
        XCTAssertEqual(first.components(separatedBy: "\n\n").count, 1, first)
    }

    func testFormatInvalidLeavesText() {
        let c = consoleWith("select (a from t")
        let tv = c.sqlTextViewForTesting
        tv.setSelectedRange(NSRange(location: 3, length: 0))
        c.formatSQL()
        XCTAssertEqual(tv.string, "select (a from t")
    }

    func testSnapshots() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let c = console()
                c.applyRoastHeader()
                ViewSnapshot.write(c, size: NSSize(width: 900, height: 420), dark: dark, name: "screen-database-console-\(dark ? "dark" : "light")-roast")
            }
        }
    }
}
