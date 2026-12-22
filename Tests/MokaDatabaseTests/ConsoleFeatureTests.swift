import AppKit
import XCTest
import MokaCore
@testable import MokaDatabase

/// `:name` and `?` in a statement.
final class QueryParameterTests: XCTestCase {
    private func names(_ sql: String, marks: Bool = true) -> [String] { QueryParameters.names(in: [sql], questionMarks: marks) }

    func testFindsTheParameters() {
        XCTAssertEqual(names("SELECT * FROM t WHERE a = :a AND b IN (:b, :a) AND c = ?"), ["a", "b", "1"])
        XCTAssertEqual(names("SELECT ? , ?"), ["1", "2"])
        XCTAssertEqual(names("SELECT a ? b FROM t WHERE x = :x", marks: false), ["x"])
    }

    func testLeavesAloneWhatOnlyLooksLikeOne() {
        for sql in ["SELECT ':a', \"?\", `:b` -- :c ?", "SELECT '10:30:00'", "SET @n := 1", "SELECT a::Int32", "SELECT {id:UInt32}", "SELECT 1 /* :x */",
                    "CREATE PROCEDURE p() BEGIN SELECT :a; END", "SELECT x ? y : z"] {
            XCTAssertEqual(names(sql, marks: false), [], sql)
        }
        XCTAssertEqual(names("SELECT ':a', \"?\", `:b` -- :c ?"), [])
    }

    func testAValueIsAlwaysOneValue() {
        for same in ["12", "-3.5", "1e5", "NULL", "null", "TRUE", "'quoted'", "0xCAFE"] { XCTAssertEqual(QueryParameters.literal(same), same) }
        XCTAssertEqual(QueryParameters.literal("it's"), "'it\\'s'")
        XCTAssertEqual(QueryParameters.literal("1; DROP TABLE t"), "'1; DROP TABLE t'")
        XCTAssertEqual(QueryParameters.literal("'a' OR 1=1"), "'\\'a\\' OR 1=1'")
        XCTAssertEqual(QueryParameters.literal("2024-01-02"), "'2024-01-02'")
        XCTAssertEqual(QueryParameters.literal(""), "''")
    }

    func testFillsThemIn() {
        let sql = "SELECT 'ñ :a' AS é, :a, :ab, ? -- :a"
        XCTAssertEqual(QueryParameters.fill(sql, with: ["a": "1", "ab": "x", "1": "NULL"], questionMarks: true), "SELECT 'ñ :a' AS é, 1, 'x', NULL -- :a")
    }
}

final class ExplainPlanTests: XCTestCase {
    func testMySQLPlansInWords() {
        let plan = QueryResult(columns: ["id", "select_type", "table", "partitions", "type", "possible_keys", "key", "key_len", "ref", "rows", "filtered", "Extra"],
                               rows: [["1", "SIMPLE", "o", nil, "ALL", nil, nil, nil, nil, "1200", "10.00", "Using where"],
                                      ["2", "SUBQUERY", "u", nil, "eq_ref", "PRIMARY", "PRIMARY", "4", "o.user_id", "1", "33.33", nil]])
        let r = ExplainPlan.readable(plan)
        XCTAssertEqual(r.columns, ["Step", "Table", "How It Is Read", "Index", "Possible Indexes", "Rows to Read", "Rows Kept", "Notes"])
        XCTAssertEqual(r.rows, [["1", "o", "Full table scan", "", "", "1200", "10%", "Using where"],
                                ["2", "u (subquery)", "Unique lookup, one row each", "PRIMARY", "PRIMARY", "1", "33.33%", ""]])
    }
    func testOtherPlansAsTheyCome() {
        let text = QueryResult(columns: ["explain"], rows: [["Expression"], ["  ReadFromMergeTree"]])
        XCTAssertEqual(ExplainPlan.readable(text).rows, text.rows)
    }
}

/// What a console offers around its results: more rows, whole exports, keys, plans, parameters and history.
@MainActor
final class ConsoleFeatureTests: XCTestCase {
    private var service: DatabaseService!
    private var config: ConnectionConfig!
    private var opened: [ScriptedConnection] = []
    private var suite = ""

    override func setUp() async throws {
        suite = "moka-db-tests-\(UUID().uuidString)"
        DatabaseLayout.defaults = UserDefaults(suiteName: suite)!
    }
    override func tearDown() async throws {
        DatabaseLayout.defaults.removePersistentDomain(forName: suite)
        DatabaseLayout.defaults = .standard
        DatabasePrompts.answerForTesting = nil
        DatabasePrompts.valuesForTesting = nil
        GridLinks.fileForTesting = nil
    }

