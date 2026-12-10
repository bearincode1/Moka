import XCTest
import AppKit
import MokaCore
import MokaAgents
@testable import MokaDatabase

@MainActor
final class UITests: XCTestCase {
    func testPanelConstructsAndLaysOut() async throws {
        _ = NSApplication.shared
        let dir = NSTemporaryDirectory() + "moka-ui-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = ConnectionStore(fileURL: URL(fileURLWithPath: dir).appendingPathComponent("p-databases.json"))
        store.upsert(ConnectionConfig(name: "local", kind: .mysql, color: "red"))
        let panel = DatabasePanel(store: store, projectRoot: dir, settings: AppSettings())
        panel.frame = NSRect(x: 0, y: 0, width: 1000, height: 600)
        panel.layoutSubtreeIfNeeded()
        panel.apply(settings: AppSettings())
        await panel.shutdown()
    }

    func testResultsGrid() {
        let grid = ResultsGridView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        grid.show(QueryResult(columns: ["a", "b"], columnTypes: ["int", "text"], rows: [["1", nil], ["2", "x"]]))
        grid.layoutSubtreeIfNeeded()
        XCTAssertEqual(grid.result.rows.count, 2)
        grid.show(QueryResult())
    }

    private func descendants<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        view.subviews.compactMap { $0 as? T } + view.subviews.flatMap { descendants(type, in: $0) }
    }

    func testExplorerOffersOnlyActiveSQLSelection() async throws {
        _ = NSApplication.shared
        DatabaseWindowController.orderFront = false
        defer { DatabaseWindowController.orderFront = true }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ConnectionStore(fileURL: dir.appendingPathComponent("db.json"))
        let cfg = ConnectionConfig(name: "offline", kind: .clickhouse, host: "127.0.0.1", port: 1)
        store.upsert(cfg)
        let controller = DatabaseWindowController.controller(store: store, projectRoot: nil, settings: AppSettings(), title: "Explorer")
        let file = store.consoleFiles.create(connection: cfg.id, database: nil, sql: "-- 🦊\nSELECT 12;\nSELECT 99;")
        controller.panel.openConsoleFile(file)
        let root = try XCTUnwrap(controller.window?.contentView)
        root.layoutSubtreeIfNeeded()
        let assistant = try XCTUnwrap(descendants(SessionDetailView.self, in: root).first)
        XCTAssertGreaterThan(assistant.frame.width, 200)
        XCTAssertGreaterThan(assistant.frame.minX, controller.panel.frame.minX)
        let editor = try XCTUnwrap(descendants(NSTextView.self, in: controller.panel).first { $0.string.contains("SELECT 12;") })
        editor.setSelectedRange((editor.string as NSString).range(of: "SELECT 12;\n"))
        let attachment = try XCTUnwrap(assistant.suggestions.first)
        XCTAssertEqual(attachment.label, file.url.lastPathComponent + " · L2")
        guard case .resource(_, let text, _) = attachment.block else { return XCTFail("Missing embedded selection") }
        XCTAssertEqual(text, "SELECT 12;\n")
        controller.panel.openConsole(connection: cfg.id)
        XCTAssertTrue(assistant.suggestions.isEmpty)
        controller.panel.openConsoleFile(file)
        XCTAssertEqual(assistant.suggestions, [attachment])
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertTrue(assistant.suggestions.isEmpty)
        await DatabaseWindowController.closeAll()
    }

    func testSearchAndTransposeUseOriginalRecords() throws {
        let grid = ResultsGridView(frame: NSRect(x: 0, y: 0, width: 650, height: 300))
        grid.show(QueryResult(columns: ["id", "name"], rows: [["1", "other"], ["2", "Alice"], ["3", "ALICE"]]))
        let search = try XCTUnwrap(descendants(NSSearchField.self, in: grid).first)
        search.stringValue = "alice"
        search.sendAction(search.action, to: search.target)
        let table = try XCTUnwrap(descendants(NSTableView.self, in: grid).first)
        XCTAssertEqual(table.numberOfRows, 2)
        grid.copySelection(as: .csv)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "id,name\n2,Alice\n3,ALICE")
        let transpose = try XCTUnwrap(descendants(NSButton.self, in: grid).first { $0.title == "Transpose" })
        transpose.performClick(nil)
        XCTAssertEqual(table.tableColumns.map(\.title), ["Field", "Row 2", "Row 3"])
        table.selectRowIndexes([1], byExtendingSelection: false)
        grid.copySelection(as: .tsv)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "name\tAlice\tALICE")
        search.stringValue = "no matches"
        search.sendAction(search.action, to: search.target)
        XCTAssertEqual(table.tableColumns.map(\.title), ["Field"])
    }

    func testConsoleCreates() {
        let dir = NSTemporaryDirectory() + "moka-ui2-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = ConnectionStore(fileURL: URL(fileURLWithPath: dir).appendingPathComponent("p-databases.json"))
        let cfg = ConnectionConfig(name: "ch", kind: .clickhouse)
        store.upsert(cfg)
        let console = ConsoleView(service: DatabaseService(store: store), settings: AppSettings(), connectionID: cfg.id, database: nil, initialSQL: "select 1")
        console.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        console.layoutSubtreeIfNeeded()
        XCTAssertEqual(console.title, "ch")
    }

    func testConsoleTabSplitCopiesSQLAndMovePreservesTheOriginal() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("moka-console-split-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConnectionStore(fileURL: root.appendingPathComponent("databases.json"))
        let connection = ConnectionConfig(name: "Split", kind: .clickhouse, host: "127.0.0.1", port: 1)
        store.upsert(connection)
        let panel = DatabasePanel(store: store, projectRoot: root.path, settings: AppSettings())
        panel.frame = NSRect(x: 0, y: 0, width: 1100, height: 700)
        panel.openConsole(connection: connection.id, sql: "SELECT 42")
        let bars = descendants(ConsoleTabBar.self, in: panel)
        XCTAssertEqual(bars.count, 2)
        let source = try XCTUnwrap(bars.first)
        let target = try XCTUnwrap(bars.last)
        let originalID = try XCTUnwrap(source.selectedID)
        let original = try XCTUnwrap(descendants(ConsoleView.self, in: panel).first)
        let split = try XCTUnwrap(source.superview?.superview as? NSSplitView)

        let tab = try XCTUnwrap(source.subviews.first)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
                                                     timestamp: 0, windowNumber: 0, context: nil,
                                                     eventNumber: 0, clickCount: 1, pressure: 1))
        let menu = try XCTUnwrap(tab.menu(for: event))
        XCTAssertEqual(menu.items.map(\.title), ["Split Right", "Split and Move Right", "Split Down", "Split and Move Down"])
        let splitRight = try XCTUnwrap(menu.item(withTitle: "Split Right"))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(splitRight.action), to: splitRight.target, from: splitRight))
        XCTAssertTrue(split.isVertical)
        XCTAssertEqual(source.selectedID, originalID)
        let copy = try XCTUnwrap(descendants(ConsoleView.self, in: panel).first { $0 !== original })
        XCTAssertEqual(copy.sqlText, original.sqlText)
        XCTAssertNil(copy.consoleFile)

        let moveDown = try XCTUnwrap(menu.item(withTitle: "Split and Move Down"))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(moveDown.action), to: moveDown.target, from: moveDown))
        XCTAssertFalse(split.isVertical)
        XCTAssertTrue(source.tabs.isEmpty)
        XCTAssertEqual(target.selectedID, originalID)
        XCTAssertTrue(original.isDescendant(of: try XCTUnwrap(target.superview)))
        XCTAssertEqual(descendants(ConsoleView.self, in: panel).count, 2)
        await panel.shutdown()
    }

    func testPersistentConsolesAutosaveAndShowInTree() async throws {
        _ = NSApplication.shared
        let dir = NSTemporaryDirectory() + "moka-ui3-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = ConnectionStore(fileURL: URL(fileURLWithPath: dir).appendingPathComponent("p-databases.json"))
        // Unreachable server: consoles must still be listed (they're local files).
        var cfg = ConnectionConfig(name: "Clickhouse production analytics cluster", kind: .clickhouse, host: "127.0.0.1", port: 1)
        cfg.schemaFilter = ["atlas"]
        store.upsert(cfg)
        let files = store.consoleFiles
        let saved = files.create(connection: cfg.id, database: "atlas", sql: "SELECT count() FROM events;")

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 600), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let panel = DatabasePanel(store: store, projectRoot: dir, settings: AppSettings())
        window.contentView = panel
        panel.layoutSubtreeIfNeeded()

        // "New Console" creates console_1 on disk and opens it as a tab named after the file.
        panel.openConsole(connection: cfg.id)
        XCTAssertEqual(files.list(connection: cfg.id).map(\.name).sorted(), ["console", "console_1"])
        // Re-opening an already open console doesn't duplicate it.
        panel.openConsoleFile(saved); panel.openConsoleFile(saved)

        panel.expandConnections()
        for _ in 0..<40 { try await Task.sleep(nanoseconds: 100_000_000) }
        panel.layoutSubtreeIfNeeded(); panel.display()
        if let out = ProcessInfo.processInfo.environment["MOKA_SNAPSHOT"], let rep = panel.bitmapImageRepForCachingDisplay(in: panel.bounds) {
            panel.cacheDisplay(in: panel.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
        }
        await panel.shutdown()
        XCTAssertEqual(files.read(saved), "SELECT count() FROM events;")
    }
}
