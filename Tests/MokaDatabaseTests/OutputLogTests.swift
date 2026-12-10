import XCTest
import NIOCore
@testable import MokaDatabase

final class OutputLogTests: XCTestCase {
    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [RunEvent] = []
        func add(_ e: RunEvent) { lock.lock(); items.append(e); lock.unlock() }
        var events: [RunEvent] { lock.lock(); defer { lock.unlock() }; return items }
    }

    private func tag(_ e: RunEvent) -> String {
        switch e {
        case .started(let i, _, _): return "started(\(i))"
        case .finished(let i, _): return "finished(\(i))"
        case .failed(let i, let m): return "failed(\(i),\(m))"
        case .info(let s): return "info(\(s))"
        }
    }

    private let config = ConnectionConfig(name: "t", kind: .mysql)

    func testTwoStatementScriptEmitsEvents() async throws {
        let box = Box()
        _ = try await ScriptRunner.run("select 1; update t set a=1", config: config, database: "d", sendsUse: true,
                                       onEvent: { box.add($0) }) { _, _ in QueryResult() }
        XCTAssertEqual(box.events.map(tag), ["started(0)", "finished(0)", "started(1)", "finished(1)"])
    }

    func testFailureStopsAndEmitsFailed() async {
        struct Boom: Error, LocalizedError { var errorDescription: String? { "boom" } }
        let box = Box()
        let n = Box()
        do {
            _ = try await ScriptRunner.run("select 1; update t set a=1; select 3", config: config, database: nil, sendsUse: true,
                                           onEvent: { box.add($0) }) { stmt, _ in
                if stmt.hasPrefix("update") { throw Boom() }
                n.add(.info(stmt))
                return QueryResult()
            }
            XCTFail("expected throw")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Statement 2 of 3 failed"))
        }
        XCTAssertEqual(box.events.map(tag), ["started(0)", "finished(0)", "started(1)", "failed(1,boom)"])
        XCTAssertEqual(n.events.count, 1)
    }

    func testUseEmitsInfoAndStartedCarriesNewDatabase() async throws {
        let box = Box()
        _ = try await ScriptRunner.run("use shop; select 1", config: config, database: "old", sendsUse: false,
                                       onEvent: { box.add($0) }) { _, _ in QueryResult() }
        XCTAssertEqual(box.events.map(tag), ["started(0)", "info(Database changed to shop)", "finished(0)", "started(1)", "finished(1)"])
        if case .started(_, _, let db) = box.events[3] { XCTAssertEqual(db, "shop") } else { XCTFail() }
    }

    func testOutputLogTexts() {
        let log = OutputLog()
        let now = Date()
        var r = QueryResult(columns: ["a"], rows: [["1"], ["2"], ["3"]], elapsed: 0.0124)
        log.append(.finished(index: 0, result: r), at: now)
        XCTAssertEqual(log.entries.last?.text, "3 rows retrieved in 12 ms")
        r.truncated = true
        log.append(.finished(index: 0, result: r), at: now)
        XCTAssertEqual(log.entries.last?.text, "3 rows retrieved in 12 ms (truncated at LIMIT)")
        log.append(.finished(index: 0, result: QueryResult(affectedRows: 2, elapsed: 0.5)), at: now)
        XCTAssertEqual(log.entries.last?.text, "2 rows affected in 500 ms")
        log.append(.finished(index: 0, result: QueryResult(elapsed: 0.001)), at: now)
        XCTAssertEqual(log.entries.last?.text, "completed in 1 ms")

        log.clear()
        var w = QueryResult(affectedRows: 1, elapsed: 0.01)
        w.warnings = ["Data truncated for column 'a'"]
        log.append(.finished(index: 0, result: w), at: now)
        XCTAssertEqual(log.entries.count, 2)
        XCTAssertEqual(log.entries[1].severity, .warning)
        XCTAssertEqual(log.entries[1].text, "Data truncated for column 'a'")

        log.clear()
        let long = String(repeating: "x", count: 50) + "\n" + String(repeating: "y", count: 150)
        log.append(.started(index: 0, sql: long, database: "billing"), at: now)
        let oneLine = long.replacingOccurrences(of: "\n", with: " ")
        XCTAssertEqual(log.entries[0].text, "[billing] " + String(oneLine.prefix(120)))
        XCTAssertEqual(log.entries[0].statementSQL, long)

        log.append(.failed(index: 0, message: "bad"), at: now)
        XCTAssertEqual(log.entries.last?.severity, .error)
        XCTAssertEqual(log.entries.last?.text, "bad")
    }

    func testOutputLogCap() {
        let log = OutputLog()
        for i in 0..<1005 { log.append(.info("m\(i)"), at: Date()) }
        XCTAssertEqual(log.entries.count, 1000)
        XCTAssertEqual(log.entries.first?.text, "m5")
        XCTAssertEqual(log.entries.last?.text, "m1004")
    }

    func testDefaultOnEventExtensionEmitsNothing() async throws {
        final class Fake: DatabaseConnection, @unchecked Sendable {
            let config = ConnectionConfig(name: "f", kind: .mysql)
            func execute(_ sql: String, maxRows: Int) async throws -> QueryResult { QueryResult(message: "ok") }
            func execute(_ sql: String, maxRows: Int, database: String?) async throws -> QueryResult { QueryResult(message: "ok3") }
            func databases() async throws -> [String] { [] }
            func tables(in database: String) async throws -> [TableInfo] { [] }
            func columns(of table: String, in database: String) async throws -> [ColumnInfo] { [] }
            func indexes(of table: String, in database: String) async throws -> [IndexInfo] { [] }
            func createStatement(of table: String, in database: String) async throws -> String { "" }
            func cancelCurrentQuery() async {}
            func close() async {}
        }
        let box = Box()
        let r = try await Fake().execute("x", maxRows: 1, database: nil, onEvent: { box.add($0) })
        XCTAssertEqual(r.message, "ok3")
        XCTAssertTrue(box.events.isEmpty)
    }

    func testStartedWithoutDatabaseOmitsBrackets() {
        let log = OutputLog()
        log.append(.started(index: 0, sql: "select 1", database: nil))
        log.append(.started(index: 1, sql: "select 2", database: ""))
        log.append(.started(index: 2, sql: "select 3", database: "d"))
        XCTAssertEqual(log.entries.map(\.text), ["select 1", "select 2", "[d] select 3"])
    }
}

final class EOFWarningTests: XCTestCase {
    private func buf(_ bytes: [UInt8]) -> ByteBuffer { ByteBuffer(bytes: bytes) }

    func testClassicEOF() {
        XCTAssertEqual(MySQLTextCommand.eofWarningCount(buf([0xFE, 3, 0, 2, 0])), 3)
        XCTAssertEqual(MySQLTextCommand.eofWarningCount(buf([0xFE, 0, 0, 2, 0])), 0)
        XCTAssertEqual(MySQLTextCommand.eofWarningCount(buf([0xFE, 0x00, 0x01, 2, 0])), 256)
        XCTAssertNil(MySQLTextCommand.eofWarningCount(buf([0xFE])))
    }

    func testDeprecateEOFOKStyle() {
        // 0xFE, affected 0, insert id 0, status 0x0002, warnings 3
        XCTAssertEqual(MySQLTextCommand.eofWarningCount(buf([0xFE, 0, 0, 2, 0, 3, 0]), deprecateEOF: true), 3)
        XCTAssertEqual(MySQLTextCommand.eofWarningCount(buf([0xFE, 0, 0, 2, 0, 0, 0]), deprecateEOF: true), 0)
    }
}
