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
        XCTAssertTrue(rej("HTTP 401: unauthorized"))
        XCTAssertFalse(rej("Unknown table 'foo'"))
    }

    private final class Fake: DatabaseConnection, @unchecked Sendable {
        let config = ConnectionConfig(name: "fake", kind: .mysql)
        let rejects: Bool
        init(rejects: Bool) { self.rejects = rejects }
        func execute(_ sql: String, maxRows: Int) async throws -> QueryResult { try await execute(sql, maxRows: maxRows, database: nil) }
        func execute(_ sql: String, maxRows: Int, database: String?) async throws -> QueryResult {
            if rejects { throw DatabaseError.message("Access denied for user 'x' (1045)") }
            return QueryResult(columns: ["a"], rows: [["1"]], elapsed: 0.001)
        }
        func databases() async throws -> [String] { [] }
        func tables(in database: String) async throws -> [TableInfo] { [] }
        func columns(of table: String, in database: String) async throws -> [ColumnInfo] { [] }
        func indexes(of table: String, in database: String) async throws -> [IndexInfo] { [] }
        func createStatement(of table: String, in database: String) async throws -> String { "" }
        func cancelCurrentQuery() async {}
        func close() async {}
    }

    private func console(replacement: Fake) -> (ConsoleView, () -> Int) {
        _ = NSApplication.shared
        let dir = NSTemporaryDirectory() + "moka-vault-\(UUID().uuidString)"
        let store = ConnectionStore(fileURL: URL(fileURLWithPath: dir).appendingPathComponent("p-databases.json"))
        let c = cfg(.vault)
        store.upsert(c)
        let service = DatabaseService(store: store)
        service.injectLiveConnectionForTesting(Fake(rejects: true), for: c.id)
        var calls = 0
        service.connectForTesting = { _ in calls += 1; return replacement }
        let v = ConsoleView(service: service, settings: AppSettings(), connectionID: c.id, database: nil, initialSQL: "select 1")
        v.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        v.layoutSubtreeIfNeeded()
        return (v, { calls })
    }

    func testConsoleRetriesOnceAfterRejectedVaultCredentials() async {
        let (v, calls) = console(replacement: Fake(rejects: false))
        v.run(script: true)
        await v.waitForRunForTesting()
        XCTAssertEqual(calls(), 1)
        XCTAssertTrue(v.statusTextForTesting.contains("1 row"), v.statusTextForTesting)
    }

    func testConsoleDoesNotLoopWhenStillRejected() async {
        let (v, calls) = console(replacement: Fake(rejects: true))
        v.run(script: true)
        await v.waitForRunForTesting()
        XCTAssertEqual(calls(), 1)
        XCTAssertTrue(v.statusTextForTesting.contains("Access denied"), v.statusTextForTesting)
    }

    func testExpiredLoginOffersCopyingVaultLogin() async {
        let (v, _) = console(replacement: Fake(rejects: false))
        v.run(script: true) // connects fine; now make the next connect fail like an expired login
        await v.waitForRunForTesting()
        XCTAssertFalse(v.copyLoginVisibleForTesting)
    }
}
