import XCTest
@testable import MokaDatabase

/// Saved Vault users: reused until they expire, replaced when the server refuses them.
final class VaultReuseTests: XCTestCase {
    /// An in-memory stand-in for the Keychain.
    private final class Memory: @unchecked Sendable {
        var items: [String: VaultCredentials] = [:]
        var deleted: [String] = []
        var cache: VaultCredentialCache {
            VaultCredentialCache(load: { self.items[$0] }, save: { self.items[$0] = $1 },
                                 delete: { self.deleted.append($0); self.items[$0] = nil })
        }
    }

    /// Counts Vault requests and answers each with the next user.
    private final class FakeVault: @unchecked Sendable {
        var calls = 0
        var lease: TimeInterval? = 3600
        let now: Date
        init(now: Date) { self.now = now }
        func fetch(_ s: VaultSettings) throws -> VaultCredentials {
            calls += 1
            return VaultCredentials(username: "fresh-\(calls)", password: "p\(calls)", expires: lease.map { now.addingTimeInterval($0) })
        }
    }

    private final class Conn: DatabaseConnection, @unchecked Sendable {
        let config: ConnectionConfig
        init(_ c: ConnectionConfig) { config = c }
        func execute(_ sql: String, maxRows: Int) async throws -> QueryResult { QueryResult() }
        func execute(_ sql: String, maxRows: Int, database: String?) async throws -> QueryResult { QueryResult() }
        func ping() async throws {}
        func databases() async throws -> [String] { [] }
        func tables(in database: String) async throws -> [TableInfo] { [] }
        func columns(of table: String, in database: String) async throws -> [ColumnInfo] { [] }
        func indexes(of table: String, in database: String) async throws -> [IndexInfo] { [] }
        func createStatement(of table: String, in database: String) async throws -> String { "" }
        func cancelCurrentQuery() async {}
        func close() async {}
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let settings = VaultSettings(address: "https://vault.test/", secret: "/database/creds/read")
    private var config: ConnectionConfig {
        var c = ConnectionConfig(name: "c", kind: .mysql)
        c.authMode = .vault; c.vault = settings
        return c
    }
    private var key: String { VaultCredentialCache.key(settings, environment: [:]) }

    func testKeyIgnoresSlashesAndCaseButNotSecretOrNamespace() {
        let a = VaultCredentialCache.key(VaultSettings(address: "https://Vault.test/", secret: "/db/creds/read/"), environment: [:])
        let b = VaultCredentialCache.key(VaultSettings(address: " https://vault.test", secret: "db/creds/read"), environment: [:])
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, VaultCredentialCache.key(VaultSettings(address: "https://vault.test", secret: "db/creds/write"), environment: [:]))
        XCTAssertNotEqual(a, VaultCredentialCache.key(VaultSettings(address: "https://vault.test", secret: "db/creds/read", namespace: "team"),
                                                      environment: [:]))
        let viaEnv = VaultCredentialCache.key(VaultSettings(address: "", secret: "db/creds/read"), environment: ["VAULT_ADDR": "https://vault.test"])
        XCTAssertEqual(a, viaEnv)
    }

    func testSavedUserIsReusedWithoutAskingVault() async throws {
        let mem = Memory(), vault = FakeVault(now: now)
        mem.items[key] = VaultCredentials(username: "saved", password: "s", expires: now.addingTimeInterval(600))
        let (c, p, until) = try await DatabaseClient.resolveVault(config, fresh: false, cache: mem.cache, now: now, vault: vault.fetch)
        XCTAssertEqual(c.user, "saved"); XCTAssertEqual(p, "s")
        XCTAssertEqual(until, now.addingTimeInterval(600))
        XCTAssertEqual(vault.calls, 0)
    }

    func testUserExpiringWithinAMinuteIsReplacedAndSaved() async throws {
        let mem = Memory(), vault = FakeVault(now: now)
        mem.items[key] = VaultCredentials(username: "old", password: "o", expires: now.addingTimeInterval(59))
        let (c, _, until) = try await DatabaseClient.resolveVault(config, fresh: false, cache: mem.cache, now: now, vault: vault.fetch)
        XCTAssertEqual(c.user, "fresh-1"); XCTAssertNil(until)
        XCTAssertEqual(vault.calls, 1)
        XCTAssertEqual(mem.items[key]?.username, "fresh-1")
        XCTAssertEqual(mem.items[key]?.expires, now.addingTimeInterval(3600))
    }

