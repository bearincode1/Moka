import XCTest
@testable import MokaDatabase

final class SQLFormatterTests: XCTestCase {
    private let selectBasics = "select a, b.c as x from t join u on t.id = u.id and u.ok = 1 where a > 1 or b is null group by a order by b desc limit 10"
    private let subquery = "select * from (select id from t where x in (1, 2, 3)) s"
    private let caseExpr = "select case when a=1 then 'x' else 'y' end from t"
    private let quoted = "select `Order`, \"Name\", 'it''s select' -- keep me\nfrom t"
    private let clickhouse = "select a from t final prewhere x=1 where y=2 settings max_threads=4 format JSONEachRow"
    private let insert = "insert into t (a,b) values (1,2)"
    private let update = "update t set a=1, b=2 where id=3"
    private let multi = "select 1; select 2"

    private func fmt(_ s: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        guard let r = SQLFormatter.format(s) else { XCTFail("nil for \(s)", file: file, line: line); return "" }
        return r
    }

    func testSelectBasics() {
        XCTAssertEqual(fmt(selectBasics), """
        SELECT
            a,
            b.c AS x
        FROM t
        JOIN u ON t.id = u.id
            AND u.ok = 1
        WHERE a > 1
            OR b IS NULL
        GROUP BY
            a
        ORDER BY
            b DESC
        LIMIT 10
        """)
    }

    func testSubqueryIndented() {
        XCTAssertEqual(fmt(subquery), """
        SELECT
            *
        FROM (
            SELECT
                id
            FROM t
            WHERE x IN (1, 2, 3)
        ) s
        """)
    }

    func testCase() {
        XCTAssertEqual(fmt(caseExpr), """
        SELECT
            CASE
                WHEN a = 1 THEN 'x'
                ELSE 'y'
            END
        FROM t
        """)
    }

    func testPreservesLiteralsCommentsQuoted() {
        XCTAssertEqual(fmt(quoted), "SELECT\n    `Order`,\n    \"Name\",\n    'it''s select' -- keep me\nFROM t")
    }

    func testClickHouseClauses() {
        XCTAssertEqual(fmt(clickhouse), """
        SELECT
            a
        FROM t
        FINAL
        PREWHERE x = 1
        WHERE y = 2
        SETTINGS max_threads=4
        FORMAT JSONEachRow
        """)
    }

    func testInsertUpdateDelete() {
        XCTAssertEqual(fmt(insert), "INSERT INTO t (a, b)\nVALUES (1, 2)")
        XCTAssertEqual(fmt(update), "UPDATE t\nSET\n    a = 1,\n    b = 2\nWHERE id = 3")
        XCTAssertEqual(fmt("delete from t where id=3"), "DELETE FROM t\nWHERE id = 3")
    }

    func testMultipleStatementsKeepDelimiters() {
        XCTAssertEqual(fmt(multi), "SELECT\n    1;\n\nSELECT\n    2")
        XCTAssertEqual(fmt("select 1;select 2;"), "SELECT\n    1;\n\nSELECT\n    2;")
    }

    func testIdempotent() {
        for s in [selectBasics, subquery, caseExpr, quoted, clickhouse, insert, update, multi,
                  "with a as (select 1) select * from a union all select 2",
                  "select count(*), x between 1 and 2 from t where a = -1 and b in (select 1) order by 1",
                  "select a -- c1\n, b /* c2 */ from t -- c3\nwhere x = 1 -- c4\n and y = 2"] {
            let once = fmt(s)
            XCTAssertEqual(fmt(once), once, "not idempotent for: \(s)")
        }
    }

    func testUnclosedStringReturnsNil() {
        XCTAssertNil(SQLFormatter.format("select 'oops"))
        XCTAssertNil(SQLFormatter.format("select /* oops"))
        XCTAssertNil(SQLFormatter.format("select `oops"))
    }

    func testLiteralsAndQuotedNamesUnchanged() {
        let out = fmt("select 'From Where', \"Select\" from `Group` where x = 'a\\'b'")
        XCTAssertTrue(out.contains("'From Where'"))
        XCTAssertTrue(out.contains("\"Select\""))
        XCTAssertTrue(out.contains("`Group`"))
        XCTAssertTrue(out.contains("'a\\'b'"))
    }

