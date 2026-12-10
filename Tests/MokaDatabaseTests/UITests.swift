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
        let column = try XCTUnwrap(controller.assistantPanel)
        XCTAssertGreaterThan(column.frame.width, 200)
        XCTAssertGreaterThan(column.frame.minX, controller.panel.frame.minX)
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

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: CopyPreference.formatKey)
        UserDefaults.standard.removeObject(forKey: CopyPreference.headerKey)
        super.tearDown()
    }

    private func sampleGrid() -> (ResultsGridView, NSTableView, QueryResult) {
        let grid = ResultsGridView(frame: NSRect(x: 0, y: 0, width: 650, height: 300))
        let result = QueryResult(columns: ["id", "name"], rows: [["1", "a"], ["2", "b"], ["3", "c"]])
        grid.show(result)
        let table = descendants(NSTableView.self, in: grid).first!
        return (grid, table, result)
    }

    func testCommandCCopiesInChosenFormat() {
        CopyPreference.format = .csv
        CopyPreference.includeHeader = true
        let (grid, table, result) = sampleGrid()
        table.selectRowIndexes([0], byExtendingSelection: false)
        grid.copySelection()
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), ResultExport.csv(result, rows: [0], header: true))
    }

    func testCommandCWithNoSelectionCopiesAllMatchingRows() throws {
        let (grid, table, result) = sampleGrid()
        table.deselectAll(nil)
        let gridTable = try XCTUnwrap(table as? GridTableView)
        XCTAssertTrue(gridTable.validateUserInterfaceItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "")))
        grid.copySelection()
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), ResultExport.tsv(result, rows: [0, 1, 2], header: false))
    }

    func testCopyFormatPopupFollowsOtherGrid() {
        let (_, _, _) = sampleGrid()
        let (second, _, _) = sampleGrid()
        CopyPreference.format = .json
        XCTAssertEqual(second.copyFormatTitleForTesting, "JSON")
    }

    func testCopyFormatPopupShowsCurrent() {
        let (grid, _, _) = sampleGrid()
        XCTAssertEqual(grid.copyFormatTitleForTesting, "TSV")
    }

    func testTransposedCopyUsesChosenFormat() throws {
        CopyPreference.format = .json
        let (grid, table, _) = sampleGrid()
        let transpose = try XCTUnwrap(descendants(NSButton.self, in: grid).first { $0.title == "Transpose" })
        transpose.performClick(nil)
        table.selectRowIndexes([0, 1], byExtendingSelection: false)
        grid.copySelection()
        let text = try XCTUnwrap(NSPasteboard.general.string(forType: .string))
        let array = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]])
        XCTAssertEqual(array.count, 2)
        XCTAssertNotNil(array[0]["Field"])
    }

    func testExportUsesSelectionWhenPresent() throws {
        let (grid, table, _) = sampleGrid()
        XCTAssertEqual(String(decoding: grid.exportData(.csv), as: UTF8.self).split(separator: "\n").count, 4)
        table.selectRowIndexes([1, 2], byExtendingSelection: false)
        XCTAssertEqual(String(decoding: grid.exportData(.csv), as: UTF8.self).split(separator: "\n").count, 3)
    }

    func testExcelExportIgnoresTranspose() throws {
        let (grid, _, _) = sampleGrid()
        let transpose = try XCTUnwrap(descendants(NSButton.self, in: grid).first { $0.title == "Transpose" })
        transpose.performClick(nil)
        let data = grid.exportData(.xlsx)
        XCTAssertFalse(data.isEmpty)
        let needle = Data(#"<autoFilter ref="A1:B4"/>"#.utf8)
        // Entries are stored uncompressed when the writer does not deflate; fall back to the unzip tool otherwise.
        if data.range(of: needle) == nil {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let file = dir.appendingPathComponent("x.xlsx")
            try data.write(to: file)
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            p.arguments = ["-p", file.path, "xl/worksheets/sheet1.xml"]
            let pipe = Pipe(); p.standardOutput = pipe
            try p.run()
            let out = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
            XCTAssertNotNil(out.range(of: needle))
        }
    }

    func testSearchAndTransposeUseOriginalRecords() throws {
        let grid = ResultsGridView(frame: NSRect(x: 0, y: 0, width: 650, height: 300))
        grid.show(QueryResult(columns: ["id", "name"], rows: [["1", "other"], ["2", "Alice"], ["3", "ALICE"]]))
        let search = try XCTUnwrap(descendants(NSSearchField.self, in: grid).first)
        search.stringValue = "alice"
        search.sendAction(search.action, to: search.target)
        let table = try XCTUnwrap(descendants(NSTableView.self, in: grid).first)
        XCTAssertEqual(table.numberOfRows, 2)
        grid.copySelection(as: .csv, header: true)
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

    func testConsolesListFiltersAndHidesEmptyGroups() {
        _ = NSApplication.shared
        let dir = NSTemporaryDirectory() + "moka-ui4-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let files = ConsoleFileStore(directory: URL(fileURLWithPath: dir))
        let a = UUID(), b = UUID()
        _ = files.create(connection: a, database: "shop", sql: "select revenue from orders")
        _ = files.create(connection: a, database: nil, sql: "select 1")
        _ = files.create(connection: b, database: nil, sql: "select 2")
        let list = ConsolesListView(files: files, connections: { [(id: a, name: "Alpha"), (id: b, name: "Beta")] })
        list.frame = NSRect(x: 0, y: 0, width: 300, height: 400)
        list.reload()
        XCTAssertEqual(list.visibleNamesForTesting.count, 5)  // 2 headers + 3 consoles
        list.filterText = "revenue"
        XCTAssertEqual(list.visibleNamesForTesting, ["Alpha", "console"])
        list.filterText = "REVENUE"
        XCTAssertEqual(list.visibleNamesForTesting, ["Alpha", "console"])
    }

    func testOpeningDeletedConsoleDoesNothing() {
        _ = NSApplication.shared
        let dir = NSTemporaryDirectory() + "moka-ui5-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = ConnectionStore(fileURL: URL(fileURLWithPath: dir).appendingPathComponent("p-databases.json"))
        let cfg = ConnectionConfig(name: "c", kind: .clickhouse, host: "127.0.0.1", port: 1)
        store.upsert(cfg)
        let files = store.consoleFiles
        let saved = files.create(connection: cfg.id, database: nil, sql: "select 1")
        let panel = DatabasePanel(store: store, projectRoot: dir, settings: AppSettings())
        try? FileManager.default.removeItem(at: saved.url)
        panel.openConsoleFile(saved)
        XCTAssertEqual(panel.openConsoleCountForTesting, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.url.path))
    }

    func testDDLButtonIsDisabledWithoutASelectedTable() {
        _ = NSApplication.shared
        let dir = NSTemporaryDirectory() + "moka-ddl-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = ConnectionStore(fileURL: URL(fileURLWithPath: dir).appendingPathComponent("p-databases.json"))
        store.upsert(ConnectionConfig(name: "c", kind: .mysql, host: "127.0.0.1", port: 1))
        let panel = DatabasePanel(store: store, projectRoot: dir, settings: AppSettings())
        XCTAssertFalse(panel.ddlButtonForTesting.isEnabled)
        XCTAssertEqual(panel.ddlButtonForTesting.toolTip, "Show DDL of the Selected Table")
    }

    func testDeletingConsoleRemovesItFromList() {
        _ = NSApplication.shared
        let dir = NSTemporaryDirectory() + "moka-ui6-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = ConnectionStore(fileURL: URL(fileURLWithPath: dir).appendingPathComponent("p-databases.json"))
        let cfg = ConnectionConfig(name: "c", kind: .clickhouse, host: "127.0.0.1", port: 1)
        store.upsert(cfg)
        let saved = store.consoleFiles.create(connection: cfg.id, database: nil, sql: "select 1")
        let panel = DatabasePanel(store: store, projectRoot: dir, settings: AppSettings())
        panel.openConsoleFile(saved)
        panel.showConsolesList(true)
        XCTAssertTrue(panel.consolesListForTesting.visibleNamesForTesting.contains(saved.name))
        panel.deleteConsoleForTesting(saved)
        XCTAssertFalse(panel.consolesListForTesting.visibleNamesForTesting.contains(saved.name))
        XCTAssertEqual(panel.openConsoleCountForTesting, 0)
    }

    // MARK: Output tab

    private final class EventFake: DatabaseConnection, @unchecked Sendable {
        let config = ConnectionConfig(name: "fake", kind: .mysql)
        func execute(_ sql: String, maxRows: Int) async throws -> QueryResult { try await execute(sql, maxRows: maxRows, database: nil) }
        func execute(_ sql: String, maxRows: Int, database: String?) async throws -> QueryResult {
            try await execute(sql, maxRows: maxRows, database: database, onEvent: { _ in })
        }
        func execute(_ sql: String, maxRows: Int, database: String?, onEvent: @escaping @Sendable (RunEvent) -> Void) async throws -> QueryResult {
            var last = QueryResult()
            for (i, stmt) in SQLText.split(sql).enumerated() {
                onEvent(.started(index: i, sql: stmt, database: database))
                if stmt.contains("multiline") {
                    onEvent(.failed(index: i, message: "first line\nsecond line"))
                    throw DatabaseError.message("first line\nsecond line")
                }
                if stmt.contains("boom") {
                    onEvent(.failed(index: i, message: "boom failed"))
                    throw DatabaseError.message("boom failed")
                }
                last = QueryResult(columns: ["a"], rows: [["1"]], elapsed: 0.001)
                onEvent(.finished(index: i, result: last))
            }
            return last
        }
        func databases() async throws -> [String] { [] }
        func tables(in database: String) async throws -> [TableInfo] { [] }
        func columns(of table: String, in database: String) async throws -> [ColumnInfo] { [] }
        func indexes(of table: String, in database: String) async throws -> [IndexInfo] { [] }
        func createStatement(of table: String, in database: String) async throws -> String { "" }
        func cancelCurrentQuery() async {}
        func close() async {}
    }

    private func makeOutputConsole(sql: String, readOnly: Bool = false) -> ConsoleView {
        _ = NSApplication.shared
        let dir = NSTemporaryDirectory() + "moka-out-\(UUID().uuidString)"
        let store = ConnectionStore(fileURL: URL(fileURLWithPath: dir).appendingPathComponent("p-databases.json"))
        var cfg = ConnectionConfig(name: "fake", kind: .mysql)
        cfg.readOnly = readOnly
        store.upsert(cfg)
        let service = DatabaseService(store: store)
        service.injectLiveConnectionForTesting(EventFake(), for: cfg.id)
        let console = ConsoleView(service: service, settings: AppSettings(), connectionID: cfg.id, database: nil, initialSQL: sql)
        console.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        console.layoutSubtreeIfNeeded()
        return console
    }

    func testScriptRunFillsOutput() async {
        let console = makeOutputConsole(sql: "select 1;\nselect 2;")
        XCTAssertEqual(console.selectedResultsTabForTesting, "Results")
        console.run(script: true)
        await console.waitForRunForTesting()
        XCTAssertEqual(console.outputLog.entries.count, 4)
        XCTAssertEqual(console.outputTextsForTesting.count, 4)
        XCTAssertEqual(console.outputTextsForTesting[1], "1 rows retrieved in 1 ms")
        XCTAssertEqual(console.selectedResultsTabForTesting, "Results")
    }

    func testFailedRunSwitchesToOutput() async {
        let console = makeOutputConsole(sql: "select 1;\nboom;")
        console.run(script: true)
        await console.waitForRunForTesting()
        XCTAssertEqual(console.selectedResultsTabForTesting, "Output")
        XCTAssertEqual(console.outputLog.entries.last?.severity, .error)
        XCTAssertEqual(console.outputLog.entries.last?.text, "boom failed")
        XCTAssertEqual(console.outputLog.entries.filter { $0.severity == .error }.count, 1)
    }

    func testMultiLineErrorKeepsStatusLineOnOneLine() async {
        let console = makeOutputConsole(sql: "select multiline")
        console.run(script: true)
        await console.waitForRunForTesting()
        XCTAssertFalse(console.statusTextForTesting.contains("\n"), console.statusTextForTesting)
        XCTAssertTrue(console.statusTextForTesting.contains("first line"))
    }

    func testSuccessfulRunAfterFailureReturnsToResults() async {
        let console = makeOutputConsole(sql: "boom")
        console.run(script: true)
        await console.waitForRunForTesting()
        XCTAssertEqual(console.selectedResultsTabForTesting, "Output")
        console.sqlTextViewForTesting.string = "select 1"
        console.run(script: true)
        await console.waitForRunForTesting()
        XCTAssertEqual(console.selectedResultsTabForTesting, "Results")
    }

    func testUntouchedConsoleDoesNotOverwriteOtherHostsEdit() {
        _ = NSApplication.shared
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("moka-cf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = ConsoleFileStore(directory: dir)
        let store = ConnectionStore(fileURL: dir.appendingPathComponent("p-databases.json"))
        let cfg = ConnectionConfig(name: "fake", kind: .mysql)
        store.upsert(cfg)
        let service = DatabaseService(store: store)
        let file = files.create(connection: cfg.id, database: nil, sql: "select 0")
        func host() -> ConsoleView {
            let c = ConsoleView(service: service, settings: AppSettings(), connectionID: cfg.id, database: nil, initialSQL: files.read(file) ?? "")
            c.attach(file: file, store: files)
            return c
        }
        let a = host(), b = host()
        a.sqlTextViewForTesting.string = "select 1"
        NotificationCenter.default.post(name: NSText.didChangeNotification, object: a.sqlTextViewForTesting)
        a.saveNow()
        b.saveNow()
        XCTAssertEqual(files.read(file), "select 1")
    }

    private func outputView(_ log: OutputLog) -> OutputView {
        _ = NSApplication.shared
        let v = OutputView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        v.reload(log)
        return v
    }

    func testOutputViewAppendsIncrementallyAndMatchesFullRebuild() {
        let log = OutputLog()
        let v = outputView(log)
        for i in 0..<25 {
            log.append(i % 7 == 3 ? .failed(index: 0, message: "bad \(i)") : .info("line \(i)"))
            v.reload(log)
        }
        XCTAssertEqual(v.entryCountForTesting, 25)
        XCTAssertEqual(v.stringForTesting, outputView(log).stringForTesting)
    }

    func testOutputViewDropsLeadingLinesWhenLogTrims() {
        let log = OutputLog()
        let v = outputView(log)
        for i in 0..<(OutputLog.limit + 5) { log.append(.info("line \(i)")); v.reload(log) }
        XCTAssertEqual(v.entryCountForTesting, OutputLog.limit)
        XCTAssertTrue(v.stringForTesting.contains("line 5\n"))
        XCTAssertFalse(v.stringForTesting.contains("line 4\n"))
        XCTAssertEqual(v.stringForTesting, outputView(log).stringForTesting)
    }

    func testOutputViewHiddenRebuildsOnceWhenShownAndClearResets() {
        let log = OutputLog()
        let v = outputView(log)
        v.isHidden = true
        for i in 0..<5 { log.append(.info("hidden \(i)")); v.reload(log) }
        XCTAssertEqual(v.entryCountForTesting, 0)
        v.isHidden = false
        XCTAssertEqual(v.entryCountForTesting, 5)
        log.clear(); log.append(.info("fresh")); v.reload(log)
        XCTAssertEqual(v.entryCountForTesting, 1)
        XCTAssertTrue(v.stringForTesting.contains("fresh"))
    }

    func testCancelAndReadOnlyLogged() async {
        let console = makeOutputConsole(sql: "select 1")
        console.cancelForTesting()
        XCTAssertEqual(console.outputLog.entries.last?.text, "Cancelled.")
        XCTAssertEqual(console.outputLog.entries.last?.severity, .info)

        let ro = makeOutputConsole(sql: "delete from t where id = 1", readOnly: true)
        ro.run(script: false)
        let last = ro.outputLog.entries.last
        XCTAssertEqual(last?.severity, .error)
        XCTAssertEqual(last?.text, "Connection \"fake\" is read-only; refusing DELETE.")
        XCTAssertEqual(ro.selectedResultsTabForTesting, "Output")
    }

    func testClearEmptiesOutput() async {
        let console = makeOutputConsole(sql: "select 1")
        console.run(script: true)
        await console.waitForRunForTesting()
        XCTAssertFalse(console.outputTextsForTesting.isEmpty)
        console.clearOutputForTesting()
        XCTAssertTrue(console.outputLog.entries.isEmpty)
        XCTAssertTrue(console.outputTextsForTesting.isEmpty)
    }

    func testClickingStatementSelectsItInEditor() async {
        let console = makeOutputConsole(sql: "select 1;\nselect 22;")
        console.run(script: true)
        await console.waitForRunForTesting()
        console.showOutputForTesting()
        let tv = console.sqlTextViewForTesting
        let stmt = console.outputLog.entries[2].statementSQL ?? ""
        XCTAssertTrue(stmt.hasPrefix("select 22"))
        console.clickOutputEntryForTesting(2)
        XCTAssertEqual(tv.selectedRange, (tv.string as NSString).range(of: stmt))
        XCTAssertGreaterThan(tv.selectedRange.length, 0)
        // Edited since the run: no longer matches, selection stays.
        tv.string = "select 3;"
        tv.setSelectedRange(NSRange(location: 2, length: 0))
        console.clickOutputEntryForTesting(2)
        XCTAssertEqual(tv.selectedRange, NSRange(location: 2, length: 0))
    }
}
