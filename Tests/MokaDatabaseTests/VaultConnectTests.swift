import XCTest
import AppKit
import MokaCore
@testable import MokaDatabase

@MainActor
final class VaultConnectTests: XCTestCase {
    private func cfg(_ auth: DatabaseAuth?) -> ConnectionConfig {
        var c = ConnectionConfig(name: "c", kind: .mysql)
        c.user = "saved"; c.authMode = auth
        if auth == .vault { c.vault = VaultSettings(address: "https://v.test", secret: "database/creds/app") }
        return c
    }

    func testResolvePasswordModeIsUnchanged() async throws {
        let (c, p) = try await DatabaseClient.resolveCredentials(cfg(nil), password: "pw")
        XCTAssertEqual(c.user, "saved"); XCTAssertEqual(p, "pw")
    }

    func testResolveNoneDropsPassword() async throws {
        let (c, p) = try await DatabaseClient.resolveCredentials(cfg(DatabaseAuth.none), password: "pw")
        XCTAssertEqual(c.user, "saved"); XCTAssertNil(p)
    }

    func testResolveVaultReplacesUserAndPassword() async throws {
        let (c, p) = try await DatabaseClient.resolveCredentials(cfg(.vault), password: "pw") { s in
            XCTAssertEqual(s.secret, "database/creds/app")
            return VaultCredentials(username: "v-u", password: "v-p")
        }
        XCTAssertEqual(c.user, "v-u"); XCTAssertEqual(p, "v-p"); XCTAssertEqual(c.auth, .vault)
    }

    func testCredentialRejectionDetection() {
        func rej(_ s: String) -> Bool { DatabaseClient.isCredentialRejection(DatabaseError.message(s)) }
        XCTAssertTrue(rej("Access denied for user 'x'@'h' (1045)"))
        XCTAssertTrue(rej("Code: 516. DB::Exception: x: Authentication failed: password is incorrect (AUTHENTICATION_FAILED)"))
        XCTAssertFalse(rej("Unknown table 'foo'"))
        XCTAssertFalse(rej("Access denied for user 'u'@'%' to database 'x' (1044)"))
        XCTAssertFalse(rej("Access denied; you need (at least one of) the PROCESS privilege(s) (1227)"))
        XCTAssertFalse(rej("Unknown table 'db11045.t'"))
        XCTAssertFalse(rej("SELECT command denied to user 'u'@'h' for table 't' (1142)"))
        XCTAssertFalse(rej("HTTP 403: forbidden"))
    }

    private final class Fake: DatabaseConnection, @unchecked Sendable {
        let config = ConnectionConfig(name: "fake", kind: .mysql)
        /// Index of the statement that is rejected (nil = none).
        let rejectAt: Int?
        /// Index of the statement that finds the socket dead (nil = none).
        let lostAt: Int?
        private(set) var executed: [String] = []
        private(set) var closeCount = 0
        init(rejectAt: Int?, lostAt: Int? = nil) { self.rejectAt = rejectAt; self.lostAt = lostAt }
        func execute(_ sql: String, maxRows: Int) async throws -> QueryResult { try await execute(sql, maxRows: maxRows, database: nil) }
        func execute(_ sql: String, maxRows: Int, database: String?) async throws -> QueryResult {
            try await execute(sql, maxRows: maxRows, database: database, onEvent: { _ in })
        }
        func execute(_ sql: String, maxRows: Int, database: String?, onEvent: @escaping @Sendable (RunEvent) -> Void) async throws -> QueryResult {
            var last = QueryResult()
            for (i, stmt) in SQLText.split(sql).enumerated() {
                onEvent(.started(index: i, sql: stmt, database: database))
                if i == rejectAt {
                    let m = "Access denied for user 'x' (1045)"
                    onEvent(.failed(index: i, message: m)); throw DatabaseError.message(m)
                }
                if i == lostAt {
                    let m = "Connection closed."
                    onEvent(.failed(index: i, message: m)); throw DatabaseError.message(m)
                }
                executed.append(stmt)
                last = QueryResult(columns: ["a"], rows: [["1"]], elapsed: 0.001)
                onEvent(.finished(index: i, result: last))
            }
            return last
        }
        func databases() async throws -> [String] { [] }
        func tables(in database: String) async throws -> [TableInfo] { [] }
        func columns(of table: String, in database: String) async throws -> [ColumnInfo] { [] }
        func indexes(of table: String, in database: String) async throws -> [IndexInfo] { [] }
        func createStatement(of table: String, in database: String) async throws -> String { "" }
        func cancelCurrentQuery() async {}
        func close() async { closeCount += 1 }
    }

