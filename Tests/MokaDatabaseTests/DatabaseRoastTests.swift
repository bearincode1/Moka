import XCTest
import AppKit
import MokaCore
@testable import MokaDatabase

/// The Database screens (console header, tab strip, connection tree) in Folio II, in every theme.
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

    /// One run and one cancel button in every theme: Folio icon buttons; run owns ⌘↩ exactly once.
    func testConsoleHeaderHasOneRunAndCancel() {
        for (dark, roast) in [(true, true), (false, true), (true, false)] {
            RoastTestTheme.with(dark: dark, roast: roast) {
                let c = console()
                let v = c.visibleRunButtonsForTesting
                XCTAssertEqual(v.count, 2)
                XCTAssertTrue(v.allSatisfy { $0 is FolioIconButton })
                XCTAssertEqual(v.map(\.toolTip), ["Run statement (⌘↩)", "Cancel"])
                XCTAssertEqual(c.keyEquivalentOwnersForTesting, 1)
                XCTAssertFalse(all(c).contains { $0 is RoastButton && ($0 as! RoastButton).title.isEmpty }, "no Roast icon twins")
            }
        }
    }
    private func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(all) }

    func testTabStripIsFolio() {
        RoastTestTheme.with(dark: true, roast: true) {
            let bar = ConsoleTabBar()
            bar.add(.init(id: UUID(), title: "console"))
            XCTAssertEqual(bar.tabFontForTesting(selected: true), UI.Font.ui(13, .semibold))
            XCTAssertEqual(bar.tabFontForTesting(selected: false), UI.Font.ui(13, .regular))
            XCTAssertEqual(bar.tabRadiusForTesting, UI.Radius.medium)
            XCTAssertEqual(bar.fittingSize.height, FolioTool.tabHeaderHeight)
        }
    }

    /// Tree glyphs are template images tinted by the image view (no baked-in palette colours).
    func testTreeRowGlyphsAreTemplates() {
        let (store, _) = makeStore()
        RoastTestTheme.with(dark: true, roast: true) {
            let tree = ConnectionTreeView(service: DatabaseService(store: store))
            tree.frame = NSRect(x: 0, y: 0, width: 300, height: 400)
            tree.layoutSubtreeIfNeeded()
            XCTAssertNotNil(tree.rowImageForTesting(row: 0)?.image, "the connection row has its technology icon")
            XCTAssertNotNil(FolioIconButton.glyph("cylinder", size: 13))
            XCTAssertTrue(FolioIconButton.glyph("cylinder", size: 13)!.isTemplate)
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
                ViewSnapshot.write(c, size: NSSize(width: 900, height: 420), dark: dark, name: "screen-database-console-\(dark ? "dark" : "light")-roast")
            }
        }
    }
}

/// An empty results grid shows no header band; the header comes back with the first result.
@MainActor
final class ResultsGridHeaderTests: XCTestCase {
    func testHeaderOnlyWithColumns() {
        let grid = ResultsGridView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        XCTAssertFalse(grid.headerShownForTesting)
        grid.show(QueryResult(columns: ["id"], rows: [["1"]]))
        XCTAssertTrue(grid.headerShownForTesting)
        grid.show(QueryResult(columns: [], rows: []))
        XCTAssertFalse(grid.headerShownForTesting)
    }
}
