import XCTest
@testable import IDEmDatabase

final class SQLTextTests: XCTestCase {
    func testSplitBasic() {
        XCTAssertEqual(SQLText.split("select 1; select 2;"), ["select 1", "select 2"])
        XCTAssertEqual(SQLText.split("select 1"), ["select 1"])
        XCTAssertEqual(SQLText.split("  \n ; ;; "), [])
    }

    func testSplitRespectsQuotesAndComments() {
        let sql = """
        select 'a;b', "c;d", `e;f`; -- comment; with semicolon
        select 'it''s; fine' /* block; comment */ from t;
        # hash; comment
        select 'esc\\'; still string';
        """
        let parts = SQLText.split(sql)
        XCTAssertEqual(parts.count, 3, "\(parts)")
        XCTAssertEqual(parts[0], "select 'a;b', \"c;d\", `e;f`")
        XCTAssertTrue(parts[1].hasPrefix("select 'it''s; fine'"))
        XCTAssertTrue(parts[2].contains("still string"))
    }

    func testCommentOnlySegmentsDropped() {
        XCTAssertEqual(SQLText.split("-- nothing\n/* x */;select 1"), ["select 1"])
    }

    func testStatementAtCursor() {
        let sql = "select 1;\nselect 2;\n\nselect 3"
        func at(_ marker: String, offsetInMarker: Int = 0) -> String? {
            let r = (sql as NSString).range(of: marker)
            return SQLText.statement(at: r.location + offsetInMarker, in: sql)
        }
        XCTAssertEqual(at("select 1"), "select 1")
        XCTAssertEqual(at("select 2", offsetInMarker: 4), "select 2")
        XCTAssertEqual(at("select 3", offsetInMarker: 8), "select 3")
        // Right after the semicolon at end of line -> previous statement
        let afterSemi = (sql as NSString).range(of: "select 1;").upperBound
        XCTAssertEqual(SQLText.statement(at: afterSemi, in: sql), "select 1")
        // Blank line between statements picks nearest previous
        let blank = (sql as NSString).range(of: "\n\n").location + 1
        XCTAssertEqual(SQLText.statement(at: blank, in: sql), "select 2")
        XCTAssertNil(SQLText.statement(at: 0, in: "   "))
    }

    func testStatementAtCursorMultiline() {
        let sql = "select a,\n  b\nfrom t\nwhere x = ';';\nselect 2"
        let off = (sql as NSString).range(of: "from t").location
        XCTAssertEqual(SQLText.statement(at: off, in: sql), "select a,\n  b\nfrom t\nwhere x = ';'")
    }

    func testReadOnlyClassification() {
        for s in ["select 1", "  SELECT * from t", "show tables", "describe t", "desc t", "explain select 1", "with x as (select 1) select * from x",
                  "/* c */ select 1", "-- c\nselect 1", "(select 1) union (select 2)".replacingOccurrences(of: "(select 1)", with: "select 1"), "use db"] {
            XCTAssertTrue(SQLText.isReadOnly(s), s)
        }
        for s in ["insert into t values (1)", "update t set a = 1", "delete from t", "drop table t", "truncate t", "create table x (a int)",
                  "alter table t add column b int", "replace into t values (1)", "with x as (select 1) delete from t",
                  "select * from t into outfile '/tmp/x'", "set @a = 1", "optimize table t"] {
            XCTAssertFalse(SQLText.isReadOnly(s), s)
        }
        XCTAssertEqual(SQLText.firstKeyword("/* x */ -- y\n  Select 1"), "select")
        // keywords inside strings don't count
        XCTAssertTrue(SQLText.isReadOnly("select 'delete from t' as x"))
    }

    func testUnsafeWrite() {
        XCTAssertTrue(SQLText.isUnsafeWrite("delete from t"))
        XCTAssertTrue(SQLText.isUnsafeWrite("UPDATE t SET a = 1"))
        XCTAssertFalse(SQLText.isUnsafeWrite("update t set a = 1 where id = 2"))
        XCTAssertFalse(SQLText.isUnsafeWrite("delete from t where id = 1"))
        XCTAssertFalse(SQLText.isUnsafeWrite("select * from t"))
        XCTAssertTrue(SQLText.isUnsafeWrite("alter table t delete"))   // ClickHouse mutation without WHERE
        XCTAssertFalse(SQLText.isUnsafeWrite("alter table t delete where a = 1"))
        XCTAssertTrue(SQLText.isUnsafeWrite("update t set a = 'where'"))   // WHERE inside a string doesn't count
    }

    func testUseTarget() {
        XCTAssertEqual(ScriptRunner.useTarget("USE shop"), "shop")
        XCTAssertEqual(ScriptRunner.useTarget("use `my-db`"), "my-db")
        XCTAssertNil(ScriptRunner.useTarget("select 1"))
    }

    func testCompletionBasics() {
        let schema = SchemaCache()
        schema.setDatabases(["shop", "logs"])
        schema.setTables([TableInfo(name: "orders"), TableInfo(name: "users")], in: "shop")
        schema.setColumns([ColumnInfo(name: "id", type: "int"), ColumnInfo(name: "email", type: "varchar(255)")], of: "users", in: "shop")
        let q = "select u. from users u"
        let cursor = (q as NSString).range(of: "u.").upperBound
        let r = SQLCompleter.completions(text: q, cursor: cursor, schema: schema, database: "shop")
        XCTAssertEqual(r.items.map(\.label).sorted(), ["email", "id"])
        let t = "select * from us"
        let r2 = SQLCompleter.completions(text: t, cursor: (t as NSString).length, schema: schema, database: "shop")
        XCTAssertEqual(r2.items.first?.label, "users")
        XCTAssertEqual(r2.range, NSRange(location: 14, length: 2))
        let k = "sel"
        let r3 = SQLCompleter.completions(text: k, cursor: 3, schema: schema, database: "shop")
        XCTAssertTrue(r3.items.contains { $0.label == "SELECT" })
    }
}
