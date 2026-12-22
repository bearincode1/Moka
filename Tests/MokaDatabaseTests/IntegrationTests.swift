import XCTest
@testable import MokaDatabase

/// What the console would underline for the error of a statement on a real server.
private func errorPlace(_ sql: String, on c: DatabaseConnection) async -> String? {
    do { _ = try await c.execute(sql, maxRows: 10); return "no error" } catch {
        return SQLErrorPlace.range(of: error.localizedDescription, in: sql).map { (sql as NSString).substring(with: $0) + "@\($0.location)" }
            ?? "no place in: " + error.localizedDescription
    }
}

/// Starts a throwaway ClickHouse server (skipped if the binary is missing).
final class ClickHouseIntegrationTests: XCTestCase {
    static var process: Process?
    static var dir: String?
    static let port = 18123

    override class func setUp() {
        super.setUp()
        guard FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/clickhouse") else { return }
        let dir = NSTemporaryDirectory() + "moka-ch-\(UUID().uuidString)"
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
        _ = try await c.execute("DROP DATABASE IF EXISTS moka_t", maxRows: 10)
        let setup = try await c.execute("""
            CREATE DATABASE moka_t;
            CREATE TABLE moka_t.people (id UInt32, name String, note Nullable(String), score Decimal(10,2)) ENGINE = MergeTree ORDER BY id;
            INSERT INTO moka_t.people VALUES (1, 'Ann', NULL, 1.10), (2, 'Bob; "B"', 'x', 2.50), (3, 'Cy', 'y', 3);
            SELECT count() AS n FROM moka_t.people
            """, maxRows: 100)
        XCTAssertEqual(setup.rows, [["3"]])
        XCTAssertNotNil(setup.message)   // summary of earlier statements

        let r = try await c.execute("SELECT * FROM people ORDER BY id", maxRows: 100, database: "moka_t")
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

        let empty = try await c.execute("SELECT * FROM moka_t.people WHERE id > 100", maxRows: 10)
        XCTAssertEqual(empty.columns.count, 4)
        XCTAssertTrue(empty.rows.isEmpty)

        let ins = try await c.execute("INSERT INTO moka_t.people VALUES (4, 'Di', NULL, 4)", maxRows: 10)
        XCTAssertEqual(ins.affectedRows, 1)

        // USE tracked client side
        let used = try await c.execute("USE moka_t; SELECT count() FROM people", maxRows: 10)
        XCTAssertEqual(used.rows, [["4"]])

        // Errors
        do { _ = try await c.execute("SELEC 1", maxRows: 10); XCTFail("expected error") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Syntax error"), "\(error)") }

        // Schema
        let dbs = try await c.databases()
        XCTAssertTrue(dbs.contains("moka_t") && dbs.contains("system"))
        let tables = try await c.tables(in: "moka_t")
        XCTAssertEqual(tables.map(\.name), ["people"])
        XCTAssertEqual(tables[0].kind, .table)
        XCTAssertEqual(tables[0].engine, "MergeTree")
        let cols = try await c.columns(of: "people", in: "moka_t")
        XCTAssertEqual(cols.map(\.name), ["id", "name", "note", "score"])
        XCTAssertTrue(cols[2].nullable)
        XCTAssertEqual(cols[0].key, "PRI")
        let idx = try await c.indexes(of: "people", in: "moka_t")
        XCTAssertEqual(idx.first?.columns, ["id"])
        let ddl = try await c.createStatement(of: "people", in: "moka_t")
        XCTAssertTrue(ddl.contains("CREATE TABLE moka_t.people"), ddl)

        _ = try await c.execute("DROP DATABASE moka_t", maxRows: 10)
        await c.close()
    }

    func testTheServerSaysWhereAnErrorIs() async throws {
        let c = try await connect()
        for (sql, place) in [("SELECT 'ñ',\n  1 FRM numbers(3)", "numbers@20"), ("SELECT nme FROM numbers(3)", "nme@7"),
                             ("SELECT * FROM no_such_table", "no_such_table@14"), ("SELECT nofunc(1)", "nofunc@7")] {
            let got = await errorPlace(sql, on: c)
            XCTAssertEqual(got, place, sql)
        }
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
        _ = docker(["rm", "-f", "moka-mysql-test"])
        let (code, _) = docker(["run", "-d", "--rm", "--name", "moka-mysql-test", "-e", "MYSQL_ROOT_PASSWORD=test", "-p", "\(port):3306", "mysql:8.4"])
        started = code == 0
    }

    override class func tearDown() {
        if started { _ = docker(["stop", "moka-mysql-test"]) }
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
        _ = try await c.execute("DROP DATABASE IF EXISTS moka_edit", maxRows: 10)
        _ = try await c.execute("""
            CREATE DATABASE moka_edit;
            CREATE TABLE moka_edit.items (tenant INT NOT NULL, code VARCHAR(20) NOT NULL, label TEXT NULL, qty INT NOT NULL DEFAULT 7, price DECIMAL(10,2) NULL, PRIMARY KEY (tenant, code));
            INSERT INTO moka_edit.items VALUES (1, 'a', 'first', 1, 1.50), (1, 'b''q', 'second', 2, NULL), (2, 'a', 'third', 3, 3.25)
            """, maxRows: 10)

        // Same detection path as the console.
        let sql = "SELECT * FROM moka_edit.items ORDER BY tenant, code"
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

        let after = try await c.execute("SELECT tenant, code, label, qty, price FROM moka_edit.items ORDER BY tenant, code", maxRows: 100)
        XCTAssertEqual(after.rows, [["1", "a", tricky, "1", "1.50"], ["1", "b'q", nil, "7", nil], ["3", "new\\'x", "héllo ✓", "7", nil]])

        // A failing statement (duplicate PK) rolls the whole transaction back.
        var bad = PendingChangeModel(table: table, rows: after.rows.map { $0 + [] })
        bad.set(row: 0, col: 2, to: .text("SHOULD NOT PERSIST"))
        let d = bad.addRow(); bad.set(row: d, col: 0, to: .text("1")); bad.set(row: d, col: 1, to: .text("a"))   // duplicate of (1,'a')
        do { _ = try await TableEditExecutor.submit(bad.statements(), on: c); XCTFail("expected duplicate key error") }
        catch { XCTAssertTrue(error.localizedDescription.contains("rolled back"), error.localizedDescription) }
        let again = try await c.execute("SELECT tenant, code, label, qty, price FROM moka_edit.items ORDER BY tenant, code", maxRows: 100)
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

        _ = try await c.execute("DROP DATABASE moka_edit", maxRows: 10)
        await c.close()
    }

    /// Foreign keys, triggers, routines and events as the tree asks for them, and a CALL that returns several results.
    func testObjectsOfASchemaAndCall() async throws {
        let c = try await connect(tls: false)
        _ = try await c.execute("""
            DROP DATABASE IF EXISTS moka_obj;
            CREATE DATABASE moka_obj;
            CREATE TABLE moka_obj.owner (a INT NOT NULL, b INT NOT NULL, PRIMARY KEY (a, b));
            CREATE TABLE moka_obj.pet (id INT PRIMARY KEY, oa INT, ob INT, CONSTRAINT pet_owner FOREIGN KEY (oa, ob) REFERENCES moka_obj.owner (a, b) ON DELETE CASCADE);
            CREATE TRIGGER moka_obj.pet_bi BEFORE INSERT ON moka_obj.pet FOR EACH ROW SET NEW.id = NEW.id + 100;
            CREATE FUNCTION moka_obj.twice(n INT) RETURNS INT DETERMINISTIC RETURN n * 2;
            CREATE EVENT moka_obj.nightly ON SCHEDULE EVERY 1 DAY DISABLE DO DELETE FROM moka_obj.pet WHERE id < 0
            """, maxRows: 10)
        _ = try await c.execute("CREATE PROCEDURE moka_obj.two() BEGIN SELECT 1 AS one; SELECT 2 AS two, 3 AS three; END", maxRows: 10)

        let keys = try await c.foreignKeys(of: "pet", in: "moka_obj")
        XCTAssertEqual(keys.map(\.name), ["pet_owner"])
        XCTAssertEqual(keys.first?.columns, ["oa", "ob"])
        XCTAssertEqual(keys.first?.referencedTable, "owner")
        XCTAssertEqual(keys.first?.referencedColumns, ["a", "b"])
        let back = try await c.referencingKeys(of: "owner", in: "moka_obj")
        XCTAssertEqual(back.map(\.table), ["pet"])
        let triggers = try await c.triggers(in: "moka_obj")
        XCTAssertEqual(triggers.map(\.name), ["pet_bi"]); XCTAssertEqual(triggers.first?.table, "pet")
        let trigger = try await c.definition(ofTrigger: "pet_bi", in: "moka_obj")
        XCTAssertTrue(trigger.contains("NEW.id + 100"), trigger)
        let routines = try await c.routines(in: "moka_obj")
        XCTAssertEqual(Set(routines.map(\.name)), ["two", "twice", "nightly"])
        for r in routines {
            let text = try await c.definition(of: r, in: "moka_obj")
            XCTAssertTrue(text.uppercased().contains("CREATE") && text.contains(r.name), text)
        }

        let call = try await c.execute("CALL moka_obj.two()", maxRows: 100)
        XCTAssertEqual(call.earlier.map(\.columns), [["one"]])
        XCTAssertEqual(call.columns, ["two", "three"]); XCTAssertEqual(call.rows, [["2", "3"]])
        let next = try await c.execute("SELECT moka_obj.twice(21)", maxRows: 10)
        XCTAssertEqual(next.rows, [["42"]], "the session is in step after a CALL")
        _ = try await c.execute("DROP DATABASE moka_obj", maxRows: 10)
        await c.close()
    }

    /// The row limit stops the server, does not reach statements that write, and a cancelled query leaves the session usable.
    func testTheServerSaysWhereAnErrorIs() async throws {
        let c = try await connect(tls: false)
        _ = try await c.execute("DROP DATABASE IF EXISTS moka_err; CREATE DATABASE moka_err; USE moka_err; CREATE TABLE users (id INT, email TEXT)", maxRows: 10)
        for (sql, place) in [("SELECT *\nFRM users", "FRM@9"), ("SELECT * FROM", "FROM@9"), ("SELECT u.nme FROM users u", "u.nme@7"),
                             ("SELECT * FROM usres", "usres@14"), ("SELECT a.id FROM users a JOIN users b ON id = b.id", "id@41"),
                             ("SELECT nofunc(1)", "nofunc@7"), ("INSERT INTO users (id, nme) VALUES (1, 2)", "nme@23")] {
            let got = await errorPlace(sql, on: c)
            XCTAssertEqual(got, place, sql)
        }
        _ = try await c.execute("DROP DATABASE moka_err", maxRows: 10)
        await c.close()
    }

    func testLimitsAndCancel() async throws {
        let c = try await connect(tls: false)
        _ = try await c.execute("""
            DROP DATABASE IF EXISTS moka_big;
            CREATE DATABASE moka_big;
            CREATE TABLE moka_big.n (i INT PRIMARY KEY, pad CHAR(200));
            SET SESSION cte_max_recursion_depth = 100000;
            INSERT INTO moka_big.n WITH RECURSIVE s (i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM s WHERE i < 50000) SELECT i, 'x' FROM s
            """, maxRows: 10)
        let some = try await c.execute("SELECT * FROM moka_big.n ORDER BY i", maxRows: 100)
        XCTAssertEqual(some.rows.count, 100); XCTAssertTrue(some.truncated)
        let copied = try await c.execute("CREATE TABLE moka_big.m AS SELECT * FROM moka_big.n; SELECT COUNT(*) FROM moka_big.m", maxRows: 100)
        XCTAssertEqual(copied.rows, [["50000"]], "copying a table is not cut at the limit")

        // The whole query to a file, whatever the grid shows.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("moka-\(UUID()).csv")
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FullExport(format: .csv, table: "n", to: url)
        try await c.stream("SELECT * FROM moka_big.n ORDER BY i", database: nil, to: file.sink)
        try file.finish()
        XCTAssertEqual(file.count, 50000)
        let text = try String(contentsOf: url, encoding: .utf8)

        // And back in, through the import.
        _ = try await c.execute("CREATE TABLE moka_big.back LIKE moka_big.n", maxRows: 10)
        let columns = try await c.columns(of: "back", in: "moka_big")
        let csv = CSVImport(text: text, columns: columns)
        XCTAssertTrue(csv.hasHeader)
        for s in csv.statements(into: TableSource(connection: c.config.id, database: "moka_big", table: "back"), columns: columns) {
            _ = try await c.execute(s.sql, maxRows: 10)
        }
        let differ = try await c.execute("SELECT (SELECT COUNT(*) FROM moka_big.back), COUNT(*) FROM moka_big.n JOIN moka_big.back USING (i, pad)", maxRows: 10)
        XCTAssertEqual(differ.rows, [["50000", "50000"]])

        let start = Date()
        let slow = Task { try await c.execute("SELECT SLEEP(30), i FROM moka_big.n", maxRows: 10) }
        try await Task.sleep(for: .milliseconds(500))
        await c.cancelCurrentQuery()
        do { _ = try await slow.value } catch { guard case .cancelled? = error as? DatabaseError else { return XCTFail("\(error)") } }
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
        let after = try await c.execute("SELECT 5", maxRows: 10)
        XCTAssertEqual(after.rows, [["5"]])
        _ = try await c.execute("DROP DATABASE moka_big", maxRows: 10)
        await c.close()
    }

    /// The server refuses writes on a read-only session even when the text of the statement hides them.
    func testReadOnlyIsKeptByTheServerToo() async throws {
        let c = try await connect(tls: false)
        _ = try await c.execute("""
            DROP DATABASE IF EXISTS moka_ro;
            CREATE DATABASE moka_ro;
            CREATE TABLE moka_ro.t (id INT PRIMARY KEY);
            INSERT INTO moka_ro.t VALUES (1)
            """, maxRows: 10)
        _ = try await c.execute("CREATE FUNCTION moka_ro.sneaky() RETURNS INT DETERMINISTIC MODIFIES SQL DATA BEGIN DELETE FROM moka_ro.t; RETURN 1; END", maxRows: 10)
        var cfg = c.config; cfg.readOnly = true
        let ro = try await DatabaseClient.connect(cfg, password: "test")
        XCTAssertNil(ro.sessionNotice)
        for sql in ["DELETE FROM moka_ro.t", "SELECT moka_ro.sneaky()"] {
            do { _ = try await ro.execute(sql, maxRows: 10); XCTFail("\(sql) ran") } catch {}
        }
        let left = try await c.execute("SELECT COUNT(*) FROM moka_ro.t", maxRows: 10)
        XCTAssertEqual(left.rows, [["1"]])
        let read = try await ro.execute("SELECT id FROM moka_ro.t", maxRows: 10)
        XCTAssertEqual(read.rows, [["1"]])
        await ro.close()

        // A transaction the user opened is seen, and survives an error.
        _ = try await c.execute("START TRANSACTION; INSERT INTO moka_ro.t VALUES (2)", maxRows: 10)
        XCTAssertTrue(c.inTransaction)
        _ = try? await c.execute("INSERT INTO moka_ro.t VALUES (2)", maxRows: 10)
        XCTAssertTrue(c.inTransaction)
        _ = try await c.execute("ROLLBACK", maxRows: 10)
        XCTAssertFalse(c.inTransaction)
        let one = try await c.execute("SELECT COUNT(*) FROM moka_ro.t", maxRows: 10)
        XCTAssertEqual(one.rows, [["1"]])
        _ = try await c.execute("DROP DATABASE moka_ro", maxRows: 10)
        await c.close()
    }

    func exercise(_ c: DatabaseConnection) async throws {
        _ = try await c.execute("DROP DATABASE IF EXISTS moka_t", maxRows: 10)
        let setup = try await c.execute("""
            CREATE DATABASE moka_t;
            CREATE TABLE moka_t.people (id INT PRIMARY KEY AUTO_INCREMENT, name VARCHAR(50) NOT NULL, note TEXT NULL, score DECIMAL(10,2), born DATE, data BLOB, KEY (name));
            INSERT INTO moka_t.people (name, note, score, born, data) VALUES ('Ann', NULL, 1.10, '2020-01-02', 'abc'), ('Bob; "B"', 'x', 2.5, NULL, REPEAT('z', 300));
            SELECT COUNT(*) AS n FROM moka_t.people
            """, maxRows: 100)
        XCTAssertEqual(setup.rows, [["2"]])
        let r = try await c.execute("SELECT * FROM people ORDER BY id", maxRows: 100, database: "moka_t")
        XCTAssertEqual(r.columns, ["id", "name", "note", "score", "born", "data"])
        XCTAssertNil(r.rows[0][2])
        XCTAssertEqual(r.rows[0][3], "1.10")
        XCTAssertEqual(r.rows[0][4], "2020-01-02")
        XCTAssertEqual(r.rows[0][5], "abc")
        XCTAssertEqual(r.rows[1][5], "<BLOB 300 bytes>")
        let upd = try await c.execute("UPDATE people SET note = 'n' WHERE id = 1", maxRows: 10, database: "moka_t")
        XCTAssertEqual(upd.affectedRows, 1)
        let empty = try await c.execute("SELECT * FROM people WHERE id > 100", maxRows: 10, database: "moka_t")
        XCTAssertEqual(empty.columns.count, 6)
        let lim = try await c.execute("SELECT * FROM people", maxRows: 1, database: "moka_t")
        XCTAssertTrue(lim.truncated); XCTAssertEqual(lim.rows.count, 1)
        do { _ = try await c.execute("SELEC 1", maxRows: 10); XCTFail() } catch {}
        let dbs = try await c.databases()
        XCTAssertTrue(dbs.contains("moka_t"))
        let cols = try await c.columns(of: "people", in: "moka_t")
        XCTAssertEqual(cols.first?.key, "PRI")
        let idx = try await c.indexes(of: "people", in: "moka_t")
        XCTAssertTrue(idx.contains { $0.name == "PRIMARY" && $0.unique })
        let ddl = try await c.createStatement(of: "people", in: "moka_t")
        XCTAssertTrue(ddl.contains("CREATE TABLE"))
        // cancel
        let t = Task { try await c.execute("SELECT SLEEP(20)", maxRows: 10) }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        await c.cancelCurrentQuery()
        _ = try? await t.value
        _ = try await c.execute("DROP DATABASE moka_t", maxRows: 10)
        await c.close()
    }
}
