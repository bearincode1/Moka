import XCTest
@testable import MokaDatabase

final class NumberTextTests: XCTestCase {
    func testWhatIsANumberInSQL() {
        for yes in ["0", "12", "-1.5", "+3", "1.", ".5", "1e5", "2.5E-3", "007"] { XCTAssertTrue(NumberText.isNumber(yes), yes) }
        for no in ["", "-", ".", "1a", "1 ", "1\n", "e5", "1e", "1e+", "1.2.3", "0x1F", "\u{0663}", "NaN", "1,5"] { XCTAssertFalse(NumberText.isNumber(no), no) }
    }
    func testJSONIsStricter() {
        for yes in ["0", "-0.5", "10", "1e5"] { XCTAssertTrue(NumberText.isNumber(yes, strict: true), yes) }
        for no in ["+3", "007", "1.", ".5", "-", ""] { XCTAssertFalse(NumberText.isNumber(no, strict: true), no) }
    }
}

final class ResultTests: XCTestCase {
    let result = QueryResult(columns: ["id", "name", "note"], columnTypes: ["int", "varchar(20)", "text"],
                             rows: [["1", "Ann, \"A\"", nil], ["2", "Bob", "line1\nline2"], ["3", "O'Neil", ""]])

    func testTextTable() {
        XCTAssertEqual(ResultExport.textTable(result), """
        ```
        id | name     | note
        ---+----------+------------
        1  | Ann, "A" | NULL
        2  | Bob      | line1⏎line2
        3  | O'Neil   |
        ```
        """)
    }

    func testTextTableTruncatesAndCountsCharacters() {
        let long = String(repeating: "x", count: 70)
        let r = QueryResult(columns: ["a", "b"], rows: [[long, "Zoë 🚀"], ["s", "abcdef"]])
        let lines = ResultExport.textTable(r).components(separatedBy: "\n")
        XCTAssertTrue(lines[3].hasPrefix(String(repeating: "x", count: 59) + "… | Zoë 🚀"))
        XCTAssertEqual(lines[3].count, 60 + 3 + 5)
        XCTAssertEqual(lines[4], "s" + String(repeating: " ", count: 59) + " | abcdef")
        XCTAssertEqual(lines[2], String(repeating: "-", count: 61) + "+" + "-------")
    }

    func testTextTableEmpty() {
        let r = QueryResult(columns: ["id", "name"], rows: [])
        XCTAssertEqual(ResultExport.textTable(r), "```\nid | name\n---+-----\n```")
        XCTAssertEqual(ResultExport.textTable(QueryResult()), "")
    }

    func testCopyPreferenceDefaults() {
        let d = UserDefaults.standard
        let saved = (d.object(forKey: "moka.db.copyFormat"), d.object(forKey: "moka.db.copyHeader"))
        defer { d.set(saved.0, forKey: "moka.db.copyFormat"); d.set(saved.1, forKey: "moka.db.copyHeader") }
        d.removeObject(forKey: "moka.db.copyFormat"); d.removeObject(forKey: "moka.db.copyHeader")
        XCTAssertEqual(CopyPreference.format, .tsv)
        XCTAssertFalse(CopyPreference.includeHeader)
        CopyPreference.format = .json
        XCTAssertEqual(CopyPreference.format, .json)
        CopyPreference.format = .xlsx
        XCTAssertEqual(CopyPreference.format, .json)
    }

    func testCSV() {
        XCTAssertEqual(ResultExport.csv(result), "id,name,note\n1,\"Ann, \"\"A\"\"\",\n2,Bob,\"line1\nline2\"\n3,O'Neil,")
        XCTAssertEqual(ResultExport.csv(result, rows: [1], header: false), "2,Bob,\"line1\nline2\"")
    }

    func testTSV() {
        XCTAssertEqual(ResultExport.tsv(result, rows: [0, 1], header: true), "id\tname\tnote\n1\tAnn, \"A\"\t\n2\tBob\tline1 line2")
    }

    func testJSON() throws {
        let json = ResultExport.json(result)
        let obj = try JSONSerialization.jsonObject(with: Data(json.utf8)) as! [[String: Any]]
        XCTAssertEqual(obj.count, 3)
        XCTAssertEqual(obj[0]["id"] as? Int, 1)
        XCTAssertEqual(obj[0]["name"] as? String, "Ann, \"A\"")
        XCTAssertTrue(obj[0]["note"] is NSNull)
        XCTAssertEqual(obj[1]["note"] as? String, "line1\nline2")
        XCTAssertEqual(ResultExport.json(QueryResult()), "[]")
    }

    func testInsert() {
        XCTAssertEqual(ResultExport.insertSQL(result, table: "people", rows: [0, 2]),
                       "INSERT INTO `people` (`id`, `name`, `note`) VALUES (1, 'Ann, \"A\"', NULL);\nINSERT INTO `people` (`id`, `name`, `note`) VALUES (3, 'O\\'Neil', '');")
    }

