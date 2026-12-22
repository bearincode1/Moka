import AppKit
import XCTest
import MokaCore
@testable import MokaDatabase

/// Edits in the results grid are never lost, and what leaves the grid is what it shows.
@MainActor
final class GridEditSafetyTests: XCTestCase {
    private let columns = [ColumnInfo(name: "id", type: "int", nullable: false, key: "PRI"),
                           ColumnInfo(name: "name", type: "varchar(20)", nullable: true)]
    private var table: EditableTable { EditableTable(database: "d", table: "t", columns: columns, keyColumns: ["id"]) }

    private func grid() -> (ResultsGridView, NSWindow) {
        let grid = ResultsGridView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        let w = DBTest.host(grid, in: self)
        grid.show(QueryResult(columns: ["id", "name"], columnTypes: ["int", "varchar"], rows: [["1", "a"], ["2", nil]]), editing: .editable(table))
        return (grid, w)
    }

    private func type(_ text: String, in w: NSWindow) throws {
        let editor = try XCTUnwrap(w.firstResponder as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
    }

    func testSubmitIncludesTheValueBeingTyped() async throws {
        let (grid, w) = grid()
        var submitted: [String] = []
        grid.submitHandler = { s in submitted = s.map(\.sql); return SubmitReport(statements: s.count, affected: s.count, warnings: []) }
        grid.beginEdit(row: 0, col: 1)
        try type("new", in: w)
        grid.submit()
        await DBTest.until { !submitted.isEmpty }
        XCTAssertEqual(submitted, ["UPDATE `d`.`t` SET `name` = 'new' WHERE `id` = 1 LIMIT 1"])
    }

    func testAddRowKeepsTheValueBeingTyped() throws {
        let (grid, w) = grid()
        grid.beginEdit(row: 0, col: 1)
        try type("kept", in: w)
        grid.addRow()
        XCTAssertEqual(grid.model?.display(row: 0, col: 1), .value("kept"))
    }

    func testNullBecomesAnEmptyStringOnlyWhenTheUserTyped() throws {
        let (grid, w) = grid()
        grid.beginEdit(row: 1, col: 1)
        w.makeFirstResponder(nil)
        XCTAssertFalse(grid.hasPendingChanges, "leaving a NULL cell untouched keeps it NULL")
        grid.beginEdit(row: 1, col: 1)
        try type("x", in: w)
        try type("", in: w)
        w.makeFirstResponder(nil)
        XCTAssertEqual(grid.model?.display(row: 1, col: 1), .value(""))
    }

    func testCopyingRowsUsesPendingEditsAndNewRows() {
        let (grid, _) = grid()
        grid.setPendingForTesting(row: 0, col: 1, to: .text("edited"))
        grid.addRow()
        grid.setPendingForTesting(row: 2, col: 0, to: .text("3"))
        grid.setPendingForTesting(row: 2, col: 1, to: .defaultValue)
        grid.selectRowsForTesting([])
        grid.copySelection(as: .tsv, header: false)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "1\tedited\n2\t\n3\tDEFAULT")
        grid.copySelection(as: .insert)
        XCTAssertTrue(NSPasteboard.general.string(forType: .string)?.hasSuffix("VALUES (3, DEFAULT);") == true)
    }
}

/// What may run on a read-only connection, and what asks before it runs.
final class StatementRiskTests: XCTestCase {
    func testExecutableCommentsAreCode() {
        XCTAssertFalse(SQLText.isReadOnly("SELECT 1 /*! INTO OUTFILE '/tmp/x' */"))
        XCTAssertFalse(SQLText.isReadOnly("SELECT 1 /*!50000 INTO DUMPFILE '/tmp/x' */"))
        XCTAssertFalse(SQLText.isReadOnly("/*!50000 DELETE */ FROM t"))
        XCTAssertTrue(SQLText.isReadOnly("SELECT /*+ NO_INDEX_MERGE(t) */ 1 /* into outfile */"))
        XCTAssertFalse(SQLText.isReadOnly("SELECT 5--1 INTO OUTFILE '/tmp/x'"), "-- without a space is not a comment in MySQL")
    }

    func testExplainAnalyzeRunsTheStatement() {
        XCTAssertFalse(SQLText.isReadOnly("EXPLAIN ANALYZE DELETE a FROM a JOIN b ON a.id = b.id"))
        XCTAssertFalse(SQLText.isReadOnly("EXPLAIN ANALYZE FORMAT=TREE UPDATE a JOIN b ON a.id = b.id SET a.x = 1"))
        XCTAssertTrue(SQLText.isReadOnly("EXPLAIN DELETE FROM a"))
        XCTAssertTrue(SQLText.isReadOnly("EXPLAIN ANALYZE SELECT * FROM a"))
    }