    func testCredentialsWithoutLeaseAreNotSaved() async throws {
        let mem = Memory(), vault = FakeVault(now: now)
        vault.lease = nil
        _ = try await DatabaseClient.resolveVault(config, fresh: false, cache: mem.cache, now: now, vault: vault.fetch)
        XCTAssertTrue(mem.items.isEmpty)
    }

    func testFreshSkipsTheSavedUser() async throws {
        let mem = Memory(), vault = FakeVault(now: now)
        mem.items[key] = VaultCredentials(username: "saved", password: "s", expires: now.addingTimeInterval(600))
        let (c, _, _) = try await DatabaseClient.resolveVault(config, fresh: true, cache: mem.cache, now: now, vault: vault.fetch)
        XCTAssertEqual(c.user, "fresh-1")
    }

    func testRefusedSavedUserIsDeletedAndReplacedOnce() async throws {
        let mem = Memory(), vault = FakeVault(now: now)
        mem.items[key] = VaultCredentials(username: "saved", password: "s", expires: now.addingTimeInterval(600))
        var logins: [String] = []
        let (conn, until) = try await DatabaseClient.connectDetailed(
            config, password: nil, cache: mem.cache, now: now, vault: vault.fetch
        ) { c, _ in
            logins.append(c.user)
            if c.user == "saved" { throw DatabaseError.message("Access denied for user 'saved'@'h' (1045)") }
            return Conn(c)
        }
        XCTAssertEqual(logins, ["saved", "fresh-1"])
        XCTAssertEqual(conn.config.user, "fresh-1")
        XCTAssertNil(until)
        XCTAssertEqual(mem.deleted, [key])
        XCTAssertEqual(mem.items[key]?.username, "fresh-1")
    }

    func testOtherErrorsWithASavedUserAreNotRetried() async {
        let mem = Memory(), vault = FakeVault(now: now)
        mem.items[key] = VaultCredentials(username: "saved", password: "s", expires: now.addingTimeInterval(600))
        do {
            _ = try await DatabaseClient.connectDetailed(config, password: nil, cache: mem.cache, now: now, vault: vault.fetch) { _, _ in
                throw DatabaseError.message("connection failed: timeout")
            }
            XCTFail("expected an error")
        } catch {}
        XCTAssertEqual(vault.calls, 0)
        XCTAssertEqual(mem.items[key]?.username, "saved", "a network failure says nothing about the saved user")
    }

    func testFreshUserRefusedIsReportedWithoutAnotherVaultRequest() async {
        let mem = Memory(), vault = FakeVault(now: now)
        do {
            _ = try await DatabaseClient.connectDetailed(config, password: nil, cache: mem.cache, now: now, vault: vault.fetch) { c, _ in
                throw DatabaseError.message("Access denied for user '\(c.user)'@'h' (1045)")
            }
            XCTFail("expected an error")
        } catch {}
        XCTAssertEqual(vault.calls, 1)
    }

    func testPasswordConnectionsNeverTouchTheCache() async throws {
        let mem = Memory(), vault = FakeVault(now: now)
        var c = ConnectionConfig(name: "c", kind: .mysql); c.user = "me"
        let (conn, until) = try await DatabaseClient.connectDetailed(c, password: "pw", cache: mem.cache, now: now, vault: vault.fetch) { c, p in
            XCTAssertEqual(p, "pw"); return Conn(c)
        }
        XCTAssertEqual(conn.config.user, "me"); XCTAssertNil(until)
        XCTAssertEqual(vault.calls, 0); XCTAssertTrue(mem.items.isEmpty)
    }

    func testKeychainRoundTrip() {
        let k = "moka-test-\(UUID().uuidString)"
        let creds = VaultCredentials(username: "u", password: "p", expires: Date(timeIntervalSince1970: 1_900_000_000))
        VaultCredentialCache.keychain.save(k, creds)
        XCTAssertEqual(VaultCredentialCache.keychain.load(k), creds)
        VaultCredentialCache.keychain.delete(k)
        XCTAssertNil(VaultCredentialCache.keychain.load(k))
    }

    func testValidUntilText() {
        let cal = Calendar.current
        let today = cal.date(bySettingHour: 20, minute: 21, second: 0, of: Date())!
        XCTAssertFalse(DatabaseClient.validUntilText(today).contains(String(cal.component(.year, from: today))))
        XCTAssertTrue(DatabaseClient.validUntilText(today).hasPrefix("saved Vault user, valid until "))
    }
}