    private func console(_ sql: String, kind: DatabaseKind = .mysql, readOnly: Bool = false) -> ConsoleView {
        config = ConnectionConfig(name: "db", kind: kind, database: "shop", readOnly: readOnly)
        service = DatabaseService(store: DBTest.store([config], in: self))
        opened = []
        service.connectForTesting = { [unowned self] cfg in
            let c = ScriptedConnection(cfg)
            c.tableColumns["orders"] = [ColumnInfo(name: "id", type: "int", nullable: false, key: "PRI"), ColumnInfo(name: "user_id", type: "int")]
            c.tableIndexes["orders"] = [IndexInfo(name: "PRIMARY", columns: ["id"], unique: true)]
            c.keys["orders"] = [ForeignKey(name: "fk", database: "shop", table: "orders", columns: ["user_id"], referencedDatabase: "shop", referencedTable: "users", referencedColumns: ["id"])]
            c.answer = { [unowned c] sql in
                switch SQLText.firstKeyword(sql) {
                case "select":
                    let n = min(c.limits.last ?? 0, 1800)
                    return QueryResult(columns: ["id", "user_id"], columnTypes: ["int", "int"], rows: (0..<n).map { [String($0), "7"] }, truncated: n < 1800)
                case "explain":
                    return QueryResult(columns: ["id", "select_type", "table", "type", "rows"], rows: [["1", "SIMPLE", "orders", "ALL", "1800"]])
                default: return QueryResult(affectedRows: 0, message: "OK")
                }
            }
            self.opened.append(c)
            return c
        }
        let v = ConsoleView(service: service, settings: AppSettings(), connectionID: config.id, database: nil, initialSQL: sql)
        DBTest.host(v, in: self)
        return v
    }
    private func run(_ c: ConsoleView, _ sql: String? = nil) async {
        if let sql { c.sqlTextViewForTesting.string = sql }
        c.run(script: true)
        await c.waitForRunForTesting()
    }
    /// The user's statements, without what the metadata session asks for.
    private var executed: [String] { opened.flatMap(\.executed) }

    func testLoadsMoreRowsUntilThereAreNoMore() async {
        let c = console("select * from orders")
        await run(c)
        XCTAssertEqual(c.gridForTesting.result.rows.count, 500)
        XCTAssertTrue(c.gridForTesting.loadMoreShownForTesting)
        for expected in [1000, 1800] {
            c.gridForTesting.onLoadMore?()
            await c.waitForRunForTesting()
            XCTAssertEqual(c.gridForTesting.result.rows.count, expected)
        }
        XCTAssertFalse(c.gridForTesting.loadMoreShownForTesting)
        XCTAssertEqual(service.store.history(for: config.id).count, 1, "it is the same query")
    }

