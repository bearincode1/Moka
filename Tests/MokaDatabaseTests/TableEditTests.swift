import XCTest
import AppKit
@testable import MokaDatabase

final class TableEditTests: XCTestCase {
    // MARK: Single-table SELECT detection

    private func parse(_ s: String) -> SingleTableSelect? { if case .success(let v) = SingleTableSelect.parse(s) { return v }; return nil }
    private func reason(_ s: String) -> String? { if case .failure(let e) = SingleTableSelect.parse(s) { return e.reason }; return nil }

    func testPositiveSelects() {
        XCTAssertEqual(parse("SELECT * FROM users"), SingleTableSelect(database: nil, table: "users", columns: nil))
        XCTAssertEqual(parse("select * from `my db`.`t``x` where id = 3 order by id limit 10;"),
                       SingleTableSelect(database: "my db", table: "t`x", columns: nil))
        XCTAssertEqual(parse("SELECT id, `name` FROM shop.users WHERE name = 'a from b' LIMIT 5"),
                       SingleTableSelect(database: "shop", table: "users", columns: ["id", "name"]))
        XCTAssertEqual(parse("SELECT users.id, users.name FROM users"), SingleTableSelect(database: nil, table: "users", columns: ["id", "name"]))
        XCTAssertEqual(parse("SELECT users.* FROM users")?.columns, nil)
        XCTAssertNotNil(parse("SELECT * FROM t WHERE id IN (1,2,3) -- trailing\nORDER BY id DESC"))
        XCTAssertNotNil(parse("/* c */ SELECT * FROM t WHERE a = 'x;y'"))
        XCTAssertEqual(parse("SELECT * FROM `db`.`t` LIMIT 200")?.database, "db")
    }

    /// The writes name the table and its key, so another name in the query changes nothing.
    func testAnAliasIsStillOneTable() {
        for q in ["SELECT * FROM shop.t x", "SELECT * FROM shop.t AS x WHERE x.id = 1", "SELECT x.* FROM shop.t `x` ORDER BY x.id"] {
            XCTAssertEqual(parse(q), SingleTableSelect(database: "shop", table: "t", columns: nil), q)
        }
        XCTAssertEqual(parse("SELECT o.id, o.total FROM orders o LIMIT 5"), SingleTableSelect(database: nil, table: "orders", columns: ["id", "total"]))
    }

    func testNegativeSelects() {
        let bad = [
            "SELECT * FROM a JOIN b ON a.id = b.id", "SELECT * FROM a LEFT JOIN b USING (id)", "SELECT * FROM a, b",
            "SELECT id FROM a UNION SELECT id FROM b", "SELECT a, COUNT(*) FROM t GROUP BY a", "SELECT DISTINCT a FROM t",
            "SELECT * FROM (SELECT * FROM t) x", "SELECT COUNT(*) FROM t", "SELECT id AS i FROM t", "SELECT id + 1 FROM t",
            "SELECT *, id FROM t", "SELECT * FROM t x, u", "SELECT * FROM t AS x JOIN u", "SELECT t.id FROM t x", "SELECT * FROM t x FOR UPDATE",
            "SELECT * FROM t FORCE INDEX (a)", "SELECT * FROM t PARTITION (p0)", "SELECT * FROM t AS", "SELECT 1", "UPDATE t SET a = 1",
            "SELECT * FROM t; SELECT * FROM u", "SELECT * FROM t GROUP BY a HAVING COUNT(*) > 1", "SELECT other.id FROM t",
            "SELECT * FROM t INTO OUTFILE '/tmp/x'", "SELECT 'unterminated FROM t", "SELECT a b FROM t",
        ]
        for q in bad { XCTAssertNil(parse(q), q); XCTAssertNotNil(reason(q), q) }
        XCTAssertEqual(reason("SELECT * FROM a JOIN b ON 1"), "query uses JOIN")
    }

    // MARK: Key resolution

    private let cols = [ColumnInfo(name: "a", type: "int", nullable: false, key: "PRI"), ColumnInfo(name: "b", type: "varchar(10)", nullable: false, key: "PRI"),
                        ColumnInfo(name: "c", type: "text"), ColumnInfo(name: "u", type: "int", nullable: true), ColumnInfo(name: "v", type: "int", nullable: false)]

