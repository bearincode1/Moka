import XCTest
@testable import IDEmDatabase

/// Starts a throwaway ClickHouse server (skipped if the binary is missing).
final class ClickHouseIntegrationTests: XCTestCase {
    static var process: Process?
    static var dir: String?
    static let port = 18123

    override class func setUp() {
        super.setUp()
        guard FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/clickhouse") else { return }
        let dir = NSTemporaryDirectory() + "idem-ch-\(UUID().uuidString)"
        for sub in ["data", "tmp", "uf"] { try? FileManager.default.createDirectory(atPath: dir + "/" + sub, withIntermediateDirectories: true) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/clickhouse")
        p.arguments = ["server", "--", "--http_port=\(port)", "--tcp_port=19000", "--path=\(dir)/data/", "--tmp_path=\(dir)/tmp/",
                       "--user_files_path=\(dir)/uf/", "--logger.console=0", "--logger.log=\(dir)/log.txt", "--logger.errorlog=\(dir)/err.txt"]
        var env = ProcessInfo.processInfo.environment
        env["CLICKHOUSE_WATCHDOG_ENABLE"] = "0"
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return }
        process = p; Self.dir = dir
        // Wait for HTTP.
        for _ in 0..<60 {
            if let u = URL(string: "http://127.0.0.1:\(port)/ping"), let d = try? Data(contentsOf: u), String(decoding: d, as: UTF8.self).contains("Ok") { return }
            Thread.sleep(forTimeInterval: 1)
        }
    }

    override class func tearDown() {
        process?.terminate()
        process?.waitUntilExit()
        if let dir { try? FileManager.default.removeItem(atPath: dir) }
        process = nil
        super.tearDown()
    }

    func connect(readOnly: Bool = false) async throws -> DatabaseConnection {
        guard Self.process != nil else { throw XCTSkip("clickhouse binary not available") }
        let cfg = ConnectionConfig(name: "ch", kind: .clickhouse, host: "127.0.0.1", port: Self.port, user: "default", readOnly: readOnly)
        do { return try await DatabaseClient.connect(cfg, password: nil) }
        catch { throw XCTSkip("ClickHouse server did not start: \(error)") }
    }

