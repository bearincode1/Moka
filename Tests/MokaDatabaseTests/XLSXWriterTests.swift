import XCTest
import Foundation
@testable import MokaDatabase

final class XLSXWriterTests: XCTestCase {
    private func tempFile(_ name: String, _ data: Data) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func unzip(_ args: [String]) throws -> (Int32, Data) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, data)
    }

    private func sheet(_ r: QueryResult, rows: [Int]? = nil) throws -> String {
        let url = try tempFile("w.xlsx", XLSXWriter.workbook(r, rows: rows, sheetName: "Results"))
        let (status, data) = try unzip(["-p", url.path, "xl/worksheets/sheet1.xml"])
        XCTAssertEqual(status, 0)
        return String(decoding: data, as: UTF8.self)
    }

    private let typed = QueryResult(
        columns: ["id", "amount", "created", "day", "name"],
        columnTypes: ["int", "decimal(10,2)", "datetime", "date", "varchar"],
        rows: [["1", "9.50", "2026-12-01 10:20:30", "2026-12-01", "Zoë & <co>"],
               [nil, "abc", nil, nil, nil]])

    func testZipRoundTrip() throws {
        var z = ZipWriter()
        z.add(path: "a.txt", data: Data("hello zip".utf8))
        z.add(path: "dir/b.txt", data: Data("second".utf8))
        let url = try tempFile("t.zip", z.finish())
        XCTAssertEqual(try unzip(["-t", url.path]).0, 0)
        let (s, d) = try unzip(["-p", url.path, "a.txt"])
        XCTAssertEqual(s, 0)
        XCTAssertEqual(String(decoding: d, as: UTF8.self), "hello zip")
    }

    func testWorkbookIsValidZipWithParts() throws {
        let url = try tempFile("w.xlsx", XLSXWriter.workbook(typed, rows: nil, sheetName: "Results"))
        let parts = ["[Content_Types].xml", "_rels/.rels", "xl/workbook.xml", "xl/_rels/workbook.xml.rels",
                     "xl/styles.xml", "xl/worksheets/sheet1.xml"]
        let (_, listing) = try unzip(["-Z1", url.path])
        let names = String(decoding: listing, as: UTF8.self).split(separator: "\n").map(String.init)
        XCTAssertEqual(Set(names), Set(parts))
        XCTAssertEqual(names.count, parts.count)
        for part in parts {
            let (s, d) = try unzip(["-p", url.path, part.replacingOccurrences(of: "[", with: "\\[")])
            XCTAssertEqual(s, 0, part)
            XCTAssertNoThrow(try XMLDocument(data: d, options: []), part)
        }
    }

    func testCellTypes() throws {
        let x = try sheet(typed)
        XCTAssertTrue(x.contains(#"<c r="A2" t="n"><v>1</v></c>"#), x)
        XCTAssertTrue(x.contains(#"<c r="B2" t="n"><v>9.50</v></c>"#), x)
        XCTAssertTrue(x.contains(#"<c r="C2" s="3"><v>46357.43090277778</v></c>"#), x)
        XCTAssertTrue(x.contains(#"<c r="D2" s="2"><v>46357</v></c>"#), x)
        XCTAssertTrue(x.contains(#"<c r="E2" t="inlineStr"><is><t xml:space="preserve">Zoë &amp; &lt;co&gt;</t></is></c>"#), x)
        XCTAssertTrue(x.contains(#"<c r="B3" t="inlineStr"><is><t xml:space="preserve">abc</t></is></c>"#), x)
        for ref in ["A3", "C3", "D3", "E3"] { XCTAssertFalse(x.contains(#"r="\#(ref)""#), ref) }
    }

    func testHeaderFrozenBoldAutofilter() throws {
        let x = try sheet(typed)
        XCTAssertTrue(x.contains(#"ySplit="1""#) && x.contains(#"state="frozen""#) && x.contains("<pane"), x)
        XCTAssertTrue(x.contains(#"<autoFilter ref="A1:E3"/>"#), x)
        XCTAssertTrue(x.contains(#"<c r="A1" s="1" t="inlineStr">"#), x)
    }

    func testSanitizedSheetName() {
        XCTAssertEqual(XLSXWriter.sanitizedSheetName("a/b:c*d?e[f]g\\h"), "abcdefgh")
        XCTAssertEqual(XLSXWriter.sanitizedSheetName(String(repeating: "n", count: 40)).count, 31)
        XCTAssertEqual(XLSXWriter.sanitizedSheetName(""), "Results")
    }

    func testEmptyAndLongValues() throws {
        let empty = try sheet(QueryResult(columns: ["a"]))
        XCTAssertTrue(empty.contains(#"r="A1""#))
        XCTAssertFalse(empty.contains(#"r="A2""#))
        let none = try sheet(QueryResult())
        XCTAssertTrue(none.contains("<sheetData"))

        let long = String(repeating: "x", count: 40_000)
        let x = try sheet(QueryResult(columns: ["a"], rows: [[long], ["a\u{1}b"]]))
        XCTAssertTrue(x.contains(String(repeating: "x", count: 32_766) + "…<"))
        XCTAssertFalse(x.contains(String(repeating: "x", count: 32_767)))
        XCTAssertTrue(x.contains(">ab<"))
        XCTAssertFalse(x.contains("\u{1}"))
    }

    func testLongIntegersStayStrings() throws {
        let r = QueryResult(columns: ["id"], columnTypes: ["bigint"],
                            rows: [["9007199254740993"], ["123456789012345"]])
        let x = try sheet(r)
        XCTAssertTrue(x.contains(#"<c r="A2" t="inlineStr"><is><t xml:space="preserve">9007199254740993</t></is></c>"#), x)
        XCTAssertTrue(x.contains(#"<c r="A3" t="n"><v>123456789012345</v></c>"#), x)
    }

    func testTrailingFractionZerosDoNotCountAsSignificant() throws {
        let r = QueryResult(columns: ["v"], columnTypes: ["decimal"], rows: [["12345678.10000000"], ["9007199254740993"]])
        let x = try sheet(r)
        XCTAssertTrue(x.contains(#"<c r="A2" t="n"><v>12345678.10000000</v></c>"#), x)
        XCTAssertTrue(x.contains(#"<c r="A3" t="inlineStr">"#), x)
    }
}