    private var service: DatabaseService!

    private func console(live: Fake?, sql: String, connect: @escaping () async throws -> DatabaseConnection) -> (ConsoleView, () -> Int) {
        _ = NSApplication.shared
        let dir = NSTemporaryDirectory() + "moka-vault-\(UUID().uuidString)"
        let store = ConnectionStore(fileURL: URL(fileURLWithPath: dir).appendingPathComponent("p-databases.json"))
        let c = cfg(.vault)
        store.upsert(c)
        let service = DatabaseService(store: store)
        self.service = service
        if let live { service.injectLiveConnectionForTesting(live, for: c.id) }
        var calls = 0
        service.connectForTesting = { _ in calls += 1; return try await connect() }
        let v = ConsoleView(service: service, settings: AppSettings(), connectionID: c.id, database: nil, initialSQL: sql)
        v.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        v.layoutSubtreeIfNeeded()
        return (v, { calls })
    }

    func testConsoleRetriesOnceAfterRejectedVaultCredentials() async {
        let fresh = Fake(rejectAt: nil)
        let (v, calls) = console(live: Fake(rejectAt: 0), sql: "select 1;\nselect 2;") { fresh }
        v.run(script: true)
        await v.waitForRunForTesting()
        XCTAssertEqual(calls(), 1)
        XCTAssertEqual(fresh.executed.count, 2)
        XCTAssertTrue(v.statusTextForTesting.contains("1 row"), v.statusTextForTesting)
    }

    func testConsoleDoesNotLoopWhenStillRejected() async {
        let again = Fake(rejectAt: 0)
        let (v, calls) = console(live: Fake(rejectAt: 0), sql: "select 1;") { again }
        v.run(script: true)
        await v.waitForRunForTesting()
        XCTAssertEqual(calls(), 1)
        XCTAssertTrue(v.statusTextForTesting.contains("Access denied"), v.statusTextForTesting)
    }

    func testRejectionAtLaterStatementDoesNotReplayScript() async {
        let live = Fake(rejectAt: 1)
        let (v, calls) = console(live: live, sql: "select 1;\nselect 2;") { Fake(rejectAt: nil) }
        v.run(script: true)
        await v.waitForRunForTesting()
        XCTAssertEqual(calls(), 0)
        XCTAssertEqual(live.executed.count, 1)
        XCTAssertTrue(v.statusTextForTesting.contains("Access denied"), v.statusTextForTesting)
    }