    func testOnlyATopLevelWhereCounts() {
        XCTAssertTrue(SQLText.isUnsafeWrite("UPDATE a JOIN (SELECT id FROM b WHERE x = 1) c ON a.id = c.id SET a.y = 2"))
        XCTAssertFalse(SQLText.isUnsafeWrite("UPDATE a SET y = (SELECT 1) WHERE id = 2"))
        XCTAssertTrue(SQLText.isUnsafeWrite("WITH c AS (SELECT id FROM b WHERE x = 1) DELETE FROM a"))
        XCTAssertFalse(SQLText.isUnsafeWrite("WITH c AS (SELECT id FROM b) DELETE FROM a WHERE id IN (SELECT id FROM c)"))
    }

    func testDestructiveStatementsAsk() {
        for s in ["DROP TABLE t", "drop database d", "TRUNCATE TABLE t", "TRUNCATE t", "ALTER TABLE t DROP COLUMN c",
                  "ALTER TABLE t DROP PARTITION p0", "ALTER TABLE t TRUNCATE PARTITION p0", "/*!50000 DROP TABLE t */"] {
            XCTAssertTrue(SQLText.isUnsafeWrite(s), s)
        }
        for s in ["DROP TEMPORARY TABLE t", "SELECT TRUNCATE(1.5, 0)", "ALTER TABLE t DROP INDEX i", "ALTER TABLE t ALTER c DROP DEFAULT",
                  "CREATE TABLE t (id int)", "INSERT INTO t VALUES (1)", "EXPLAIN DELETE FROM t",
                  "ALTER TABLE t ADD c TIMESTAMP ON UPDATE CURRENT_TIMESTAMP", "GRANT DELETE ON d.* TO u",
                  "INSERT INTO t VALUES (1) ON DUPLICATE KEY UPDATE a = 1"] {
            XCTAssertFalse(SQLText.isUnsafeWrite(s), s)
        }
    }

    func testInsertTableNameSkipsFromInsideFunctions() {
        XCTAssertEqual(SQLText.tableName(in: "SELECT EXTRACT(YEAR FROM d) FROM orders"), "orders")
        XCTAssertEqual(SQLText.tableName(in: "SELECT (SELECT max(id) FROM a) FROM `my db`.`b c`"), "b c")
        XCTAssertEqual(SQLText.tableName(in: "update x set a = 1"), "x")
    }
}

/// Binary values leave the grid as the bytes the server sent.
final class BinaryValueTests: XCTestCase {
    private let bytes = Data((0..<300).map { UInt8($0 % 256) })
    private var hex: String { "0x" + bytes.map { String(format: "%02X", $0) }.joined() }

    private func result() -> QueryResult {
        var r = QueryResult(columns: ["id", "key", "body"], columnTypes: ["int", "binary", "blob"],
                            rows: [["1", "0x00FF", "<BLOB 300 bytes>"], ["2", "plain", nil]])
        r.blobs = [0: [2: bytes]]
        return r
    }

    func testInsertUsesHexLiterals() {
        XCTAssertEqual(ResultExport.insertSQL(result(), table: "t"), """
            INSERT INTO `t` (`id`, `key`, `body`) VALUES (1, 0x00FF, \(hex));
            INSERT INTO `t` (`id`, `key`, `body`) VALUES (2, 'plain', NULL);
            """)
    }

    func testTextFormatsCarryTheWholeValue() {
        XCTAssertEqual(ResultExport.csv(result(), rows: [0], header: false), "1,0x00FF,\(hex)")
        XCTAssertTrue(ResultExport.json(result(), rows: [0]).contains("\"body\": \"\(hex)\""))
        XCTAssertTrue(ResultExport.textTable(result()).contains("<BLOB 300 bytes>"), "the aligned table keeps the placeholder")
    }

    func testTextThatLooksLikeHexIsNotMistakenForBytes() {
        XCTAssertTrue(ResultExport.isHexLiteral("0x00FF"))
        XCTAssertFalse(ResultExport.isHexLiteral("0x0"))
        XCTAssertFalse(ResultExport.isHexLiteral("0x"))
        XCTAssertFalse(ResultExport.isHexLiteral("0xZZ"))
        XCTAssertEqual(ResultExport.insertSQL(QueryResult(columns: ["a"], columnTypes: ["varchar"], rows: [["0x00FF"]]), table: "t"),
                       "INSERT INTO `t` (`a`) VALUES ('0x00FF');")
    }
}
