import AppKit
import XCTest
import MokaCore
@testable import MokaDatabase

/// Every console talks to the server through a session of its own.
@MainActor
final class ConsoleSessionTests: XCTestCase {
    private var store: ConnectionStore!
    private var service: DatabaseService!
    private var config: ConnectionConfig!
    private var opened: [ScriptedConnection] = []
    /// Set-up applied to every connection the service opens.
    private var prepare: ((ScriptedConnection) -> Void)?

    private func setUpService(_ change: (inout ConnectionConfig) -> Void = { _ in }) {
        var c = ConnectionConfig(name: "db", kind: .mysql, database: "main")
        change(&c)
        config = c
        store = DBTest.store([c], in: self)
        service = DatabaseService(store: store)
        opened = []
        service.connectForTesting = { [unowned self] cfg in
            let conn = ScriptedConnection(cfg, label: "session \(self.opened.count + 1)")
            conn.answer = { sql in
                SQLText.firstKeyword(sql) == "select" ? QueryResult(columns: ["a"], columnTypes: ["int"], rows: [["1"]]) : QueryResult(affectedRows: 1, message: "OK")
            }
            self.prepare?(conn)
            self.opened.append(conn)
            return conn
        }
    }

    private func console(_ sql: String, database: String? = nil) -> ConsoleView {
        let c = ConsoleView(service: service, settings: AppSettings(), connectionID: config.id, database: database, initialSQL: sql)
        DBTest.host(c, in: self)
        return c
    }

    private func run(_ c: ConsoleView, _ sql: String? = nil) async {
        if let sql { c.sqlTextViewForTesting.string = sql }
        c.run(script: true)
        await c.waitForRunForTesting()
    }

    func testEachConsoleHasItsOwnSession() async {
        setUpService()
        let a = console("select 1"), b = console("select 2")
        await run(a); await run(b); await run(a)
        XCTAssertEqual(opened.count, 2)
        XCTAssertEqual(opened[0].executed, ["select 1", "select 1"])
        XCTAssertEqual(opened[1].executed, ["select 2"])
    }

    func testTheTreeHasASessionApartFromTheConsoles() async throws {
        setUpService()
        let a = console("select 1")
        await run(a)
        let tree = try await service.connection(for: config.id)
        XCTAssertFalse(tree === opened[0])
        XCTAssertTrue(service.isConnected(config.id))
    }

    func testUseSticksToItsConsoleOnly() async {
        setUpService()
        let a = console("use shop"), b = console("select 2")
        await run(a)
        XCTAssertEqual(a.database, "shop")
        XCTAssertEqual(a.selectedDatabaseForTesting, "shop")
        await run(a, "select 1")
        await run(b)
        XCTAssertEqual(opened[0].databasesUsed.last, "shop")
        XCTAssertEqual(opened[1].databasesUsed.last, "main")
    }

    func testCancelReachesOnlyTheConsolesOwnSession() async {
        setUpService()
        let release = Latch()
        prepare = { conn in conn.gate = { sql in if sql.contains("slow") { await release.wait() } } }
        let a = console("select 'slow'"), b = console("select 2")
        a.run(script: true)
        await DBTest.until { opened.first?.executed.count == 1 }
        await run(b)
        a.cancelForTesting()
        await DBTest.until { opened[0].cancelCount == 1 }
        XCTAssertEqual(opened[0].cancelCount, 1)
        XCTAssertEqual(opened[1].cancelCount, 0)
        await release.open()
        await a.waitForRunForTesting()
    }

    func testClosingAConsoleClosesItsSession() async {
        setUpService()
        let a = console("select 1"), b = console("select 2")
        await run(a); await run(b)
        await a.endSession()
        XCTAssertEqual(opened.map(\.closeCount), [1, 0])
        XCTAssertTrue(service.isConnected(config.id), "the other console is still connected")
    }

    func testDisconnectClosesEverySessionOfTheSource() async throws {
        setUpService()
        let a = console("select 1")
        await run(a)
        _ = try await service.connection(for: config.id)
        await service.disconnect(config.id)
        XCTAssertEqual(opened.map(\.closeCount), [1, 1])
        XCTAssertFalse(service.isConnected(config.id))
    }

