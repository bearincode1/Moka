import XCTest
@testable import MokaDatabase

final class ConfigTests: XCTestCase {
    func testDotEnvParse() {
        let env = DotEnv.parse("""
        # comment
        APP_NAME="My App"
        export DB_HOST=127.0.0.1 # trailing
        DB_PASSWORD='p@ss word'
        EMPTY=
        """)
        XCTAssertEqual(env["APP_NAME"], "My App")
        XCTAssertEqual(env["DB_HOST"], "127.0.0.1")
        XCTAssertEqual(env["DB_PASSWORD"], "p@ss word")
        XCTAssertEqual(env["EMPTY"], "")
    }

    func testLaravelProposal() {
        let p = DotEnv.proposals(env: ["DB_CONNECTION": "mysql", "DB_HOST": "db.local", "DB_PORT": "3307", "DB_DATABASE": "shop",
                                       "DB_USERNAME": "app", "DB_PASSWORD": "secret"], projectName: "proj")
        XCTAssertEqual(p.count, 1)
        XCTAssertEqual(p[0].0.kind, .mysql)
        XCTAssertEqual(p[0].0.host, "db.local")
        XCTAssertEqual(p[0].0.port, 3307)
        XCTAssertEqual(p[0].0.database, "shop")
        XCTAssertEqual(p[0].0.user, "app")
        XCTAssertEqual(p[0].password, "secret")
        XCTAssertTrue(DotEnv.proposals(env: ["DB_CONNECTION": "sqlite"], projectName: "p").isEmpty)
        XCTAssertTrue(DotEnv.proposals(env: ["DB_CONNECTION": "pgsql", "DB_HOST": "x"], projectName: "p").isEmpty)
    }

    func testSymfonyDatabaseURL() {
        let p = DotEnv.proposals(env: ["DATABASE_URL": "mysql://user:p%40ss@10.0.0.5:3308/app?serverVersion=8.0&charset=utf8mb4"], projectName: "proj")
        XCTAssertEqual(p.count, 1)
        XCTAssertEqual(p[0].0.host, "10.0.0.5")
        XCTAssertEqual(p[0].0.port, 3308)
        XCTAssertEqual(p[0].0.user, "user")
        XCTAssertEqual(p[0].password, "p@ss")
        XCTAssertEqual(p[0].0.database, "app")
        let q = DotEnv.proposals(env: ["DATABASE_URL": "mysql://root@localhost/db"], projectName: "p")
        XCTAssertEqual(q[0].0.port, 3306)
        XCTAssertNil(q[0].password)
        XCTAssertTrue(DotEnv.proposals(env: ["DATABASE_URL": "postgresql://u:p@h/db"], projectName: "p").isEmpty)
    }

    func testClickHouseEnv() {
        let p = DotEnv.proposals(env: ["CLICKHOUSE_HOST": "ch.local", "CLICKHOUSE_PORT": "8124", "CLICKHOUSE_USERNAME": "u",
                                       "CLICKHOUSE_PASSWORD": "pw", "CLICKHOUSE_DATABASE": "analytics"], projectName: "p")
        XCTAssertEqual(p.count, 1)
        XCTAssertEqual(p[0].0.kind, .clickhouse)
        XCTAssertEqual(p[0].0.port, 8124)
        XCTAssertEqual(p[0].password, "pw")
        let d = DotEnv.proposals(env: ["CLICKHOUSE_HOST": "h"], projectName: "p")
        XCTAssertEqual(d[0].0.port, 8123)
        XCTAssertEqual(d[0].0.user, "default")
    }

    func testImportFromDirectory() throws {
        let dir = NSTemporaryDirectory() + "moka-env-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try "DB_CONNECTION=mysql\nDB_DATABASE=a\nDB_USERNAME=u\nDB_PASSWORD=x\n".write(toFile: dir + "/.env", atomically: true, encoding: .utf8)
        try "DB_DATABASE=b\n".write(toFile: dir + "/.env.local", atomically: true, encoding: .utf8)
        let store = ConnectionStore(fileURL: URL(fileURLWithPath: dir + "/dbs.json"))
        let found = store.importFromDotEnv(root: dir)
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found[0].0.database, "b")   // .env.local overrides
    }

    func testStorePersistence() throws {
        let dir = NSTemporaryDirectory() + "moka-store-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let url = URL(fileURLWithPath: dir).appendingPathComponent("p-databases.json")
        let s = ConnectionStore(fileURL: url)
        var c = ConnectionConfig(name: "prod", kind: .clickhouse, host: "h", user: "u", useTLS: true, readOnly: true, color: "red")
        c.ssh = SSHTunnelConfig(host: "bastion", port: 2222, user: "me", identityFile: "~/.ssh/id")
        s.upsert(c)
        s.addHistory(QueryHistoryEntry(sql: "select 1"), for: c.id)
        s.addHistory(QueryHistoryEntry(sql: "select 2"), for: c.id)
        s.addHistory(QueryHistoryEntry(sql: "select 2"), for: c.id)   // dedupe consecutive
        s.flushHistory()
        let s2 = ConnectionStore(fileURL: url)
        XCTAssertEqual(s2.connections, [c])
        XCTAssertEqual(c.port, 8443)
        XCTAssertEqual(s2.history(for: c.id).map(\.sql), ["select 2", "select 1"])
        for i in 0..<250 { s2.addHistory(QueryHistoryEntry(sql: "q\(i)"), for: c.id) }
        XCTAssertEqual(s2.history(for: c.id).count, ConnectionStore.historyLimit)
        XCTAssertEqual(s2.history(for: c.id).first?.sql, "q249")
    }

    func testSSHArguments() {
        let args = SSHTunnel.arguments(SSHTunnelConfig(host: "b", port: 2200, user: "me", identityFile: "/k"), localPort: 5555, remoteHost: "db", remotePort: 3306)
        XCTAssertTrue(args.contains("5555:db:3306"))
        XCTAssertTrue(args.contains("ExitOnForwardFailure=yes"))
        XCTAssertTrue(args.contains("BatchMode=yes"))
        XCTAssertEqual(args.last, "me@b")
        XCTAssertNotNil(try? SSHTunnel.freePort())
    }

    func testPasswordStoreRoundTrip() throws {
        let id = UUID()
        PasswordStore.save("s3cret", for: id)
        defer { PasswordStore.delete(for: id) }
        guard let loaded = PasswordStore.load(for: id) else { throw XCTSkip("Keychain unavailable in this environment") }
        XCTAssertEqual(loaded, "s3cret")
        PasswordStore.save("other", for: id)
        XCTAssertEqual(PasswordStore.load(for: id), "other")
        PasswordStore.delete(for: id)
        XCTAssertNil(PasswordStore.load(for: id))
    }
}
