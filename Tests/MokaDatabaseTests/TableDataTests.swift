import AppKit
import XCTest
import MokaCore
@testable import MokaDatabase

/// The query behind a page of a table.
final class TableQueryTests: XCTestCase {
    private var query = TableQuery(source: TableSource(connection: UUID(), database: "shop", table: "orders"))

    func testAPage() {
        query.condition = "WHERE id > 5; "
        query.order = "order by id desc"
        XCTAssertEqual(query.page, "SELECT * FROM `shop`.`orders`\nWHERE id > 5\nORDER BY id desc\nLIMIT 501")
        query.offset = 500
        XCTAssertTrue(query.page.hasSuffix("LIMIT 501 OFFSET 500"))
        XCTAssertEqual(query.count, "SELECT COUNT(*) FROM `shop`.`orders`\nWHERE id > 5")
        query.condition = "id > 6"
        XCTAssertEqual(query.offset, 0, "another condition starts at the first page")
    }

    func testOnlyAConditionAndAnOrder() {
        XCTAssertNil(query.problem)
        for bad in ["1 = 1; DELETE FROM orders", "name = 'a", "id IN (1, 2", "1) OR (1", "1 = 1 INTO OUTFILE '/tmp/x'"] {
            query.condition = bad
            XCTAssertNotNil(query.problem, bad)
        }
        query.condition = "note = 'a; b' AND (id > 1) -- why; not"
        XCTAssertNil(query.problem)
        XCTAssertEqual(SQLText.split(query.page).count, 1)
        XCTAssertTrue(SQLText.keywords(query.page).contains("limit"), "a comment does not swallow the limit")
    }

    func testSortsFromTheOrderAndBack() {
        let columns = ["id", "order", "name"]
        query.order = "`order` DESC, name"
        XCTAssertEqual(query.sorts(columns: columns), [GridSort(field: 1, ascending: false), GridSort(field: 2, ascending: true)])
        XCTAssertEqual(TableQuery.order(query.sorts(columns: columns), columns: columns), "`order` DESC, name")
        query.order = "LENGTH(name)"
        XCTAssertEqual(query.sorts(columns: columns), [])
    }

    func testFiltersByValue() {
        query.filter(column: "name", value: "it's", excludes: false)
        XCTAssertEqual(query.condition, "name = 'it\\'s'")
        query.filter(column: "state", value: "x", excludes: true)
        XCTAssertEqual(query.condition, "name = 'it\\'s' AND (state <> 'x' OR state IS NULL)")
        query.condition = "a = 1 OR b = 2"
        query.filter(column: "c", value: nil, excludes: false)
        XCTAssertEqual(query.condition, "(a = 1 OR b = 2\n) AND c IS NULL")
        XCTAssertNil(query.problem)
    }
}

/// The table view: loading, paging, sorting, filtering, editing and following keys.
@MainActor
final class TableDataTests: XCTestCase {
    private let mysql = ConnectionConfig(name: "Shop", kind: .mysql)
    private var opened: [ScriptedConnection] = []
    private var suite = ""
    /// All the rows of the pretend table.
    private var rowsOnServer = 1200

    override func setUp() async throws {
        suite = "moka-db-tests-\(UUID().uuidString)"
        DatabaseLayout.defaults = UserDefaults(suiteName: suite)!
    }
    override func tearDown() async throws {
        DatabaseLayout.defaults.removePersistentDomain(forName: suite)
        DatabaseLayout.defaults = .standard
        DatabasePrompts.answerForTesting = nil
        GridLinks.fileForTesting = nil
    }

    private func prepare(_ c: ScriptedConnection) {
        c.tableColumns["orders"] = [ColumnInfo(name: "id", type: "int", nullable: false, key: "PRI", isAutoIncrement: true), ColumnInfo(name: "user_id", type: "int"), ColumnInfo(name: "note", type: "text")]
        c.tableIndexes["orders"] = [IndexInfo(name: "PRIMARY", columns: ["id"], unique: true)]
        c.keys["orders"] = [ForeignKey(name: "fk", database: "shop", table: "orders", columns: ["user_id"], referencedDatabase: "shop", referencedTable: "users", referencedColumns: ["id"])]
        c.keysPointingAt["orders"] = [ForeignKey(name: "fk2", database: "shop", table: "lines", columns: ["order_id"], referencedDatabase: "shop", referencedTable: "orders", referencedColumns: ["id"])]
        c.answer = { [unowned self] sql in
            if sql.hasPrefix("SELECT COUNT(*)") { return QueryResult(columns: ["COUNT(*)"], rows: [[String(self.rowsOnServer)]]) }
            guard sql.hasPrefix("SELECT") else { return QueryResult(affectedRows: 1, message: "OK") }
            if sql.contains("broken") { throw DatabaseError.message("Unknown column 'broken'") }
            let words = sql.split(whereSeparator: \.isWhitespace).map(String.init)
            let limit = Int(words[words.lastIndex(of: "LIMIT")! + 1])! - 1
            let offset = words.lastIndex(of: "OFFSET").flatMap { Int(words[$0 + 1]) } ?? 0
            let rows = (offset..<max(offset, min(offset + limit, self.rowsOnServer))).map { [String($0), String($0 % 7), "n\($0)"] as [String?] }
            return QueryResult(columns: ["id", "user_id", "note"], columnTypes: ["int", "int", "text"], rows: rows, truncated: offset + limit < self.rowsOnServer)
        }
    }