    func testAConsoleThatChangesSourceLeavesItsOldSession() async {
        setUpService()
        let other = ConnectionConfig(name: "other", kind: .mysql)
        store.upsert(other)
        let a = console("select 1")
        await run(a)
        a.setConnection(other.id, database: nil)
        await run(a)
        XCTAssertEqual(opened.map(\.config.name), ["db", "other"])
        XCTAssertEqual(opened.map(\.closeCount), [1, 0])
    }

    // MARK: Sessions the server dropped

    func testAnIdleSessionTheServerClosedIsReopenedBeforeRunning() async {
        setUpService()
        let a = console("select 1")
        await run(a)
        opened[0].isOpen = false
        await run(a, "select 2")
        XCTAssertEqual(opened.count, 2)
        XCTAssertEqual(opened[1].executed, ["select 2"])
        XCTAssertTrue(a.statusTextForTesting.contains("1 row"), a.statusTextForTesting)
        XCTAssertTrue(a.outputTextsForTesting.contains { $0.contains("Reconnected") }, "\(a.outputTextsForTesting)")
    }

    func testAnIdleSessionThatDoesNotAnswerAPingIsReopened() async {
        setUpService()
        let a = console("select 1")
        await run(a)
        opened[0].pingError = DatabaseError.message("Connection closed.")
        await run(a)
        XCTAssertEqual(opened.count, 1, "a session used a moment ago is not pinged")
        service.idleBeforePing = 0
        await run(a)
        XCTAssertEqual(opened.count, 2)
    }

    func testALostTransactionIsNotContinuedSilently() async {
        setUpService()
        let a = console("update t set a = 1 where id = 1")
        await run(a, "start transaction")
        XCTAssertTrue(opened[0].inTransaction)
        opened[0].isOpen = false
        await run(a, "commit")
        XCTAssertEqual(opened.count, 1, "nothing runs in a new session until the user knows")
        XCTAssertTrue(a.statusTextForTesting.contains("rolled back"), a.statusTextForTesting)
        await run(a, "select 1")
        XCTAssertEqual(opened.count, 2)
    }

    func testAStatementLostWithTheConnectionIsNotReplayed() async {
        setUpService()
        prepare = { [unowned self] conn in if self.opened.isEmpty { conn.answer = { _ in throw DatabaseError.message("Connection closed.") } } }
        let a = console("update t set a = 1 where id = 1")
        await run(a)
        XCTAssertEqual(opened.count, 1)
        XCTAssertEqual(opened[0].executed.count, 1)
        XCTAssertEqual(opened[0].closeCount, 1)
        await run(a)
        XCTAssertEqual(opened.count, 2)
    }

    // MARK: Transactions

    func testManualCommitTurnsAutocommitOffInThisSession() async {
        setUpService()
        let a = console("update t set a = 1 where id = 1")
        a.setCommitMode(.manual)
        await run(a)
        XCTAssertEqual(opened[0].executed, ["SET autocommit = 0", "update t set a = 1 where id = 1"])
        XCTAssertTrue(a.hasOpenTransaction)
        XCTAssertTrue(a.transactionButtonsShownForTesting)
        await a.endTransaction(commit: true)
        XCTAssertEqual(opened[0].executed.last, "COMMIT")
        XCTAssertFalse(a.hasOpenTransaction)
        await run(a)
        XCTAssertEqual(opened[0].executed.filter { $0 == "SET autocommit = 0" }.count, 1)
        await a.endTransaction(commit: false)
        XCTAssertEqual(opened[0].executed.last, "ROLLBACK")
    }

    func testBackToAutoCommitRestoresTheSession() async {
        setUpService()
        let a = console("select 1")
        a.setCommitMode(.manual)
        await run(a)
        a.setCommitMode(.auto)
        await run(a)
        XCTAssertEqual(opened[0].executed, ["SET autocommit = 0", "select 1", "SET autocommit = 1", "select 1"])
    }

    func testATransactionTheUserOpensShowsItsButtonsInAutoMode() async {
        setUpService()
        let a = console("start transaction")
        XCTAssertFalse(a.transactionButtonsShownForTesting)
        await run(a)
        XCTAssertTrue(a.transactionButtonsShownForTesting)
        await run(a, "rollback")
        XCTAssertFalse(a.transactionButtonsShownForTesting)
    }