    func testTheStatementAtTheCursorAndTheErrorAreMarked() async {
        let c = console("select 1;\nselect 2;\n\nselect nme from orders;")
        let tv = c.sqlTextViewForTesting
        tv.setSelectedRange(NSRange(location: 12, length: 0))
        XCTAssertEqual(c.statementMarkForTesting, "select 2")
        await run(c)
        opened.forEach { conn in
            let usual = conn.answer
            conn.answer = { if $0.contains("nme") { throw DatabaseError.message("Unknown column 'nme' in 'field list'") }; return try usual($0) }
        }
        XCTAssertNil(c.errorMarkForTesting)
        await run(c)
        XCTAssertEqual(c.errorMarkForTesting, "nme@28")
        // Typing takes the mark away, and moves the other one with the text.
        tv.insertText("-- a\n", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertNil(c.errorMarkForTesting)
        XCTAssertEqual(c.statementMarkForTesting, "select 2")
        // Only the statement at the cursor runs: the place is counted from the start of the script.
        tv.setSelectedRange(NSRange(location: (tv.string as NSString).range(of: "nme").location, length: 0))
        c.run(script: false)
        await c.waitForRunForTesting()
        XCTAssertEqual(c.errorMarkForTesting, "nme@33")
    }

    func testWhatMayWriteIsNeverRunAgainByItself() async {
        let c = console("select 1")
        await run(c)
        opened.forEach { $0.answer = { _ in QueryResult(columns: ["a"], rows: [["1"]], truncated: true) } }
        await run(c, "call report()")
        XCTAssertEqual(c.gridForTesting.result.rows, [["1"]])
        XCTAssertFalse(c.gridForTesting.loadMoreShownForTesting)
        XCTAssertNil(c.gridForTesting.onExportAll)
    }

    func testExportsEveryRowOfTheQuery() async throws {
        let c = console("select * from orders")
        await run(c)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("moka-\(UUID().uuidString).csv")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        GridLinks.fileForTesting = url
        c.gridForTesting.onExportAll?(.csv)
        await c.waitForRunForTesting()
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isNewline).count, 1801)
        XCTAssertEqual(c.statusTextForTesting, "Exported 1800 rows to \(url.lastPathComponent)")
        XCTAssertEqual(c.gridForTesting.result.rows.count, 500, "the grid stays as it was")
    }

    func testFollowsAForeignKeyAlsoOnReadOnlyConnections() async {
        let c = console("select * from orders", readOnly: true)
        var went: [(TableSource, String)] = []
        c.onOpenTable = { went.append(($0, $1)) }
        await run(c)
        XCTAssertFalse(c.gridForTesting.isEditable)
        let item = c.gridForTesting.menu(forCell: GridCellID(row: 0, col: 1)).items.first { $0.title.hasPrefix("Go to Row in") }
        _ = item?.target?.perform(item?.action)
        XCTAssertEqual(went.map(\.0.table), ["users"])
        XCTAssertEqual(went.map(\.1), ["`id` = '7'"])
        await run(c, "select o.id, u.id from orders o join users u on u.id = o.user_id")
        XCTAssertNil(c.gridForTesting.foreignKey, "a result of two tables has no keys to follow")
    }

    func testAProcedureShowsAllItsResults() async {
        let c = console("call report()")
        await run(c, "select 1")
        opened.forEach { conn in
            conn.answer = { _ in
                var last = QueryResult(columns: ["b"], rows: [["2"]])
                last.earlier = [QueryResult(columns: ["a"], rows: [["1"]])]
                return last
            }
        }
        await run(c, "call report()")
        XCTAssertEqual(c.resultTitlesForTesting, ["Result 1", "Result 2", "Output"])
        XCTAssertEqual(c.gridForTesting.result.columns, ["b"])
    }

    func testExplainShowsThePlanAndRunsNothing() async {
        let c = console("delete from orders where id = 1; select 2")
        c.sqlTextViewForTesting.setSelectedRange(NSRange(location: 3, length: 0))
        c.explain()
        await c.waitForRunForTesting()
        XCTAssertEqual(executed, ["EXPLAIN delete from orders where id = 1"])
        XCTAssertEqual(c.gridForTesting.result.columns.prefix(3), ["Step", "Table", "How It Is Read"])
        XCTAssertEqual(c.gridForTesting.result.rows.first?[2], "Full table scan")
        XCTAssertTrue(service.store.history(for: config.id).isEmpty)
        c.sqlTextViewForTesting.string = "create table x (id int)"
        c.explain()
        await c.waitForRunForTesting()
        XCTAssertEqual(executed.count, 1)
        XCTAssertTrue(c.statusTextForTesting.hasPrefix("Put the cursor in one"))
    }

    func testAsksForParametersAndRemembersThem() async {
        let c = console("select * from orders where id = :id and name = :name")
        var asked: [[String]] = []
        DatabasePrompts.valuesForTesting = { names in asked.append(names.map { "\($0.name)=\($0.initial)" }); return ["5", "it's"] }
        await run(c)
        XCTAssertEqual(executed, ["select * from orders where id = 5 and name = 'it\\'s'"])
        XCTAssertEqual(service.store.history(for: config.id).map(\.sql), ["select * from orders where id = :id and name = :name"], "the history has what was typed")
        await run(c)
        XCTAssertEqual(asked, [[":id=", ":name="], [":id=5", ":name=it's"]])
        DatabasePrompts.valuesForTesting = { _ in nil }
        await run(c)
        XCTAssertEqual(executed.count, 2)
        XCTAssertEqual(c.statusTextForTesting, "Cancelled.")
    }

    func testMoreRowsOfAQueryWithParametersDoNotAskAgain() async {
        let c = console("select * from orders where user_id = :id")
        var asked = 0
        DatabasePrompts.valuesForTesting = { _ in asked += 1; return ["5"] }
        await run(c)
        c.gridForTesting.onLoadMore?()
        await c.waitForRunForTesting()
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(executed.filter { $0.hasPrefix("select") }, Array(repeating: "select * from orders where user_id = 5", count: 2))
    }

    func testARunThatChangesTablesTellsTheTree() async {
        let c = console("select 1")
        var told: [UUID] = []
        service.onSchemaChange = { told.append($0) }
        await run(c)
        XCTAssertEqual(told, [])
        service.schema(for: config.id).setTables([TableInfo(name: "old")], in: "shop")
        DatabasePrompts.answerForTesting = { _ in .confirm }
        await run(c, "create table a (id int); insert into a values (1); drop table old")
        XCTAssertEqual(told, [config.id])
        XCTAssertFalse(service.schema(for: config.id).tables(in: "shop").contains { $0.name == "old" })
    }

    func testAnUpdateLeavesTheLastResultOnScreen() async {
        let c = console("select * from orders")
        await run(c)
        await run(c, "update orders set user_id = 1 where id = 1")
        XCTAssertEqual(c.gridForTesting.result.rows.count, 500)
    }

    // MARK: History

    func testSearchesTheHistory() {
        let entries = [QueryHistoryEntry(sql: "select * from orders"), QueryHistoryEntry(sql: "UPDATE users SET a = 1", database: "shop", failed: true), QueryHistoryEntry(sql: "select 2")]
        let sheet = HistorySheet(entries: entries)
        XCTAssertEqual(sheet.shown.count, 3)
        XCTAssertEqual(sheet.previewForTesting, "select * from orders")
        sheet.searchForTesting("USERS update")
        XCTAssertEqual(sheet.shown.map(\.sql), ["UPDATE users SET a = 1"])
        var picked: [String] = []
        sheet.onPick = { picked.append($0.sql) }
        sheet.pickForTesting()
        XCTAssertEqual(picked, ["UPDATE users SET a = 1"])
        sheet.searchForTesting("nothing like it")
        XCTAssertEqual(sheet.previewForTesting, "")
        sheet.pickForTesting()
        XCTAssertEqual(picked.count, 1)
    }
}