    private func panel(_ config: ConnectionConfig? = nil) -> (DatabasePanel, TableSource) {
        let config = config ?? mysql
        let p = DatabasePanel(store: DBTest.store([config], in: self), projectRoot: nil, settings: AppSettings())
        p.serviceForTesting.connectForTesting = { [weak self] cfg in
            let c = ScriptedConnection(cfg)
            self?.prepare(c)
            self?.opened.append(c)
            return c
        }
        DBTest.host(p, size: NSSize(width: 1200, height: 700), in: self)
        return (p, TableSource(connection: config.id, database: "shop", table: "orders"))
    }
    private func open(_ config: ConnectionConfig? = nil) async -> (DatabasePanel, TableDataView) {
        let (p, source) = panel(config)
        let v = p.openTable(source)
        await v.waitForTesting()
        return (p, v)
    }
    /// The statements that read the table, in order.
    private var reads: [String] { opened.flatMap(\.executed).filter { $0.hasPrefix("SELECT *") } }

    func testLoadsTheFirstPageAndMovesThroughThePages() async {
        let (_, v) = await open()
        XCTAssertEqual(v.grid.result.rows.count, 500)
        XCTAssertEqual(v.rangeForTesting, "1–500 of 500+")
        XCTAssertFalse(v.pagingForTesting.previous.isEnabled)
        v.pagingForTesting.next.performClick(nil)
        await v.waitForTesting()
        XCTAssertEqual(v.rangeForTesting, "501–1000 of 1000+")
        v.pagingForTesting.next.performClick(nil)
        await v.waitForTesting()
        XCTAssertEqual(v.rangeForTesting, "1001–1200 of 1200", "the last page tells the number of rows")
        XCTAssertFalse(v.pagingForTesting.next.isEnabled)
        v.pagingForTesting.first.performClick(nil)
        await v.waitForTesting()
        XCTAssertEqual(v.rangeForTesting, "1–500 of 1200")
        v.pagingForTesting.last.performClick(nil)
        await v.waitForTesting()
        XCTAssertEqual(v.query.offset, 1000)
    }

    func testTheLastPageCountsTheRowsFirst() async {
        let (_, v) = await open()
        v.pagingForTesting.last.performClick(nil)
        await v.waitForTesting()
        await DBTest.until { v.query.offset == 1000 && v.rangeForTesting.hasPrefix("1001") }
        XCTAssertEqual(v.rangeForTesting, "1001–1200 of 1200")
    }