    func testBetweenAndDoesNotBreak() {
        XCTAssertEqual(fmt("select 1 from t where a between 1 and 2 and b = 3"),
                       "SELECT\n    1\nFROM t\nWHERE a BETWEEN 1 AND 2\n    AND b = 3")
    }

    func testUnionWithAndFunctionsKeepCase() {
        XCTAssertEqual(fmt("select Count(x), left(a, 2) from t union all select 1, 2"),
                       "SELECT\n    Count(x),\n    left(a, 2)\nFROM t\nUNION ALL\nSELECT\n    1,\n    2")
        XCTAssertEqual(fmt("with a as (select 1) select * from a"),
                       "WITH a AS (\n    SELECT\n        1\n)\nSELECT\n    *\nFROM a")
    }

    func testLongParenGroupBreaksPerItem() {
        let items = (1...30).map(String.init).joined(separator: ",")
        let out = fmt("select * from t where x in (\(items))")
        XCTAssertTrue(out.contains("IN (\n    1,\n    2,"), out)
        XCTAssertTrue(out.hasSuffix("30\n)"), out)
    }

    func testSemicolonNeverInsideComment() {
        for sql in ["select 1 -- c\n;\nselect 2", "select 1\n# c\n;"] {
            let out = fmt(sql)
            XCTAssertEqual(SQLText.split(out).count, SQLText.split(sql).count, out)
            XCTAssertEqual(fmt(out), out)
        }
        XCTAssertEqual(fmt("select 1 -- c\n;\nselect 2"), "SELECT\n    1 -- c\n;\n\nSELECT\n    2")
    }

    func testAmbiguousWordsKeepCaseInIdentifierPosition() {
        let out = fmt("select partition, format, settings, values, final from t order by values")
        XCTAssertEqual(out, "SELECT\n    partition,\n    format,\n    settings,\n    values,\n    final\nFROM t\nORDER BY\n    values")
        XCTAssertEqual(fmt(out), out)
        let ch = fmt("select a from t final settings max_threads=4 format JSON")
        XCTAssertEqual(ch, "SELECT\n    a\nFROM t\nFINAL\nSETTINGS max_threads=4\nFORMAT JSON")
        XCTAssertEqual(fmt(ch), ch)
        XCTAssertEqual(fmt("select sum(x) over (partition by a) from t limit 5 offset 2"),
                       "SELECT\n    sum(x) OVER (PARTITION BY a)\nFROM t\nLIMIT 5 OFFSET 2")
    }

    func testSettingsAndFormatBodiesKeepSpacing() {
        XCTAssertEqual(fmt("select 1 settings a=1,b = 2 format  CSV"), "SELECT\n    1\nSETTINGS a=1,b = 2\nFORMAT CSV")
    }

    func testTokenizer() {
        let toks = SQLText.tokens("select a.b, 'x' -- c\n/* d */ 1.5")!
        XCTAssertEqual(toks.filter { $0.kind != .whitespace }.map(\.text),
                       ["select", "a", ".", "b", ",", "'x'", "-- c", "/* d */", "1.5"])
        XCTAssertNil(SQLText.tokens("select \"abc"))
    }

    func testPrefixedLiteralsRoundTrip() {
        for lit in ["X'0A'", "b'0101'", "N'abc'", "_utf8mb4'abc'"] {
            let sql = "select * from t where id = \(lit)"
            let once = fmt(sql)
            XCTAssertTrue(once.contains("= \(lit)"), once)
            XCTAssertEqual(fmt(once), once)
        }
    }

    func testDoubleDashWithoutSpaceStaysAComment() {
        let out = fmt("select x from t where x = 1 --2")
        XCTAssertTrue(out.contains("--2"), out)
        XCTAssertFalse(out.contains("- -2"), out)
        XCTAssertEqual(fmt(out), out)
    }

    func testAdjacentMinusNeverBecomesComment() {
        for sql in ["select 1 - -1", "select - -1", "select a - -b from t"] {
            let out = fmt(sql)
            XCTAssertFalse(out.contains("--"), out)
            XCTAssertEqual(fmt(out), out)
        }
    }
}