/// The tree beside the consoles.
@MainActor
final class ConnectionTreeTests: XCTestCase {
    private let config = ConnectionConfig(name: "Shop", kind: .mysql)
    private var conn: ScriptedConnection!
    private var refuses = false
    private var suite = ""

    override func setUp() async throws {
        suite = "moka-db-tests-\(UUID().uuidString)"
        DatabaseLayout.defaults = UserDefaults(suiteName: suite)!
    }
    override func tearDown() async throws {
        DatabaseLayout.defaults.removePersistentDomain(forName: suite)
        DatabaseLayout.defaults = .standard
    }

    private func panel() -> DatabasePanel {
        conn = ScriptedConnection(config)
        conn.databaseNames = ["shop", "logs"]
        conn.tableList = ["shop": [TableInfo(name: "orders"), TableInfo(name: "users")], "logs": [TableInfo(name: "entries")]]
        conn.tableColumns["orders"] = [ColumnInfo(name: "id", type: "int", key: "PRI"), ColumnInfo(name: "user_id", type: "int")]
        conn.tableIndexes["orders"] = [IndexInfo(name: "PRIMARY", columns: ["id"], unique: true)]
        conn.keys["orders"] = [ForeignKey(name: "fk_user", database: "shop", table: "orders", columns: ["user_id"], referencedDatabase: "shop", referencedTable: "users", referencedColumns: ["id"])]
        conn.triggerList = [TriggerInfo(name: "stamp", table: "orders", event: "BEFORE INSERT"), TriggerInfo(name: "other", table: "users", event: "AFTER DELETE")]
        conn.routineList = [RoutineInfo(name: "close_orders", kind: .procedure), RoutineInfo(name: "nightly", kind: .event)]
        let p = DatabasePanel(store: DBTest.store([config], in: self), projectRoot: nil, settings: AppSettings())
        p.serviceForTesting.connectForTesting = { [unowned self] _ in
            if self.refuses { throw DatabaseError.message("Refused.") }
            return self.conn
        }
        DBTest.host(p, size: NSSize(width: 1200, height: 800), in: self)
        return p
    }
    private func expand(_ tree: ConnectionTreeView, _ name: String, until shown: String) async {
        tree.expandForTesting(name)
        await DBTest.until { tree.rowNamesForTesting.contains(shown) }
        XCTAssertTrue(tree.rowNamesForTesting.contains(shown), "\(shown) in \(tree.rowNamesForTesting)")
    }

    func testShowsWhatATableAndASchemaHave() async {
        let tree = panel().treeForTesting
        await expand(tree, "Shop", until: "shop")
        await expand(tree, "shop", until: "Routines")
        await expand(tree, "orders", until: "Triggers")
        for folder in ["Indexes", "Foreign Keys", "Triggers", "Routines", "Events"] { tree.expandForTesting(folder) }
        XCTAssertEqual(tree.rowNamesForTesting, ["Shop", "shop", "orders", "id", "user_id", "Indexes", "PRIMARY", "Foreign Keys", "fk_user", "Triggers", "stamp",
                                                 "users", "Routines", "close_orders", "Events", "nightly", "logs"])
    }