    func testTheFieldsFilterAndSortOnTheServer() async {
        let (_, v) = await open()
        v.whereFieldForTesting.stringValue = "user_id = 3"
        v.orderFieldForTesting.stringValue = "id DESC"
        _ = v.control(v.whereFieldForTesting, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:)))
        await v.waitForTesting()
        XCTAssertTrue(reads.last!.contains("WHERE user_id = 3\nORDER BY id DESC"))
        XCTAssertEqual(v.grid.serverSort, [GridSort(field: 0, ascending: false)], "the header shows the sort")
    }

    func testHeaderAndCellsChangeTheFields() async {
        let (_, v) = await open()
        v.grid.toggleSort(2)
        await v.waitForTesting()
        XCTAssertEqual(v.orderFieldForTesting.stringValue, "note")
        v.grid.toggleSort(2)
        await v.waitForTesting()
        XCTAssertTrue(reads.last!.contains("ORDER BY note DESC"))
        let item = v.grid.menu(forCell: GridCellID(row: 1, col: 1)).items.first { $0.title == "Filter by This Value" }!
        _ = item.target?.perform(item.action)
        await v.waitForTesting()
        XCTAssertEqual(v.whereFieldForTesting.stringValue, "user_id = '1'")
        XCTAssertTrue(reads.last!.contains("WHERE user_id = '1'\nORDER BY note DESC"))
    }

    func testARefusedConditionKeepsTheRows() async {
        let (_, v) = await open()
        let before = reads.count
        v.show(condition: "1 = 1; DROP TABLE orders")
        await v.waitForTesting()
        XCTAssertEqual(reads.count, before, "nothing was sent")
        XCTAssertTrue(v.statusForTesting.contains("more than one statement"), v.statusForTesting)
        v.show(condition: "broken = 1")
        await v.waitForTesting()
        XCTAssertEqual(v.statusForTesting, "Unknown column 'broken'")
        XCTAssertEqual(v.grid.result.rows.count, 500)
        v.pagingForTesting.next.performClick(nil)
        await v.waitForTesting()
        XCTAssertEqual(v.rangeForTesting, "501–1000 of 1000+", "paging goes on with the rows on screen")
    }

    func testEditsAreSubmittedAndTheRowsLoadedAgain() async {
        let (_, v) = await open()
        XCTAssertTrue(v.grid.isEditable)
        v.grid.setPendingForTesting(row: 0, col: 2, to: .text("x"))
        XCTAssertEqual(v.unfinishedWork(), ["1 table change not submitted"])
        var asked = 0
        DatabasePrompts.answerForTesting = { _ in asked += 1; return .cancel }
        v.pagingForTesting.next.performClick(nil)
        await v.waitForTesting()
        XCTAssertEqual(asked, 1, "another page would discard the change")
        XCTAssertEqual(v.rangeForTesting, "1–500 of 500+")
        let before = reads.count
        v.grid.submit()
        await DBTest.until { self.reads.count > before && !v.grid.hasPendingChanges }
        XCTAssertTrue(opened.flatMap(\.executed).contains { $0.hasPrefix("UPDATE `shop`.`orders` SET `note` = 'x'") })
    }

    func testAReadOnlyConnectionFollowsKeysButDoesNotEdit() async {
        var config = mysql
        config.readOnly = true
        let (p, v) = await open(config)
        XCTAssertFalse(v.grid.isEditable)
        let item = v.grid.menu(forCell: GridCellID(row: 3, col: 1)).items.first { $0.title.hasPrefix("Go to Row in") }!
        _ = item.target?.perform(item.action)
        let users = p.contentForTesting(p.panes.current!) as? TableDataView
        XCTAssertEqual(users?.source.table, "users")
        XCTAssertEqual(users?.query.condition, "`id` = '3'")
    }

    func testRowsThatPointHere() async {
        let (p, v) = await open()
        await v.grid.findReferences(to: 4)
        let lines = p.contentForTesting(p.panes.current!) as? TableDataView
        XCTAssertEqual(lines?.source.table, "lines")
        XCTAssertEqual(lines?.query.condition, "`order_id` = '4'")
    }

    func testOpeningATableAgainShowsItsTab() async {
        let (p, v) = await open()
        XCTAssertTrue(p.openTable(v.source) === v)
        XCTAssertEqual(p.panes.all.count, 1)
        XCTAssertFalse(p.openTable(v.source, condition: "id = 1") === v, "other rows of it get a tab of their own")
        XCTAssertEqual(p.panes.all.count, 2)
    }

    func testTableTabsComeBackWithoutConnecting() async {
        let store = DBTest.store([mysql], in: self)
        func make() -> DatabasePanel {
            let p = DatabasePanel(store: store, projectRoot: nil, settings: AppSettings())
            p.serviceForTesting.connectForTesting = { [weak self] cfg in
                let c = ScriptedConnection(cfg)
                self?.prepare(c)
                self?.opened.append(c)
                return c
            }
            DBTest.host(p, in: self)
            return p
        }
        let first = make()
        await DBTest.settle()
        let v = first.openTable(TableSource(connection: mysql.id, database: "shop", table: "orders"))
        await v.waitForTesting()
        v.show(condition: "id > 10")
        await v.waitForTesting()
        opened = []
        let second = make()
        await DBTest.until { !second.panes.all.isEmpty }
        await DBTest.settle()
        let again = second.panes.current.flatMap { second.contentForTesting($0) } as? TableDataView
        XCTAssertEqual(again?.query.condition, "id > 10")
        XCTAssertTrue(opened.isEmpty, "a server is contacted when the user goes there")
        again?.shown()
        await again?.waitForTesting()
        XCTAssertEqual(again?.grid.result.rows.count, 500)
    }

    func testExportsEveryRowOfTheTable() async throws {
        let (_, v) = await open()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("moka-\(UUID().uuidString).csv")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        GridLinks.fileForTesting = url
        opened.forEach { $0.answer = { _ in QueryResult(columns: ["id"], columnTypes: ["int"], rows: (0..<3000).map { [String($0)] }) } }
        v.exportAll(.csv)
        await v.waitForTesting()
        XCTAssertEqual(v.statusForTesting, "Exported 3000 rows to \(url.lastPathComponent)")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isNewline).count, 3001)
        XCTAssertEqual(reads.last, "SELECT * FROM `shop`.`orders`", "without a limit")
    }

    // MARK: Import

    private let columns = [ColumnInfo(name: "id", type: "int", nullable: false, isAutoIncrement: true), ColumnInfo(name: "name", type: "varchar(20)"), ColumnInfo(name: "n", type: "int")]

    func testReadingACSV() {
        let source = TableSource(connection: UUID(), database: "d", table: "t")
        let csv = CSVImport(text: "Name,extra,n\n\"a, b\",x,1\n,y,\n\\N,z,abc\n", columns: columns)
        XCTAssertTrue(csv.hasHeader)
        XCTAssertEqual(csv.mapping(columns).map(\.column.name), ["name", "n"])
        XCTAssertEqual(csv.unknown(columns), ["extra"])
        let s = csv.statements(into: source, columns: columns)
        XCTAssertEqual(s.map(\.sql), ["INSERT INTO `d`.`t` (`name`, `n`) VALUES\n('a, b', 1),\n(NULL, NULL),\n(NULL, 'abc')"])
        var kept = csv
        kept.emptyIsNull = false
        XCTAssertTrue(kept.statements(into: source, columns: columns)[0].sql.contains("('', NULL)"))
        let bare = CSVImport(text: ";a;5\n;b;6", columns: columns)
        XCTAssertFalse(bare.hasHeader)
        XCTAssertEqual(bare.statements(into: source, columns: columns, batch: 1).map(\.rows), [1...1, 2...2])
        XCTAssertTrue(bare.statements(into: source, columns: columns)[0].sql.contains("(DEFAULT, 'a', 5)"))
    }

    func testAnImportIsAllOrNothing() async {
        let (_, v) = await open()
        let csv = CSVImport(text: "name,n\n" + (0..<1100).map { "r\($0),\($0)" }.joined(separator: "\n"), columns: columns)
        await v.add(csv, columns: columns)
        await v.waitForTesting()
        let ran = opened.flatMap(\.executed)
        XCTAssertEqual(ran.filter { $0.hasPrefix("INSERT") }.count, 3)
        XCTAssertLessThan(ran.firstIndex(of: "START TRANSACTION")!, ran.firstIndex(of: "COMMIT")!)
        XCTAssertTrue(v.statusForTesting.hasPrefix("Imported 1100 rows"), v.statusForTesting)
        // The second batch fails.
        var inserts = 0
        let c = opened.first { $0.executed.contains("COMMIT") }!
        let normal = c.answer
        c.answer = { sql in
            if sql.hasPrefix("INSERT") { inserts += 1; if inserts == 2 { throw DatabaseError.message("Duplicate entry.") } }
            return try normal(sql)
        }
        await v.add(csv, columns: columns)
        XCTAssertEqual(c.executed.last, "ROLLBACK")
        XCTAssertEqual(v.statusForTesting, "Rows 501–1000: Duplicate entry. Nothing was imported.")
    }

    // MARK: Definitions and the tree

    func testADefinitionOpensInAnEditorOnce() async {
        let (p, source) = panel()
        let routine = RoutineInfo(name: "p", kind: .procedure)
        p.openDefinition(.init(connection: source.connection, database: "shop", object: .routine(routine)))
        let v = p.contentForTesting(p.panes.current!) as! DefinitionView
        await v.waitForTesting()
        XCTAssertEqual(v.textForTesting, "CREATE PROCEDURE p() BEGIN SELECT 1; END")
        p.openDefinition(v.source)
        XCTAssertEqual(p.panes.all.count, 1)
        v.openInConsoleForTesting()
        let console = p.contentForTesting(p.panes.current!) as! ConsoleView
        XCTAssertEqual(SQLText.split(console.sqlText), ["CREATE PROCEDURE p() BEGIN SELECT 1; END"], "it runs as one statement")
    }

    func testStatementsWrittenForATable() {
        let c = [ColumnInfo(name: "id", type: "int", key: "PRI", isAutoIncrement: true), ColumnInfo(name: "order", type: "int"), ColumnInfo(name: "sum", type: "int", isGenerated: true)]
        XCTAssertEqual(SQLTemplate.insert.sql(table: "t", columns: c), "INSERT INTO t (`order`)\nVALUES (:order);\n")
        XCTAssertEqual(SQLTemplate.update.sql(table: "t", columns: c), "UPDATE t\nSET `order` = :order\nWHERE id = :id;\n")
        XCTAssertNotNil(SQLText.risk(of: SQLTemplate.drop.sql(table: "t", columns: c)))
    }
}