    func testKeyChoice() {
        let pk = IndexInfo(name: "PRIMARY", columns: ["a", "b"], unique: true)
        XCTAssertEqual(EditableTable.chooseKey(columns: cols, indexes: [IndexInfo(name: "x", columns: ["v"], unique: true), pk]), ["a", "b"])
        // Nullable unique is rejected, NOT NULL unique accepted.
        XCTAssertNil(EditableTable.chooseKey(columns: cols, indexes: [IndexInfo(name: "u", columns: ["u"], unique: true)]))
        XCTAssertEqual(EditableTable.chooseKey(columns: cols, indexes: [IndexInfo(name: "u", columns: ["u"], unique: true), IndexInfo(name: "v", columns: ["v"], unique: true)]), ["v"])
        XCTAssertNil(EditableTable.chooseKey(columns: cols, indexes: [IndexInfo(name: "n", columns: ["v"], unique: false)]))
    }

    func testResolve() {
        let idx = [IndexInfo(name: "PRIMARY", columns: ["a", "b"], unique: true)]
        let star = SingleTableSelect(database: nil, table: "t", columns: nil)
        if case .success(let t) = EditableTable.resolve(select: star, defaultDatabase: "d", resultColumns: ["a", "b", "c", "u", "v"], tableColumns: cols, indexes: idx) {
            XCTAssertEqual(t.qualifiedName, "`d`.`t`"); XCTAssertEqual(t.keyIndexes, [0, 1])
        } else { XCTFail() }
        // Key column missing from the projection.
        let r = EditableTable.resolve(select: SingleTableSelect(database: "d", table: "t", columns: ["a", "c"]), defaultDatabase: nil,
                                      resultColumns: ["a", "c"], tableColumns: cols, indexes: idx)
        if case .failure(let e) = r { XCTAssertTrue(e.reason.contains("key column `b`")) } else { XCTFail() }
        if case .failure(let e) = EditableTable.resolve(select: star, defaultDatabase: "d", resultColumns: ["a"], tableColumns: cols, indexes: []) {
            XCTAssertTrue(e.reason.contains("no primary key"))
        } else { XCTFail() }
        if case .failure(let e) = EditableTable.resolve(select: star, defaultDatabase: nil, resultColumns: ["a"], tableColumns: cols, indexes: idx) {
            XCTAssertEqual(e.reason, "no database selected")
        } else { XCTFail() }
    }

    // MARK: Literals