    func testReadOnlyConnectionsHaveNoCommitMode() {
        setUpService { $0.readOnly = true }
        let a = console("select 1")
        XCTAssertFalse(a.commitModeShownForTesting)
        setUpService { $0.kind = .clickhouse }
        XCTAssertFalse(console("select 1").commitModeShownForTesting)
    }

    // MARK: Submitting grid edits

    func testSubmitOnAnOpenTransactionDoesNotCommitIt() async throws {
        let c = ScriptedConnection(ConnectionConfig(name: "c", kind: .mysql))
        _ = try await c.execute("START TRANSACTION", maxRows: 1)
        _ = try await TableEditExecutor.submit([EditStatement(kind: .update, sql: "UPDATE t SET a = 1 WHERE id = 1 LIMIT 1")], on: c)
        XCTAssertEqual(c.executed, ["START TRANSACTION", "SAVEPOINT moka_submit", "UPDATE t SET a = 1 WHERE id = 1 LIMIT 1", "RELEASE SAVEPOINT moka_submit"])
        XCTAssertTrue(c.inTransaction, "still the user's to commit")
    }

    func testAFailedSubmitOnlyUndoesItself() async throws {
        let c = ScriptedConnection(ConnectionConfig(name: "c", kind: .mysql))
        _ = try await c.execute("START TRANSACTION", maxRows: 1)
        c.answer = { sql in if sql.hasPrefix("UPDATE") { throw DatabaseError.message("bad (1)") }; return QueryResult(affectedRows: 0) }
        do { _ = try await TableEditExecutor.submit([EditStatement(kind: .update, sql: "UPDATE t SET a = 1")], on: c); XCTFail("must fail") }
        catch { XCTAssertTrue(error.localizedDescription.contains("rolled back"), error.localizedDescription) }
        XCTAssertEqual(c.executed.suffix(2), ["UPDATE t SET a = 1", "ROLLBACK TO SAVEPOINT moka_submit"])
        XCTAssertTrue(c.inTransaction)
    }

    func testSubmitCommitsItsOwnTransaction() async throws {
        let c = ScriptedConnection(ConnectionConfig(name: "c", kind: .mysql))
        _ = try await TableEditExecutor.submit([EditStatement(kind: .delete, sql: "DELETE FROM t WHERE id = 1 LIMIT 1")], on: c)
        XCTAssertEqual(c.executed, ["START TRANSACTION", "DELETE FROM t WHERE id = 1 LIMIT 1", "COMMIT"])
    }

    // MARK: Read-only connections

    func testReadOnlySessionsAreReadOnlyOnTheServerToo() {
        XCTAssertEqual(MySQLDriver.sessionSetup(for: ConnectionConfig(name: "ro", kind: .mysql, readOnly: true)), ["SET SESSION TRANSACTION READ ONLY"])
        XCTAssertEqual(MySQLDriver.sessionSetup(for: ConnectionConfig(name: "rw", kind: .mysql)), [])
        XCTAssertEqual(ClickHouseDriver.readOnlyParameters(for: ConnectionConfig(name: "ro", kind: .clickhouse, readOnly: true)).map { "\($0.0)=\($0.1)" }, ["readonly=2"])
        XCTAssertTrue(ClickHouseDriver.readOnlyParameters(for: ConnectionConfig(name: "rw", kind: .clickhouse)).isEmpty)
    }

    func testTheGridOfAReadOnlyConnectionIsNotEditable() async {
        let c = ScriptedConnection(ConnectionConfig(name: "ro", kind: .mysql, readOnly: true))
        c.tableColumns = ["t": [ColumnInfo(name: "id", type: "int", nullable: false, key: "PRI")]]
        c.tableIndexes = ["t": [IndexInfo(name: "PRIMARY", columns: ["id"], unique: true)]]
        let r = await EditableTable.analyze(sql: "SELECT * FROM t", resultColumns: ["id"], defaultDatabase: "d", connection: c)
        guard case .failure(let e) = r else { return XCTFail("editable") }
        XCTAssertEqual(e.reason, "the connection is read-only")
    }
}

/// Holds async code until it is opened.
actor Latch {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func wait() async { if !isOpen { await withCheckedContinuation { waiting.append($0) } } }
    func open() { isOpen = true; waiting.forEach { $0.resume() }; waiting = [] }
}