    func testOpensWhatIsDoubleClicked() async {
        let p = panel(), tree = p.treeForTesting
        await expand(tree, "Shop", until: "shop")
        await expand(tree, "shop", until: "Routines")
        await expand(tree, "orders", until: "Foreign Keys")
        tree.expandForTesting("Foreign Keys"); tree.expandForTesting("Routines")
        tree.doubleClickForTesting("orders")
        XCTAssertEqual((p.contentForTesting(p.panes.current!) as? TableDataView)?.source.table, "orders")
        tree.doubleClickForTesting("fk_user")
        XCTAssertEqual((p.contentForTesting(p.panes.current!) as? TableDataView)?.source.table, "users")
        tree.doubleClickForTesting("close_orders")
        XCTAssertTrue(p.contentForTesting(p.panes.current!) is DefinitionView)
        XCTAssertEqual(p.panes.all.count, 3)
        XCTAssertEqual(p.openConsoleCountForTesting, 0, "none of them needs a console")
    }

    func testAStatementForATableIsWrittenAndNotRun() async {
        let p = panel(), tree = p.treeForTesting
        await expand(tree, "Shop", until: "shop")
        await expand(tree, "shop", until: "orders")
        let menu = tree.menuForTesting("orders")
        let sub = menu.items.first { $0.title == "Generate SQL" }?.submenu
        XCTAssertEqual(sub?.items.map(\.title), ["SELECT", "INSERT", "UPDATE", "DELETE", "Rename Table", "Truncate Table", "Drop Table"])
        let drop = sub!.items.last!
        _ = drop.target?.perform(drop.action)
        await DBTest.until { p.openConsoleCountForTesting == 1 }
        await DBTest.settle()
        XCTAssertEqual(p.consolesForTesting.first?.sqlText, "DROP TABLE orders;\n")
        XCTAssertFalse(conn.executed.contains { $0.contains("DROP") })
    }

    func testAChangedSchemaIsReadAgainAndStaysOpen() async {
        let p = panel(), tree = p.treeForTesting
        await expand(tree, "Shop", until: "shop")
        await expand(tree, "shop", until: "Routines")
        await expand(tree, "orders", until: "user_id")
        conn.tableList["shop"]?.append(TableInfo(name: "zones"))
        conn.tableColumns["orders"]?.append(ColumnInfo(name: "note", type: "text"))
        p.serviceForTesting.schemaChanged(config.id)
        await DBTest.until { tree.rowNamesForTesting.contains("zones") && tree.rowNamesForTesting.contains("note") }
        XCTAssertTrue(tree.rowNamesForTesting.contains("zones"))
        XCTAssertTrue(tree.rowNamesForTesting.contains("note"), "the open table is still open")
        XCTAssertFalse(tree.rowNamesForTesting.contains("entries"), "what was closed stays closed")
    }

    func testTheFilterFollowsWhatIsLoaded() async {
        let tree = panel().treeForTesting
        await expand(tree, "Shop", until: "shop")
        await expand(tree, "shop", until: "Routines")
        tree.filterText = "ord"
        XCTAssertEqual(tree.rowNamesForTesting.filter { ["orders", "users", "Routines", "Events"].contains($0) }, ["orders", "Routines"])
        tree.filterText = "entr"
        XCTAssertFalse(tree.rowNamesForTesting.contains("orders"))
        tree.filterText = ""
        XCTAssertTrue(tree.rowNamesForTesting.contains("users"))
    }

    func testConnectWorksAfterAFailedConnect() async {
        let tree = panel().treeForTesting
        refuses = true
        tree.expandForTesting("Shop")
        await DBTest.until { tree.rowNamesForTesting.contains { $0.hasPrefix("Error") } }
        refuses = false
        let item = tree.menuForTesting("Shop").items.first { $0.title == "Connect" }!
        _ = item.target?.perform(item.action, with: item)
        await DBTest.until { tree.rowNamesForTesting.contains("shop") }
        XCTAssertTrue(tree.rowNamesForTesting.contains("shop"), "\(tree.rowNamesForTesting)")
    }

    func testAReadOnlySourceOffersNoImport() async {
        let p = panel(), tree = p.treeForTesting
        await expand(tree, "Shop", until: "shop")
        await expand(tree, "shop", until: "orders")
        XCTAssertTrue(tree.menuForTesting("orders").items.contains { $0.title == "Import from CSV…" })
        var c = config
        c.readOnly = true
        p.serviceForTesting.store.upsert(c)
        XCTAssertFalse(tree.menuForTesting("orders").items.contains { $0.title == "Import from CSV…" })
    }
}