    func testEndToEnd() async throws {
        let c = try await connect()
        _ = try await c.execute("DROP DATABASE IF EXISTS idem_t", maxRows: 10)
        let setup = try await c.execute("""
            CREATE DATABASE idem_t;
            CREATE TABLE idem_t.people (id UInt32, name String, note Nullable(String), score Decimal(10,2)) ENGINE = MergeTree ORDER BY id;
            INSERT INTO idem_t.people VALUES (1, 'Ann', NULL, 1.10), (2, 'Bob; "B"', 'x', 2.50), (3, 'Cy', 'y', 3);
            SELECT count() AS n FROM idem_t.people
            """, maxRows: 100)
        XCTAssertEqual(setup.rows, [["3"]])
        XCTAssertNotNil(setup.message)   // summary of earlier statements

        let r = try await c.execute("SELECT * FROM people ORDER BY id", maxRows: 100, database: "idem_t")
        XCTAssertEqual(r.columns, ["id", "name", "note", "score"])
        XCTAssertEqual(r.columnTypes[2], "Nullable(String)")
        XCTAssertEqual(r.rows.count, 3)
        XCTAssertNil(r.rows[0][2])
        XCTAssertEqual(r.rows[1][1], "Bob; \"B\"")
        XCTAssertEqual(r.rows[0][3], "1.1")
        XCTAssertFalse(r.truncated)

        let limited = try await c.execute("SELECT number FROM numbers(1000)", maxRows: 10)
        XCTAssertEqual(limited.rows.count, 10)
        XCTAssertTrue(limited.truncated)

        let empty = try await c.execute("SELECT * FROM idem_t.people WHERE id > 100", maxRows: 10)
        XCTAssertEqual(empty.columns.count, 4)
        XCTAssertTrue(empty.rows.isEmpty)

        let ins = try await c.execute("INSERT INTO idem_t.people VALUES (4, 'Di', NULL, 4)", maxRows: 10)
        XCTAssertEqual(ins.affectedRows, 1)

        // USE tracked client side
        let used = try await c.execute("USE idem_t; SELECT count() FROM people", maxRows: 10)
        XCTAssertEqual(used.rows, [["4"]])

        // Errors
        do { _ = try await c.execute("SELEC 1", maxRows: 10); XCTFail("expected error") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Syntax error"), "\(error)") }

        // Schema
        let dbs = try await c.databases()
        XCTAssertTrue(dbs.contains("idem_t") && dbs.contains("system"))
        let tables = try await c.tables(in: "idem_t")
        XCTAssertEqual(tables.map(\.name), ["people"])
        XCTAssertEqual(tables[0].kind, .table)
        XCTAssertEqual(tables[0].engine, "MergeTree")
        let cols = try await c.columns(of: "people", in: "idem_t")
        XCTAssertEqual(cols.map(\.name), ["id", "name", "note", "score"])
        XCTAssertTrue(cols[2].nullable)
        XCTAssertEqual(cols[0].key, "PRI")
        let idx = try await c.indexes(of: "people", in: "idem_t")
        XCTAssertEqual(idx.first?.columns, ["id"])
        let ddl = try await c.createStatement(of: "people", in: "idem_t")
        XCTAssertTrue(ddl.contains("CREATE TABLE idem_t.people"), ddl)

        _ = try await c.execute("DROP DATABASE idem_t", maxRows: 10)
        await c.close()
    }

    func testReadOnlyGuard() async throws {
        let c = try await connect(readOnly: true)
        do { _ = try await c.execute("CREATE DATABASE nope", maxRows: 10); XCTFail("should be refused") }
        catch let e as DatabaseError { if case .readOnly = e {} else { XCTFail("\(e)") } }
        let r = try await c.execute("SELECT 1", maxRows: 10)
        XCTAssertEqual(r.rows, [["1"]])
        await c.close()
    }

    func testBadCredentials() async throws {
        guard Self.process != nil else { throw XCTSkip("clickhouse binary not available") }
        let cfg = ConnectionConfig(name: "ch", kind: .clickhouse, host: "127.0.0.1", port: Self.port, user: "nobody")
        do { _ = try await DatabaseClient.connect(cfg, password: "x"); XCTFail("expected auth failure") } catch {}
        let dead = ConnectionConfig(name: "ch", kind: .clickhouse, host: "127.0.0.1", port: 1, user: "default")
        do { _ = try await DatabaseClient.connect(dead, password: nil); XCTFail("expected connection failure") } catch {}
    }

    func testCancel() async throws {
        let c = try await connect()
        let start = Date()
        let t = Task { try await c.execute("SELECT sleepEachRow(1) FROM numbers(30) SETTINGS max_block_size = 1", maxRows: 100) }
        try await Task.sleep(nanoseconds: 1_200_000_000)
        await c.cancelCurrentQuery()
        do { _ = try await t.value; XCTFail("expected cancellation") }
        catch let e as DatabaseError { if case .cancelled = e {} else { XCTFail("\(e)") } }
        XCTAssertLessThan(Date().timeIntervalSince(start), 15)
        let r = try await c.execute("SELECT 2", maxRows: 1)
        XCTAssertEqual(r.rows, [["2"]])
        await c.close()
    }
}

/// MySQL 8.4 in docker (skipped when the docker daemon is not running).
final class MySQLIntegrationTests: XCTestCase {
    static let port = 13306
    static var started = false

