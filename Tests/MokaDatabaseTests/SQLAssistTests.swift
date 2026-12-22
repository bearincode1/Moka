import AppKit
import XCTest
import MokaCore
@testable import MokaDatabase
@testable import MokaEditor

/// Joins offered by key or by name, and the place of an error in its statement.
@MainActor
final class SQLAssistTests: XCTestCase {
    private let orderUser = ForeignKey(name: "fk_user", database: "shop", table: "orders", columns: ["user_id"], referencedDatabase: "shop",
                                       referencedTable: "users", referencedColumns: ["id"])
    private let itemOrder = ForeignKey(name: "fk_order", database: "shop", table: "items", columns: ["order_id", "shop_id"], referencedDatabase: "shop",
                                       referencedTable: "orders", referencedColumns: ["id", "shop_id"])

    private func schema(links: Bool = true) -> SchemaCache {
        let s = SchemaCache()
        s.setDatabases(["shop"])
        s.setTables(["orders", "users", "items", "sessions"].map { TableInfo(name: $0) }, in: "shop")
        func columns(_ names: [String], _ table: String) { s.setColumns(names.map { ColumnInfo(name: $0, type: "int") }, of: table, in: "shop") }
        columns(["id", "user_id", "shop_id"], "orders")
        columns(["id", "email"], "users")
        columns(["id", "order_id", "shop_id"], "items")
        columns(["id", "user_id"], "sessions")
        if links {
            s.setLinks([orderUser, itemOrder], of: "orders", in: "shop")
            s.setLinks([orderUser], of: "users", in: "shop")
            s.setLinks([itemOrder], of: "items", in: "shop")
        }
        return s
    }
    private func offered(_ sql: String, links: Bool = true) -> [CompletionItem] {
        let cursor = (sql as NSString).range(of: "|").location
        return SQLCompleter.completions(text: sql.replacingOccurrences(of: "|", with: ""), cursor: cursor, schema: schema(links: links), database: "shop").items
            .filter { $0.kind == .snippet }
    }

    func testOnOffersTheForeignKey() {
        XCTAssertEqual(offered("SELECT * FROM orders o JOIN users u ON |").map(\.insertText), ["u.id = o.user_id"])
        XCTAssertEqual(offered("SELECT * FROM users u JOIN orders ON |").map(\.insertText), ["orders.user_id = u.id"])
        XCTAssertEqual(offered("SELECT * FROM orders o JOIN items i ON |").first?.insertText, "i.order_id = o.id AND i.shop_id = o.shop_id")
        XCTAssertEqual(offered("SELECT * FROM orders o JOIN users u ON |").first?.detail, "foreign key")
        XCTAssertTrue(offered("INSERT INTO orders VALUES (1) ON |").isEmpty)
    }

    /// ClickHouse has no foreign keys, and many MySQL schemas do not declare them.
    func testOnFallsBackToTheNames() {
        XCTAssertEqual(offered("SELECT * FROM orders o JOIN users u ON |", links: false).map(\.insertText), ["u.id = o.user_id"])
        XCTAssertEqual(offered("SELECT * FROM orders o JOIN sessions s ON |", links: false).map(\.insertText), ["s.user_id = o.user_id"])
        XCTAssertTrue(offered("SELECT * FROM users u JOIN items i ON |", links: false).isEmpty)
        XCTAssertEqual(SQLJoins.singulars(of: "Categories").filter { $0 == "category" }, ["category"])
    }

    func testJoinOffersTheTablesOneKeyAway() {
        XCTAssertEqual(offered("SELECT * FROM orders o LEFT JOIN |").map(\.insertText),
                       ["users ON users.id = o.user_id", "items ON items.order_id = o.id AND items.shop_id = o.shop_id"])
        XCTAssertEqual(offered("SELECT * FROM orders o JOIN us|").map(\.insertText), ["users ON users.id = o.user_id"])
        // The condition is already written, or the table is already there.
        XCTAssertTrue(offered("SELECT * FROM orders o JOIN | ON o.id = 1").isEmpty)
        XCTAssertEqual(offered("SELECT * FROM orders o JOIN users u ON u.id = o.user_id JOIN |").map(\.insertText).count, 1)
        XCTAssertTrue(SQLCompleter.joins(text: "select * from a join b on x", cursor: 27))
        XCTAssertFalse(SQLCompleter.joins(text: "select * from a", cursor: 15))
    }

    private func place(_ message: String, _ sql: String) -> String? {
        SQLErrorPlace.range(of: message, in: sql).map { (sql as NSString).substring(with: $0) + "@\($0.location)" }
    }

    func testErrorPlaces() {
        let mysql = "You have an error in your SQL syntax; check the manual that corresponds to your MySQL server version for the right syntax to use near "
        XCTAssertEqual(place(mysql + "'FRM users\nWHERE id = 1' at line 2", "SELECT *\nFRM users\nWHERE id = 1"), "FRM@9")
        XCTAssertEqual(place(mysql + "'' at line 1", "SELECT * FROM"), "FROM@9")
        // The same words come twice: the one the rest of the text follows is meant.
        XCTAssertEqual(place(mysql + "'a a' at line 1", "SELECT a a a a"), "a@11")
        // The server was sent a LIMIT that the user did not type.
        XCTAssertEqual(place(mysql + "'WHER id = 1 LIMIT 500' at line 1", "SELECT * FROM users u WHER id = 1"), "WHER@22")
        XCTAssertEqual(place("Unknown column 'u.nme' in 'field list'", "SELECT 'u.nme', u.nme FROM users u"), "u.nme@16")
        XCTAssertEqual(place("Unknown column 'u.nme' in 'field list'", "SELECT `u`.`nme` FROM users u"), "`u`.`nme`@7")
        XCTAssertEqual(place("Table 'shop.usres' doesn't exist", "SELECT * FROM usres"), "usres@14")
        XCTAssertEqual(place("Syntax error: failed at position 15 ('FRM') (line 1, col 15): FRM t.", "SELECT 'ñ', 1 FRM t"), "FRM@14")
        XCTAssertEqual(place("Unknown expression identifier `nme` in scope SELECT nme FROM t.", "SELECT nme FROM t"), "nme@7")
        XCTAssertEqual(place("Unknown table expression identifier 'wsm_x' in scope SELECT * FROM wsm_x.", "SELECT * FROM wsm_x"), "wsm_x@14")
        XCTAssertNil(place("Lost connection to server", "SELECT 1"))
    }
}
