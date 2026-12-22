import XCTest
import NIOCore
import MySQLNIO
@testable import MokaDatabase

/// What the drivers do with a server's answers, from packets written by hand. No server is involved.
final class DriverTests: XCTestCase {
    private let capabilities: MySQLProtocol.CapabilityFlags = .clientDefault

    private func packet(_ bytes: [UInt8]) -> MySQLPacket { MySQLPacket(payload: ByteBuffer(bytes: bytes)) }
    private func text(_ s: String) -> [UInt8] { [UInt8(s.utf8.count)] + Array(s.utf8) }
    private func column(_ name: String, type: UInt8 = 253, characterSet: UInt8 = 45) -> [UInt8] {
        text("def") + text("") + text("t") + text("t") + text(name) + text(name) + [0x0C, characterSet, 0, 0xFF, 0, 0, 0, type, 0, 0, 0, 0, 0]
    }
    /// The end of a result: with CLIENT_DEPRECATE_EOF an OK that starts with 0xFE, or else the old packet.
    private func end(status: UInt16) -> [UInt8] {
        let s = [UInt8(status & 0xFF), UInt8(status >> 8)]
        return capabilities.contains(.CLIENT_DEPRECATE_EOF) ? [0xFE, 0, 0] + s + [0, 0] : [0xFE, 0, 0] + s
    }
    private func ok(affected: UInt8, status: UInt16) -> [UInt8] { [0, affected, 0, UInt8(status & 0xFF), UInt8(status >> 8), 0, 0] }

    @discardableResult
    private func feed(_ command: MySQLTextCommand, _ packets: [[UInt8]]) throws -> Bool {
        var done = false
        for p in packets {
            var packet = packet(p)
            let state = try command.handle(packet: &packet, capabilities: capabilities)
            // The library keeps its flag to itself.
            done = Mirror(reflecting: state).descendant("done") as? Bool ?? false
        }
        return done
    }

    func testACallAnswersWithSeveralResults() throws {
        XCTAssertTrue(capabilities.contains(.CLIENT_MULTI_RESULTS), "without it the server refuses a CALL that returns rows")
        let c = MySQLTextCommand(sql: "CALL p()", maxRows: 10)
        XCTAssertFalse(try feed(c, [[1], column("a"), text("1"), end(status: 0x000A)]))
        XCTAssertFalse(try feed(c, [[1], column("b"), text("2"), text("3"), end(status: 0x000A)]))
        XCTAssertTrue(try feed(c, [ok(affected: 0, status: 0x0003)]))
        XCTAssertEqual(c.earlier.map(\.columns), [["a"], ["b"]])
        XCTAssertEqual(c.earlier.last?.rows, [["2"], ["3"]])
        XCTAssertEqual(c.status, 0x0003, "the transaction flag comes with the last packet")
    }

    func testRowsPastTheLimitAreDroppedAndTheServerIsStoppedOnce() throws {
        let c = MySQLTextCommand(sql: "SELECT a", maxRows: 2)
        var stops = 0
        c.onOverflow = { stops += 1 }
        try feed(c, [[1], column("a"), text("1"), text("2"), text("3")])
        XCTAssertTrue(c.truncated)
        XCTAssertEqual(stops, 0, "a few rows are read to the end")
        try feed(c, Array(repeating: text("4"), count: MySQLTextCommand.overflow * 2))
        XCTAssertEqual(stops, 1)
        XCTAssertTrue(try feed(c, [end(status: 2)]))
        XCTAssertEqual(c.result.rows, [["1"], ["2"]])
    }

    func testRowsGoToTheSinkInsteadOfMemory() throws {
        final class Seen: @unchecked Sendable { var names: [String] = []; var rows: [[String?]] = [] }
        let seen = Seen()
        let c = MySQLTextCommand(sql: "SELECT a", maxRows: .max, sink: RowSink(columns: { n, _ in seen.names = n }, row: { r, _ in seen.rows.append(r) }))
        try feed(c, [[1], column("a"), text("1"), [0xFB], end(status: 2)])
        XCTAssertEqual(seen.names, ["a"])
        XCTAssertEqual(seen.rows, [["1"], [nil]])
        XCTAssertTrue(c.rows.isEmpty)
    }

    func testAnErrorWhileWritingEndsTheCommand() throws {
        let c = MySQLTextCommand(sql: "SELECT a", maxRows: .max, sink: RowSink(columns: { _, _ in }, row: { _, _ in throw DatabaseError.message("disk full") }))
        var stops = 0
        c.onOverflow = { stops += 1 }
        try feed(c, [[1], column("a"), text("1"), text("2")])
        XCTAssertEqual(stops, 1, "the server need not send the rest")
        XCTAssertThrowsError(try feed(c, [end(status: 2)])) { XCTAssertEqual($0.localizedDescription, "disk full") }
    }

    func testLimitOnTheServer() {
        XCTAssertEqual(MySQLDriver.serverLimit(for: "SELECT * FROM t", maxRows: 500), 501, "one more tells that there are more")
        XCTAssertEqual(MySQLDriver.serverLimit(for: "WITH x AS (SELECT 1) SELECT * FROM x", maxRows: 500), 501)
        XCTAssertNil(MySQLDriver.serverLimit(for: "SELECT * FROM t FOR UPDATE", maxRows: 500), "it locks every row it was asked to")
        XCTAssertNil(MySQLDriver.serverLimit(for: "SELECT * FROM t LOCK IN SHARE MODE", maxRows: 500))
        XCTAssertNil(MySQLDriver.serverLimit(for: "SELECT a INTO @x FROM t", maxRows: 500))
        XCTAssertNil(MySQLDriver.serverLimit(for: "INSERT INTO a SELECT * FROM b", maxRows: 500), "a write is never cut")
        XCTAssertNil(MySQLDriver.serverLimit(for: "WITH x AS (SELECT 1) DELETE FROM t", maxRows: 500))
        XCTAssertNil(MySQLDriver.serverLimit(for: "SELECT 1", maxRows: .max))
    }