    func testTableNameHint() {
        XCTAssertEqual(SQLText.tableName(in: "SELECT * FROM `shop`.`orders` LIMIT 5"), "orders")
        XCTAssertEqual(SQLText.tableName(in: "select 1"), nil)
    }

    // MARK: ClickHouse parsing

    func testClickHouseParse() throws {
        let body = """
        ["big", "s", "n", "d", "arr", "dt"]
        ["UInt64", "String", "Nullable(Nothing)", "Decimal(18, 2)", "Array(UInt8)", "Date"]
        [18446744073709551615, "a\\"b\\nc", null, 1.10, [1,2], "2024-01-02"]
        [1, "\\u00e9\\ud83d\\ude00", null, 2, [], "2024-01-03"]

        """
        let p = try ClickHouseDriver.parseResult(Data(body.utf8), maxRows: 100)
        XCTAssertEqual(p.columns, ["big", "s", "n", "d", "arr", "dt"])
        XCTAssertEqual(p.types[2], "Nullable(Nothing)")
        XCTAssertEqual(p.rows.count, 2)
        XCTAssertEqual(p.rows[0][0], "18446744073709551615")
        XCTAssertEqual(p.rows[0][1], "a\"b\nc")
        XCTAssertNil(p.rows[0][2])
        XCTAssertEqual(p.rows[0][3], "1.10")
        XCTAssertEqual(p.rows[0][4], "[1,2]")
        XCTAssertEqual(p.rows[1][1], "é😀")
        XCTAssertFalse(p.truncated)
    }

    func testClickHouseTruncationAndEmpty() throws {
        let body = "[\"x\"]\n[\"UInt8\"]\n[1]\n[2]\n[3]\n"
        let p = try ClickHouseDriver.parseResult(Data(body.utf8), maxRows: 2)
        XCTAssertEqual(p.rows.count, 2)
        XCTAssertTrue(p.truncated)
        let e = try ClickHouseDriver.parseResult(Data("[\"x\"]\n[\"UInt8\"]\n".utf8), maxRows: 5)
        XCTAssertEqual(e.columns, ["x"])
        XCTAssertTrue(e.rows.isEmpty)
        XCTAssertTrue(try ClickHouseDriver.parseResult(Data(), maxRows: 5).columns.isEmpty)
    }

    func testClickHouseErrorParsing() {
        let body = "Code: 62. DB::Exception: Syntax error: failed at position 1 ('SELEC'). (SYNTAX_ERROR) (version 24.8.1.1 (official build))\n"
        guard case .message(let m) = ClickHouseDriver.parseError(Data(body.utf8), status: 400) else { return XCTFail() }
        XCTAssertTrue(m.hasPrefix("Syntax error"), m)
        XCTAssertFalse(m.contains("version"))
        if case .cancelled = ClickHouseDriver.parseError(Data("Code: 394. DB::Exception: Query was cancelled. (QUERY_WAS_CANCELLED)".utf8), status: 500) {} else { XCTFail() }
    }

    func testClickHouseErrorWrittenInJSONOutputFormat() {
        // Newer ClickHouse servers write the exception inside the requested
        // output format: empty name/type rows, then the message as a JSON string.
        let body = "[]\n[]\n[\"Code: 60. DB::Exception: Unknown table expression identifier 'wsm_x' in scope SELECT * FROM wsm_x. Maybe you meant db.wsm_y?. (UNKNOWN_TABLE) (version 25.3.1.1 (official build))\"]\n"
        guard case .message(let m) = ClickHouseDriver.parseError(Data(body.utf8), status: 404) else { return XCTFail() }
        XCTAssertEqual(m, "Unknown table expression identifier 'wsm_x' in scope SELECT * FROM wsm_x. Maybe you meant db.wsm_y?. (UNKNOWN_TABLE)")
        let obj = #"{"exception": "Code: 62. DB::Exception: Syntax error. (SYNTAX_ERROR) (version 25.3.1.1)"}"#
        guard case .message(let m2) = ClickHouseDriver.parseError(Data(obj.utf8), status: 400) else { return XCTFail() }
        XCTAssertEqual(m2, "Syntax error. (SYNTAX_ERROR)")
    }

    func testJSONLiteRoundTrip() throws {
        let v = try JSONLite.parse(#"{"a":[1,2.50,"x"],"b":null,"c":{"d":true}}"#)
        XCTAssertEqual(v.render(), #"{"a":[1,2.50,"x"],"b":null,"c":{"d":true}}"#)
    }

    func testCSVFormatHonoursHeaderFlag() {
        XCTAssertFalse(ResultFormat.csv.encode(result, table: "t", header: false).hasPrefix("id,name,note"))
        XCTAssertTrue(ResultFormat.csv.encode(result, table: "t", header: true).hasPrefix("id,name,note"))
    }
}