    static func docker(_ args: [String]) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/local/bin/docker")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = pipe
        do { try p.run() } catch { return (-1, "") }
        let d = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: d, as: UTF8.self))
    }

    override class func setUp() {
        super.setUp()
        guard FileManager.default.isExecutableFile(atPath: "/usr/local/bin/docker"), docker(["info", "--format", "{{.ServerVersion}}"]).0 == 0 else { return }
        _ = docker(["rm", "-f", "idem-mysql-test"])
        let (code, _) = docker(["run", "-d", "--rm", "--name", "idem-mysql-test", "-e", "MYSQL_ROOT_PASSWORD=test", "-p", "\(port):3306", "mysql:8.4"])
        started = code == 0
    }

    override class func tearDown() {
        if started { _ = docker(["stop", "idem-mysql-test"]) }
        super.tearDown()
    }

    func connect(tls: Bool) async throws -> DatabaseConnection {
        guard Self.started else { throw XCTSkip("docker daemon not running; MySQL integration skipped") }
        let cfg = ConnectionConfig(name: "my", kind: .mysql, host: "127.0.0.1", port: Self.port, user: "root", useTLS: tls, tlsVerify: false)
        var last: Error?
        for _ in 0..<60 {
            do { return try await DatabaseClient.connect(cfg, password: "test") } catch { last = error; try await Task.sleep(nanoseconds: 1_000_000_000) }
        }
        throw XCTSkip("MySQL did not become ready: \(String(describing: last))")
    }

    func testEndToEndWithTLS() async throws {
        let c = try await connect(tls: true)
        try await exercise(c)
    }

    func testPlainCachingSha2() async throws {
        let c = try await connect(tls: false)
        let r = try await c.execute("SELECT 1 AS one", maxRows: 10)
        XCTAssertEqual(r.rows, [["1"]])
        await c.close()
    }

    /// Edits through the same model / SQL generator / executor the grid uses.
    func testEditableTableDataRoundTrip() async throws {
        let c = try await connect(tls: false)
        _ = try await c.execute("DROP DATABASE IF EXISTS idem_edit", maxRows: 10)
        _ = try await c.execute("""
            CREATE DATABASE idem_edit;
            CREATE TABLE idem_edit.items (tenant INT NOT NULL, code VARCHAR(20) NOT NULL, label TEXT NULL, qty INT NOT NULL DEFAULT 7, price DECIMAL(10,2) NULL, PRIMARY KEY (tenant, code));
            INSERT INTO idem_edit.items VALUES (1, 'a', 'first', 1, 1.50), (1, 'b''q', 'second', 2, NULL), (2, 'a', 'third', 3, 3.25)
            """, maxRows: 10)

        // Same detection path as the console.
        let sql = "SELECT * FROM idem_edit.items ORDER BY tenant, code"
        let r = try await c.execute(sql, maxRows: 100)
        let resolved = await EditableTable.analyze(sql: sql, resultColumns: r.columns, defaultDatabase: nil, connection: c)
        guard case .success(let table) = resolved else { return XCTFail("not editable: \(resolved)") }
        XCTAssertEqual(table.keyColumns, ["tenant", "code"])
        XCTAssertEqual(r.rows.count, 3)

        var m = PendingChangeModel(table: table, rows: r.rows)
        let tricky = #"O'Reilly \ "quoted" \' end; -- not a comment"#
        m.set(row: 0, col: 2, to: .text(tricky))                  // (1,'a')
        m.set(row: 1, col: 2, to: .null)                          // (1,'b''q')
        m.set(row: 1, col: 3, to: .defaultValue)
        m.delete(rows: [2])                                       // (2,'a')
        let n = m.addRow()
        m.set(row: n, col: 0, to: .text("3")); m.set(row: n, col: 1, to: .text("new\\'x"))
        m.set(row: n, col: 2, to: .text("héllo ✓"))
        let report = try await TableEditExecutor.submit(m.statements(), on: c)
        XCTAssertEqual(report.statements, 4); XCTAssertEqual(report.affected, 4); XCTAssertTrue(report.warnings.isEmpty, "\(report.warnings)")

        let after = try await c.execute("SELECT tenant, code, label, qty, price FROM idem_edit.items ORDER BY tenant, code", maxRows: 100)
        XCTAssertEqual(after.rows, [["1", "a", tricky, "1", "1.50"], ["1", "b'q", nil, "7", nil], ["3", "new\\'x", "héllo ✓", "7", nil]])

        // A failing statement (duplicate PK) rolls the whole transaction back.
        var bad = PendingChangeModel(table: table, rows: after.rows.map { $0 + [] })
        bad.set(row: 0, col: 2, to: .text("SHOULD NOT PERSIST"))
        let d = bad.addRow(); bad.set(row: d, col: 0, to: .text("1")); bad.set(row: d, col: 1, to: .text("a"))   // duplicate of (1,'a')
        do { _ = try await TableEditExecutor.submit(bad.statements(), on: c); XCTFail("expected duplicate key error") }
        catch { XCTAssertTrue(error.localizedDescription.contains("rolled back"), error.localizedDescription) }
        let again = try await c.execute("SELECT tenant, code, label, qty, price FROM idem_edit.items ORDER BY tenant, code", maxRows: 100)
        XCTAssertEqual(again.rows, after.rows)

        // Stale row: UPDATE matching nothing is reported as a warning, not an error.
        var stale = PendingChangeModel(table: table, rows: [["9", "zz", "x", "1", nil]])
        stale.set(row: 0, col: 2, to: .text("y"))
        let rep = try await TableEditExecutor.submit(stale.statements(), on: c)
        XCTAssertEqual(rep.warnings.count, 1)

        // Read-only connections refuse.
        var cfg = c.config; cfg.readOnly = true
        let ro = try await DatabaseClient.connect(cfg, password: "test")
        do { _ = try await TableEditExecutor.submit(m.statements(), on: ro); XCTFail() } catch {}
        await ro.close()

        _ = try await c.execute("DROP DATABASE idem_edit", maxRows: 10)
        await c.close()
    }

    func exercise(_ c: DatabaseConnection) async throws {
        _ = try await c.execute("DROP DATABASE IF EXISTS idem_t", maxRows: 10)
        let setup = try await c.execute("""
            CREATE DATABASE idem_t;
            CREATE TABLE idem_t.people (id INT PRIMARY KEY AUTO_INCREMENT, name VARCHAR(50) NOT NULL, note TEXT NULL, score DECIMAL(10,2), born DATE, data BLOB, KEY (name));
            INSERT INTO idem_t.people (name, note, score, born, data) VALUES ('Ann', NULL, 1.10, '2020-01-02', 'abc'), ('Bob; "B"', 'x', 2.5, NULL, REPEAT('z', 300));
            SELECT COUNT(*) AS n FROM idem_t.people
            """, maxRows: 100)
        XCTAssertEqual(setup.rows, [["2"]])
        let r = try await c.execute("SELECT * FROM people ORDER BY id", maxRows: 100, database: "idem_t")
        XCTAssertEqual(r.columns, ["id", "name", "note", "score", "born", "data"])
        XCTAssertNil(r.rows[0][2])
        XCTAssertEqual(r.rows[0][3], "1.10")
        XCTAssertEqual(r.rows[0][4], "2020-01-02")
        XCTAssertEqual(r.rows[0][5], "abc")
        XCTAssertEqual(r.rows[1][5], "<BLOB 300 bytes>")
        let upd = try await c.execute("UPDATE people SET note = 'n' WHERE id = 1", maxRows: 10, database: "idem_t")
        XCTAssertEqual(upd.affectedRows, 1)
        let empty = try await c.execute("SELECT * FROM people WHERE id > 100", maxRows: 10, database: "idem_t")
        XCTAssertEqual(empty.columns.count, 6)
        let lim = try await c.execute("SELECT * FROM people", maxRows: 1, database: "idem_t")
        XCTAssertTrue(lim.truncated); XCTAssertEqual(lim.rows.count, 1)
        do { _ = try await c.execute("SELEC 1", maxRows: 10); XCTFail() } catch {}
        let dbs = try await c.databases()
        XCTAssertTrue(dbs.contains("idem_t"))
        let cols = try await c.columns(of: "people", in: "idem_t")
        XCTAssertEqual(cols.first?.key, "PRI")
        let idx = try await c.indexes(of: "people", in: "idem_t")
        XCTAssertTrue(idx.contains { $0.name == "PRIMARY" && $0.unique })
        let ddl = try await c.createStatement(of: "people", in: "idem_t")
        XCTAssertTrue(ddl.contains("CREATE TABLE"))
        // cancel
        let t = Task { try await c.execute("SELECT SLEEP(20)", maxRows: 10) }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        await c.cancelCurrentQuery()
        _ = try? await t.value
        _ = try await c.execute("DROP DATABASE idem_t", maxRows: 10)
        await c.close()
    }
}