    func testForeignKeysFromTheirColumns() {
        let keys = MySQLDriver.foreignKeys([
            ["fk_a", "d", "t", "x", "d", "p", "id", "NO ACTION", "CASCADE"],
            ["fk_a", "d", "t", "y", "d", "p", "id2", "NO ACTION", "CASCADE"],
            ["fk_b", "d", "t", "z", "e", "q", "id", "RESTRICT", "RESTRICT"],
        ])
        XCTAssertEqual(keys.map(\.columns), [["x", "y"], ["z"]])
        XCTAssertEqual(keys[0].referencedColumns, ["id", "id2"])
        XCTAssertEqual(keys[0].rules, "ON DELETE CASCADE")
        XCTAssertNil(keys[1].rules)
        XCTAssertEqual(keys[1].referencedDatabase, "e")
    }

    func testConditionsOfAForeignKey() {
        let k = ForeignKey(name: "fk", database: "d", table: "t", columns: ["user_id", "kind"], referencedDatabase: "d", referencedTable: "users", referencedColumns: ["id", "type"])
        XCTAssertEqual(k.referencedRow(["User_ID": "7", "kind": "it's"]), "`id` = '7' AND `type` = 'it\\'s'")
        XCTAssertNil(k.referencedRow(["user_id": nil, "kind": "a"]), "NULL points at nothing")
        XCTAssertEqual(k.referencingRows(["id": "0x0A", "type": "a"]), "`user_id` = 0x0A AND `kind` = 'a'")
    }

    // MARK: Files

    private func export(_ format: ResultFormat, rows: Int) throws -> (String, FullExport) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("moka-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("out." + format.rawValue)
        try "old".write(to: url, atomically: true, encoding: .utf8)
        let e = FullExport(format: format, table: "t", to: url)
        try e.sink.columns(["id", "name"], ["int", "varchar"])
        for i in 0..<rows { try e.sink.row([String(i), i == 1 ? nil : "n\(i)"], [:]) }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "old", "the file is replaced only when it is complete")
        try e.finish()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["out." + format.rawValue], "nothing is left behind")
        return (try String(contentsOf: url, encoding: .utf8), e)
    }

    func testAnExportWrittenInPiecesReadsAsOneFile() throws {
        let n = 2500
        let (csv, e) = try export(.csv, rows: n)
        XCTAssertEqual(e.count, n)
        let lines = csv.split(whereSeparator: \.isNewline)
        XCTAssertEqual(lines.count, n + 1, "one header and one line per row")
        XCTAssertEqual(lines.first, "id,name")
        let list = try JSONSerialization.jsonObject(with: Data(try export(.json, rows: n).0.utf8)) as? [[String: Any]]
        XCTAssertEqual(list?.count, n)
        XCTAssertTrue(list?[1]["name"] is NSNull)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: Data(try export(.json, rows: 0).0.utf8)) as? [Any])?.count, 0)
        let sql = try export(.insert, rows: n).0
        XCTAssertEqual(SQLText.split(sql).allSatisfy { $0.hasPrefix("INSERT INTO") }, true)
    }

    func testAnExportGivenUpLeavesNoFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("moka-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let e = FullExport(format: .csv, table: "t", to: dir.appendingPathComponent("a.csv"))
        try e.sink.columns(["a"], ["int"])
        try e.sink.row(["1"], [:])
        e.discard()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
    }

    // MARK: Table metadata

    func testManyReadersAtOnceAskForATableOnce() async throws {
        for _ in 0..<200 {
            let c = ScriptedConnection(ConnectionConfig(name: "a", kind: .mysql))
            c.tableColumns["t"] = [ColumnInfo(name: "id", type: "int")]
            let schema = SchemaCache()
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<8 { group.addTask { _ = try await schema.details(of: "t", in: "d", from: c) } }
                try await group.waitForAll()
            }
            XCTAssertEqual(c.columnRequests, 1)
        }
    }

    func testTableDetailsAreAskedOnce() async throws {
        let c = ScriptedConnection(ConnectionConfig(name: "a", kind: .mysql))
        c.tableColumns["t"] = [ColumnInfo(name: "id", type: "int", nullable: false, key: "PRI")]
        c.tableIndexes["t"] = [IndexInfo(name: "PRIMARY", columns: ["id"], unique: true)]
        let schema = SchemaCache()
        async let one = schema.details(of: "t", in: "d", from: c)
        async let two = schema.details(of: "t", in: "d", from: c)
        _ = try await (one, two)
        _ = await EditableTable.analyze(sql: "SELECT * FROM t", resultColumns: ["id"], defaultDatabase: "d", connection: c, schema: schema)
        XCTAssertEqual(c.columnRequests, 1)
        // A column the cache does not know: the table changed.
        c.tableColumns["t"]?.append(ColumnInfo(name: "name", type: "text"))
        let r = await EditableTable.analyze(sql: "SELECT * FROM t", resultColumns: ["id", "name"], defaultDatabase: "d", connection: c, schema: schema)
        guard case .success = r else { return XCTFail("\(r)") }
        XCTAssertEqual(c.columnRequests, 2)
    }
}