    func testLiterals() {
        XCTAssertEqual(SQLLiteral.quoted("it's"), "'it\\'s'")
        XCTAssertEqual(SQLLiteral.quoted(#"a\b"#), #"'a\\b'"#)
        XCTAssertEqual(SQLLiteral.quoted(#"\'"#), #"'\\\''"#)
        XCTAssertEqual(SQLLiteral.quoted("héllo ✓ 日本 😀"), "'héllo ✓ 日本 😀'")
        XCTAssertEqual(SQLLiteral.quoted("a\0b"), "'a\\0b'")
        XCTAssertEqual(SQLLiteral.quoted("line\nbreak"), "'line\nbreak'")
        XCTAssertEqual(SQLLiteral.value(nil, type: "int"), "NULL")
        XCTAssertEqual(SQLLiteral.value("42", type: "int"), "42")
        XCTAssertEqual(SQLLiteral.value("-1.5e3", type: "double"), "-1.5e3")
        XCTAssertEqual(SQLLiteral.value("12.30", type: "decimal(10,2)"), "12.30")
        XCTAssertEqual(SQLLiteral.value("42", type: "varchar(10)"), "'42'")
        XCTAssertEqual(SQLLiteral.value("42", type: "text"), "'42'")
        XCTAssertEqual(SQLLiteral.value("42", type: "bigint unsigned"), "42")
        XCTAssertEqual(SQLLiteral.value("1; DROP TABLE x", type: "int"), "'1; DROP TABLE x'")   // never injected unquoted
        XCTAssertEqual(SQLLiteral.value("abc", type: "int"), "'abc'")
        XCTAssertEqual(SQLLiteral.value("0xDEADBEEF", type: "blob"), "0xDEADBEEF")
        XCTAssertEqual(SQLLiteral.value("0xDEADBEEF", type: "varchar(5)"), "'0xDEADBEEF'")
        XCTAssertEqual(SQLLiteral.literal(.defaultValue, type: "int"), "DEFAULT")
        XCTAssertEqual(SQLLiteral.literal(.null, type: "int"), "NULL")
        XCTAssertEqual(SQLLiteral.value("2020-01-02", type: "date"), "'2020-01-02'")
    }

    // MARK: Model + statements

    private func makeModel() -> PendingChangeModel {
        let table = EditableTable(database: "d", table: "t", columns: cols, keyColumns: ["a", "b"])
        return PendingChangeModel(table: table, rows: [["1", "x", "old", nil, "5"], ["2", "it's", nil, "7", "6"]])
    }

    func testUpdateStatementCompositeKey() {
        var m = makeModel()
        m.set(row: 1, col: 2, to: .text(#"new 'q' \ back"#))
        m.set(row: 1, col: 3, to: .null)
        m.set(row: 1, col: 4, to: .text("9"))
        XCTAssertEqual(m.statements().map(\.sql), [
            #"UPDATE `d`.`t` SET `c` = 'new \'q\' \\ back', `u` = NULL, `v` = 9 WHERE `a` = 2 AND `b` = 'it\'s' LIMIT 1"#])
        XCTAssertTrue(m.isModified(row: 1, col: 2)); XCTAssertFalse(m.isModified(row: 0, col: 2))
        XCTAssertEqual(m.display(row: 1, col: 3), .value(nil))
    }

    func testEditBackToOriginalAndRevert() {
        var m = makeModel()
        m.set(row: 0, col: 2, to: .text("changed"))
        XCTAssertTrue(m.hasChanges)
        m.set(row: 0, col: 2, to: .text("old"))
        XCTAssertFalse(m.hasChanges)
        m.set(row: 0, col: 3, to: .null)           // already NULL
        XCTAssertFalse(m.hasChanges)
        m.set(row: 0, col: 3, to: .defaultValue)
        XCTAssertEqual(m.statements().map(\.sql), ["UPDATE `d`.`t` SET `u` = DEFAULT WHERE `a` = 1 AND `b` = 'x' LIMIT 1"])
        m.set(row: 1, col: 2, to: .text("z"))
        m.revert(row: 0)
        XCTAssertEqual(m.changeCount, 1)
        m.revertAll()
        XCTAssertFalse(m.hasChanges); XCTAssertTrue(m.statements().isEmpty)
    }

    func testInsertStatements() {
        var m = makeModel()
        let r = m.addRow()
        XCTAssertEqual(r, 2); XCTAssertTrue(m.isNew(r)); XCTAssertEqual(m.display(row: r, col: 0), .blank)
        m.set(row: r, col: 0, to: .text("3"))
        m.set(row: r, col: 1, to: .text("o'k"))
        m.set(row: r, col: 3, to: .null)
        m.set(row: r, col: 4, to: .text(""))      // blank numeric stays omitted
        let r2 = m.addRow()
        _ = r2
        XCTAssertEqual(m.statements().map(\.sql), [
            "INSERT INTO `d`.`t` (`a`, `b`, `u`) VALUES (3, 'o\\'k', NULL)",
            "INSERT INTO `d`.`t` () VALUES ()"])
        m.set(row: r, col: 2, to: .defaultValue)
        XCTAssertTrue(m.statements()[0].sql.contains("`c`") && m.statements()[0].sql.contains("DEFAULT"))
    }

    func testDeleteStatementsAndPendingModel() {
        var m = makeModel()
        m.delete(rows: [1])
        XCTAssertEqual(m.statements().map(\.sql), [#"DELETE FROM `d`.`t` WHERE `a` = 2 AND `b` = 'it\'s' LIMIT 1"#])
        XCTAssertTrue(m.isDeleted(1))
        m.delete(rows: [1])                        // toggles back
        XCTAssertFalse(m.hasChanges)

        // edit then delete: only the DELETE remains; edits ignored; deleted rows not editable
        m.set(row: 0, col: 2, to: .text("e"))
        m.delete(rows: [0])
        XCTAssertEqual(m.statements().map(\.kind), [.delete])
        m.set(row: 0, col: 2, to: .text("zzz"))
        XCTAssertEqual(m.statements().count, 1)
        m.revert(row: 0)
        XCTAssertFalse(m.hasChanges)

        // delete a new row: it vanishes without a statement
        let n = m.addRow()
        m.set(row: n, col: 0, to: .text("9"))
        XCTAssertEqual(m.rowCount, 3)
        XCTAssertTrue(m.delete(rows: [n]))
        XCTAssertEqual(m.rowCount, 2); XCTAssertFalse(m.hasChanges); XCTAssertTrue(m.statements().isEmpty)

        // ordering: deletes, updates, inserts; preview script
        m.set(row: 0, col: 2, to: .text("u"))
        m.delete(rows: [1])
        let a = m.addRow(); m.set(row: a, col: 0, to: .text("5")); m.set(row: a, col: 1, to: .text("n"))
        XCTAssertEqual(m.statements().map(\.kind), [.delete, .update, .insert])
        let script = m.previewScript()
        XCTAssertTrue(script.hasPrefix("START TRANSACTION;\nDELETE") && script.hasSuffix(";\nCOMMIT;"))
    }

    // MARK: Executor guards

    func testExecutorRefusesReadOnlyAndClickHouse() async {
        final class Stub: DatabaseConnection, @unchecked Sendable {
            let config: ConnectionConfig
            init(_ c: ConnectionConfig) { config = c }
            func execute(_ sql: String, maxRows: Int) async throws -> QueryResult { XCTFail("must not run \(sql)"); return QueryResult() }
            func execute(_ sql: String, maxRows: Int, database: String?) async throws -> QueryResult { try await execute(sql, maxRows: maxRows) }
            func databases() async throws -> [String] { [] }
            func tables(in database: String) async throws -> [TableInfo] { [] }
            func columns(of table: String, in database: String) async throws -> [ColumnInfo] { [] }
            func indexes(of table: String, in database: String) async throws -> [IndexInfo] { [] }
            func createStatement(of table: String, in database: String) async throws -> String { "" }
            func cancelCurrentQuery() async {}
            func close() async {}
        }
        let st = [EditStatement(kind: .delete, sql: "DELETE FROM t WHERE a = 1 LIMIT 1")]
        do { _ = try await TableEditExecutor.submit(st, on: Stub(ConnectionConfig(name: "ro", kind: .mysql, readOnly: true))); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("read-only")) }
        do { _ = try await TableEditExecutor.submit(st, on: Stub(ConnectionConfig(name: "ch", kind: .clickhouse))); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "ClickHouse tables are append-oriented; editing is not supported") }
        let r = await EditableTable.analyze(sql: "SELECT * FROM t", resultColumns: ["a"], defaultDatabase: "d", connection: Stub(ConnectionConfig(name: "ch", kind: .clickhouse)))
        if case .failure(let e) = r { XCTAssertEqual(e, .clickHouse) } else { XCTFail() }
    }

    // MARK: Grid

    @MainActor
    func testEditableGridWith600Rows() {
        _ = NSApplication.shared
        let table = EditableTable(database: "d", table: "t", columns: [cols[0], cols[2]], keyColumns: ["a"])
        let rows: [[String?]] = (0..<600).map { [String($0), $0 % 3 == 0 ? nil : "v\($0)"] }
        let grid = ResultsGridView(frame: NSRect(x: 0, y: 0, width: 700, height: 400))
        grid.show(QueryResult(columns: ["a", "c"], columnTypes: ["int", "text"], rows: rows), editing: .editable(table))
        grid.layoutSubtreeIfNeeded()
        XCTAssertTrue(grid.isEditable)
        XCTAssertTrue(grid.addRow())
        XCTAssertEqual(grid.model?.rowCount, 601)
        grid.show(QueryResult(columns: ["a"], columnTypes: ["int"], rows: [["1"]]), editing: .readOnly("table has no primary key or NOT NULL unique key"))
        XCTAssertFalse(grid.isEditable); XCTAssertFalse(grid.hasPendingChanges)
    }
}
