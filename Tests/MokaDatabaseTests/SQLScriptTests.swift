import XCTest
import MokaCore
@testable import MokaDatabase

/// Scripts with routines in them, and what completion offers.
final class SQLScriptTests: XCTestCase {
    func testARoutineBodyIsOneStatement() {
        let body = """
            CREATE DEFINER=`a`@`b` PROCEDURE p(IN x INT)
            BEGIN
              DECLARE y INT;
              IF x > 1 THEN SELECT CASE WHEN x = 2 THEN 'end;' ELSE 1 END; END IF;
              CASE x WHEN 1 THEN SELECT 1; ELSE BEGIN END; END CASE;
              WHILE y < 3 DO SET y = y + 1; END WHILE;
            END
            """
        XCTAssertEqual(SQLText.split("SELECT 1; \(body); SELECT 2"), ["SELECT 1", body, "SELECT 2"])
        XCTAssertEqual(SQLText.split("BEGIN; UPDATE t SET a = 1 WHERE b = 2; COMMIT;").count, 3, "a transaction is not a block")
        XCTAssertEqual(SQLText.split("CREATE TABLE event (id int); SELECT 1").count, 2)
        XCTAssertEqual(SQLText.split("CREATE TRIGGER t BEFORE INSERT ON a FOR EACH ROW SET NEW.b = 1; SELECT 1").count, 2)
    }

    func testDelimiterLines() {
        let script = "DELIMITER //\nCREATE TRIGGER t AFTER INSERT ON a FOR EACH ROW BEGIN SET @x = 1; END//\nSELECT 1; SELECT 2 //\ndelimiter ;\nSELECT 3; SELECT 4"
        XCTAssertEqual(SQLText.split(script), ["CREATE TRIGGER t AFTER INSERT ON a FOR EACH ROW BEGIN SET @x = 1; END", "SELECT 1; SELECT 2", "SELECT 3", "SELECT 4"])
        XCTAssertEqual(SQLText.split("DELIMITER $$\nSELECT 'a$$'$$\nSELECT b$$"), ["SELECT 'a$$'", "SELECT b"])
        XCTAssertEqual(SQLText.split("SELECT delimiter FROM t; SELECT 1").count, 2)
        let at = (script as NSString).range(of: "@x").location
        XCTAssertTrue(SQLText.statement(at: at, in: script)?.hasPrefix("CREATE TRIGGER") == true)
    }

    private func schema() -> SchemaCache {
        let s = SchemaCache()
        s.setDatabases(["shop", "crm-eu"])
        s.setTables([TableInfo(name: "orders"), TableInfo(name: "order items"), TableInfo(name: "users")], in: "shop")
        s.setTables([TableInfo(name: "people")], in: "crm-eu")
        s.setColumns([ColumnInfo(name: "id", type: "int", key: "PRI"), ColumnInfo(name: "user_id", type: "int"), ColumnInfo(name: "order", type: "int")], of: "orders", in: "shop")
        s.setColumns([ColumnInfo(name: "id", type: "int"), ColumnInfo(name: "email", type: "text")], of: "users", in: "shop")
        s.setColumns([ColumnInfo(name: "phone", type: "text")], of: "people", in: "crm-eu")
        return s
    }
    /// Completes at `|`.
    private func complete(_ s: String) -> [CompletionItem] {
        let cursor = (s as NSString).range(of: "|").location
        return SQLCompleter.completions(text: s.replacingOccurrences(of: "|", with: ""), cursor: cursor, schema: schema(), database: "shop").items
    }

    func testAfterFromOnlyTablesAndSchemas() {
        XCTAssertEqual(complete("SELECT * FROM |").map(\.insertText), ["orders", "`order items`", "users", "shop", "`crm-eu`"])
        XCTAssertEqual(complete("SELECT * FROM orders o, us| WHERE 1").map(\.label), ["users"])
        XCTAssertEqual(complete("SELECT * FROM `ord|").map(\.insertText), ["orders`", "order items`"])
        XCTAssertEqual(complete("SELECT * FROM `ord|`").map(\.insertText), ["orders", "order items"])
    }

    func testColumnsOfAnotherSchemaAndOfAliases() {
        XCTAssertEqual(complete("SELECT p.| FROM `crm-eu`.people p").map(\.label), ["phone"])
        XCTAssertEqual(complete("SELECT * FROM `crm-eu`.|").map(\.label), ["people"])
        XCTAssertEqual(complete("SELECT `crm-eu`.people.| FROM `crm-eu`.people").map(\.label), ["phone"])
        XCTAssertEqual(complete("SELECT o.or| FROM orders AS o").map(\.insertText), ["`order`"], "a reserved word is quoted")
    }

    func testAColumnInTwoTablesNamesItsTable() {
        let items = complete("SELECT i| FROM orders o JOIN users u ON o.user_id = u.id").filter { $0.kind == .field }
        XCTAssertEqual(Set(items.map(\.insertText)), ["o.id", "u.id", "user_id", "email"])
    }

    func testNothingInsideTextAndComments() {
        XCTAssertTrue(complete("SELECT 'us|'").isEmpty)
        XCTAssertTrue(complete("SELECT 1 -- us|").isEmpty)
    }

    func testOpensByItselfWhereANameFollows() {
        func opens(_ s: String) -> Bool { SQLCompleter.opensByItself(text: s, cursor: (s as NSString).length) }
        XCTAssertTrue(opens("select u."))
        XCTAssertTrue(opens("select * from "))
        XCTAssertTrue(opens("select * from a left join "))
        XCTAssertTrue(opens("select `a b`."))
        XCTAssertFalse(opens("select 1."))
        XCTAssertFalse(opens("select 'from "))
        XCTAssertFalse(opens("select a "))
    }

    func testReferences() {
        let sql = "UPDATE a x JOIN b.c AS d ON x.id = d.id, (SELECT 1 FROM e) f SET x.y = 1"
        XCTAssertEqual(SQLCompleter.references(text: sql, cursor: 0), [.init(database: nil, table: "a", alias: "x"), .init(database: "b", table: "c", alias: "d"), .init(database: nil, table: "e", alias: nil)])
    }
}
