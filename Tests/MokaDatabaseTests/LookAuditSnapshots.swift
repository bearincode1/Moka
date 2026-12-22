import XCTest
import AppKit
import SwiftUI
import MokaCore
@testable import MokaDatabase

/// Renders the Database dialogs that have no snapshot of their own, for reviewing the look. Asserts nothing about pixels.
@MainActor
final class LookAuditSnapshots: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MOKA_SNAPSHOT_DIR"] != nil,
                          "writes pictures for review and checks nothing: set MOKA_SNAPSHOT_DIR to run it")
    }

    static let variants: [(tag: String, dark: Bool, roast: Bool)] = [("dark-roast", true, true), ("light-roast", false, true), ("moka-dark", true, false)]

    private func settle(_ view: NSView?) {
        for _ in 0..<6 { RunLoop.current.run(until: Date().addingTimeInterval(0.05)); view?.layoutSubtreeIfNeeded() }
    }

    private func shoot(_ view: NSView, _ size: NSSize, dark: Bool, _ name: String) {
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        w.contentView = view
        settle(view)
        ViewSnapshot.write(view, size: size, dark: dark, name: name)
        w.contentView = nil
        w.close()
    }

    /// Presents a sheet on a scratch window and snapshots its content view.
    private func shootSheet(dark: Bool, _ name: String, present: (NSWindow) -> Void) {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        present(w)
        settle(w.attachedSheet?.contentView)
        if let sheet = w.attachedSheet, let content = sheet.contentView {
            sheet.appearance = w.appearance
            settle(content)
            ViewSnapshot.write(content, size: content.frame.size, dark: dark, name: name)
            w.endSheet(sheet)
        } else { XCTFail("no sheet for \(name)") }
        w.close()
    }

    func testDatabaseDialogs() {
        for v in Self.variants {
            RoastTestTheme.with(dark: v.dark, roast: v.roast) {
                shoot(DataSourceChooserView(), NSSize(width: 420, height: 420), dark: v.dark, "audit-db-chooser-\(v.tag)")

                let config = ConnectionConfig(id: UUID(), name: "local", kind: .mysql, host: "127.0.0.1", port: 3306, user: "root",
                                              database: "shop", useTLS: false, tlsVerify: true, ssh: nil, readOnly: false, color: nil)
                let editor = ConnectionEditorController(model: ConnectionEditorModel(config: config, password: nil), onSave: {}, onCancel: {})
                shoot(editor.view, NSSize(width: 540, height: 700), dark: v.dark, "audit-db-connection-\(v.tag)")

                let filter = SchemaFilterSheet(connectionName: "local", schemas: ["shop", "shop_test", "analytics", "mysql"], selected: ["shop"])
                shootSheet(dark: v.dark, "audit-db-schemafilter-\(v.tag)") { filter.present(in: $0) }
            }
        }
    }

    /// The results grid with its search bar, and the explorer window with the SQL assistant beside it.
    func testResultsGridAndAssistant() async {
        _ = NSApplication.shared
        DatabaseWindowController.orderFront = false
        defer { DatabaseWindowController.orderFront = true }
        for v in Self.variants {
            RoastTestTheme.with(dark: v.dark, roast: v.roast) {
                let grid = ResultsGridView(frame: NSRect(x: 0, y: 0, width: 760, height: 300))
                grid.show(QueryResult(columns: ["id", "name", "email"],
                                      rows: [["1", "Alice", "alice@example.test"], ["2", "Bob", nil], ["3", "Carol", "carol@example.test"]]))
                shoot(grid, NSSize(width: 760, height: 300), dark: v.dark, "audit-db-grid-\(v.tag)")

                let columns = [ColumnInfo(name: "id", type: "int", nullable: false, key: "PRI", isAutoIncrement: true), ColumnInfo(name: "name", type: "varchar(40)"),
                               ColumnInfo(name: "payload", type: "json"), ColumnInfo(name: "total", type: "decimal(8,2)")]
                let edited = ResultsGridView(frame: NSRect(x: 0, y: 0, width: 1000, height: 300))
                edited.show(QueryResult(columns: columns.map(\.name), columnTypes: columns.map(\.type),
                                        rows: (1...9).map { ["\($0)", $0 == 3 ? nil : "Name \($0)", #"{"a":[1,2,{"b":"c"}],"n":\#($0)}"#, "\($0 * 7).50"] }),
                            editing: .editable(EditableTable(database: "shop", table: "people", columns: columns, keyColumns: ["id"])))
                edited.setPendingForTesting(row: 1, col: 1, to: .text("Changed"))
                edited.selectRowsForTesting([3])
                edited.deleteSelectedRows()
                edited.selectRowsForTesting([0])
                edited.duplicateSelectedRows()
                edited.toggleSort(3)
                edited.showValuePane(true)
                edited.dataGridForTesting.select { $0.select(GridCellID(row: 5, col: 2)); $0.extend(to: GridCellID(row: 6, col: 3)) }
                shoot(edited, NSSize(width: 1000, height: 300), dark: v.dark, "audit-db-grid-edited-\(v.tag)")
                edited.showValuePane(false)

                let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                let store = ConnectionStore(fileURL: dir.appendingPathComponent("db.json"))
                let cfg = ConnectionConfig(name: "offline", kind: .clickhouse, host: "127.0.0.1", port: 1)
                store.upsert(cfg)
                let controller = DatabaseWindowController.controller(store: store, projectRoot: nil, settings: AppSettings(), title: "Explorer \(v.tag)")
                controller.panel.openConsoleFile(store.consoleFiles.create(connection: cfg.id, database: nil, sql: "SELECT 12;\nSELECT 99;"))
                if let root = controller.window?.contentView {
                    controller.window?.appearance = NSAppearance(named: v.dark ? .darkAqua : .aqua)
                    settle(root)
                    ViewSnapshot.write(root, size: root.frame.size, dark: v.dark, name: "audit-db-window-\(v.tag)")
                }
                try? FileManager.default.removeItem(at: dir)
            }
            await DatabaseWindowController.closeAll()
        }
    }

    /// The table view beside the tree, a query plan, a definition, and the history.
    func testTableViewTreeAndHistory() async {
        let suite = "moka-db-looks-\(UUID().uuidString)"
        DatabaseLayout.defaults = UserDefaults(suiteName: suite)!
        defer { DatabaseLayout.defaults.removePersistentDomain(forName: suite); DatabaseLayout.defaults = .standard }
        let config = ConnectionConfig(name: "Shop", kind: .mysql, color: "red"), size = NSSize(width: 1200, height: 720)
        let panel = DatabasePanel(store: DBTest.store([config], in: self), projectRoot: nil, settings: AppSettings())
        panel.serviceForTesting.connectForTesting = { cfg in
            let c = ScriptedConnection(cfg)
            c.databaseNames = ["shop"]
            c.tableList = ["shop": [TableInfo(name: "orders", rowsEstimate: 1200), TableInfo(name: "users")]]
            c.tableColumns["orders"] = [ColumnInfo(name: "id", type: "int", nullable: false, key: "PRI", isAutoIncrement: true), ColumnInfo(name: "user_id", type: "int"), ColumnInfo(name: "note", type: "text")]
            c.tableIndexes["orders"] = [IndexInfo(name: "PRIMARY", columns: ["id"], unique: true), IndexInfo(name: "by_user", columns: ["user_id"], unique: false)]
            c.keys["orders"] = [ForeignKey(name: "fk", database: "shop", table: "orders", columns: ["user_id"], referencedDatabase: "shop", referencedTable: "users", referencedColumns: ["id"], rules: "ON DELETE CASCADE")]
            c.triggerList = [TriggerInfo(name: "stamp", table: "orders", event: "BEFORE INSERT")]
            c.routineList = [RoutineInfo(name: "close_orders", kind: .procedure), RoutineInfo(name: "total", kind: .function, returns: "decimal(8,2)")]
            c.answer = { sql in
                if sql.hasPrefix("EXPLAIN") { return QueryResult(columns: ["id", "select_type", "table", "type", "key", "rows", "filtered", "Extra"], rows: [["1", "SIMPLE", "orders", "ALL", nil, "1200", "10.00", "Using where"]]) }
                return QueryResult(columns: ["id", "user_id", "note"], columnTypes: ["int", "int", "text"], rows: (1...500).map { ["\($0)", "\($0 % 7)", $0 % 5 == 0 ? nil : "Note \($0)"] }, truncated: true)
            }
            return c
        }
        DBTest.host(panel, size: size, in: self)
        let tree = panel.treeForTesting
        for (row, shown) in [("Shop", "shop"), ("shop", "Routines"), ("orders", "Triggers")] {
            tree.expandForTesting(row)
            await DBTest.until { tree.rowNamesForTesting.contains(shown) }
        }
        for f in ["Indexes", "Foreign Keys", "Triggers", "Routines"] { tree.expandForTesting(f) }
        let table = panel.openTable(TableSource(connection: config.id, database: "shop", table: "orders"), condition: "user_id > 1", order: "id")
        await table.waitForTesting()
        panel.openConsole(connection: config.id, database: "shop", sql: "SELECT *\nFROM orders\nWHERE note = :note;")
        guard let console = panel.consolesForTesting.first else { return XCTFail("no console") }
        DatabasePrompts.valuesForTesting = { _ in ["a"] }
        defer { DatabasePrompts.valuesForTesting = nil }
        console.explain()
        await console.waitForRunForTesting()
        let entries = [QueryHistoryEntry(sql: "SELECT * FROM orders WHERE note = :note", database: "shop"), QueryHistoryEntry(sql: "UPDATE users SET a = 1", database: "shop", failed: true)]
        for v in Self.variants {
            RoastTestTheme.with(dark: v.dark, roast: v.roast) {
                panel.window?.appearance = NSAppearance(named: v.dark ? .darkAqua : .aqua)
                panel.openTable(table.source)
                settle(panel)
                ViewSnapshot.write(panel, size: size, dark: v.dark, name: "audit-db-table-\(v.tag)")
                panel.showTabForTesting(of: console)
                settle(panel)
                ViewSnapshot.write(panel, size: size, dark: v.dark, name: "audit-db-plan-\(v.tag)")
                let history = HistorySheet(entries: entries)
                shootSheet(dark: v.dark, "audit-db-history-\(v.tag)") { history.present(in: $0) }
            }
        }
        panel.openDefinition(.init(connection: config.id, database: "shop", object: .routine(RoutineInfo(name: "close_orders", kind: .procedure))))
        if let v = panel.panes.current.flatMap({ panel.contentForTesting($0) }) as? DefinitionView { await v.waitForTesting() }
        RoastTestTheme.with(dark: true, roast: true) {
            panel.window?.appearance = NSAppearance(named: .darkAqua)
            settle(panel)
            ViewSnapshot.write(panel, size: size, dark: true, name: "audit-db-definition-dark-roast")
        }
    }
}