    func testExpiredLoginOffersCopyingVaultLogin() async {
        let msg = "Your Vault login has expired. Run `vault login`, then reconnect."
        let (v, calls) = console(live: nil, sql: "select 1;") { throw DatabaseError.message(msg) }
        v.run(script: true)
        await v.waitForRunForTesting()
        XCTAssertEqual(calls(), 1)
        XCTAssertTrue(v.copyLoginVisibleForTesting)
        v.copyLoginForTesting()
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "vault login")
    }

    func testVaultFailureDuringRetrySurfacesOnce() async {
        let msg = "Your Vault login has expired. Run `vault login`, then reconnect."
        let (v, calls) = console(live: Fake(rejectAt: 0), sql: "select 1;") { throw DatabaseError.message(msg) }
        v.run(script: true)
        await v.waitForRunForTesting()
        XCTAssertEqual(calls(), 1)
        XCTAssertTrue(v.statusTextForTesting.contains("vault login"))
        XCTAssertTrue(v.copyLoginVisibleForTesting)
    }

    // MARK: Final-review fixes

    func testConnectionLostClassifier() {
        XCTAssertTrue(DatabaseClient.isConnectionLost(DatabaseError.message("Connection closed.")))
        XCTAssertTrue(DatabaseClient.isConnectionLost(DatabaseError.notConnected))
        XCTAssertTrue(DatabaseClient.isConnectionLost(DatabaseError.message("Connection failed: Broken pipe")))
        XCTAssertFalse(DatabaseClient.isConnectionLost(DatabaseError.message("Unknown table 'foo' (1146)")))
        XCTAssertFalse(DatabaseClient.isConnectionLost(DatabaseError.message("Access denied for user 'x' (1045)")))
        // Server text is embedded in the message: a SQL error that mentions the phrase is not a lost connection.
        XCTAssertFalse(DatabaseClient.isConnectionLost(DatabaseError.message("You have an error in your SQL syntax near 'connection closed' (1064)")))
        XCTAssertFalse(DatabaseClient.isConnectionLost(DatabaseError.message("Unknown table 'connection closed' (1146)")))
    }

    func testLostConnectionIsEvictedNotReplayedAndNextRunReconnects() async {
        let dead = Fake(rejectAt: nil, lostAt: 0)
        let fresh = Fake(rejectAt: nil)
        let (v, calls) = console(live: dead, sql: "select 1;") { fresh }
        let id = service.store.connections[0].id
        v.run(script: true)
        await v.waitForRunForTesting()
        XCTAssertEqual(calls(), 0)
        XCTAssertEqual(dead.executed.count, 0)
        XCTAssertEqual(fresh.executed.count, 0)
        XCTAssertFalse(service.isConnected(id))
        XCTAssertEqual(dead.closeCount, 1)
        XCTAssertEqual(v.statusTextForTesting, "Connection closed. Run again to reconnect.")
        v.run(script: true)
        await v.waitForRunForTesting()
        XCTAssertEqual(calls(), 1)
        XCTAssertEqual(fresh.executed.count, 1)
        XCTAssertTrue(v.statusTextForTesting.contains("1 row"), v.statusTextForTesting)
    }

    func testMarkDeadOnlyEvictsTheSameConnection() async {
        let a = Fake(rejectAt: nil), b = Fake(rejectAt: nil)
        let (_, _) = console(live: a, sql: "") { b }
        let id = service.store.connections[0].id
        await service.markDead(id, ifCurrent: b)
        XCTAssertTrue(service.isConnected(id))
        XCTAssertEqual(b.closeCount, 0)
        await service.markDead(id, ifCurrent: a)
        XCTAssertFalse(service.isConnected(id))
        XCTAssertEqual(a.closeCount, 1)
    }

    func testConnectRejectionOnVaultConfigRetriesOnce() async {
        let fresh = Fake(rejectAt: nil)
        var n = 0
        let (v, calls) = console(live: nil, sql: "select 1;") {
            n += 1
            if n == 1 { throw DatabaseError.message("Access denied for user 'x'@'h' (1045)") }
            return fresh
        }
        v.run(script: true)
        await v.waitForRunForTesting()
        XCTAssertEqual(calls(), 2)
        XCTAssertEqual(fresh.executed.count, 1)
        XCTAssertTrue(v.statusTextForTesting.contains("1 row"), v.statusTextForTesting)
    }

    func testConnectRejectionRetriesOnlyOnce() async {
        let (v, calls) = console(live: nil, sql: "select 1;") { throw DatabaseError.message("Access denied for user 'x'@'h' (1045)") }
        v.run(script: true)
        await v.waitForRunForTesting()
        XCTAssertEqual(calls(), 2)
        XCTAssertTrue(v.statusTextForTesting.contains("Access denied"), v.statusTextForTesting)
    }

    func testVaultFailureDuringRetryIsLoggedToOutput() async {
        let msg = "Your Vault login has expired. Run `vault login`, then reconnect."
        let (v, _) = console(live: Fake(rejectAt: 0), sql: "select 1;") { throw DatabaseError.message(msg) }
        v.run(script: true)
        await v.waitForRunForTesting()
        XCTAssertTrue(v.outputTextsForTesting.contains(msg), "\(v.outputTextsForTesting)")
    }

    func testReconnectWithStaleConnectionReusesTheCurrentOne() async throws {
        let stale = Fake(rejectAt: nil), fresh = Fake(rejectAt: nil)
        let (_, calls) = console(live: stale, sql: "") { fresh }
        let id = service.store.connections[0].id
        let first = try await service.reconnect(id, replacing: stale)
        let second = try await service.reconnect(id, replacing: stale)
        XCTAssertTrue(first === fresh)
        XCTAssertTrue(second === fresh)
        XCTAssertEqual(calls(), 1)
        XCTAssertEqual(fresh.closeCount, 0)
        XCTAssertEqual(stale.closeCount, 1)
    }

    func testCancelFailureMessage() {
        XCTAssertEqual(MySQLDriver.cancelFailureMessage(DatabaseError.message("Connection failed: refused")),
                       "Cancel failed: could not open a side connection (Connection failed: refused).")
    }
}
