import XCTest
@testable import MokaDatabase

final class JetBrainsImportTests: XCTestCase {
    private func xml(_ s: String) -> Data { Data(s.utf8) }

    private func shared(name: String = "Prod", uuid: String = "u1", driver: String, url: String, props: String = "") -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <project version="4"><component name="DataSourceManagerImpl" format="xml" multifile-model="true">
        <data-source source="LOCAL" name="\(name)" group="g" uuid="\(uuid)">
        <driver-ref>\(driver)</driver-ref><synchronize>true</synchronize>
        <jdbc-url>\(url)</jdbc-url>
        <jdbc-additional-properties>\(props)</jdbc-additional-properties>
        <working-dir>$ProjectFileDir$</working-dir></data-source></component></project>
        """
    }

    private func local(uuid: String = "u1", body: String) -> Data {
        xml("""
        <project version="4"><component name="dataSourceStorageLocal" created-in="X">
        <data-source name="Prod" uuid="\(uuid)"><database-info a="b"/><secret-storage>master_key</secret-storage>\(body)</data-source></component></project>
        """)
    }

    func testParsesVaultMySQL() throws {
        let props = """
        <property name="vault_address" value="https://vault.example"/><property name="vault_secret" value="db/creds/app"/>
        <property name="vault_token_file"/><property name="vault_certificate" value=""/><property name="vault_namespace" value=""/>
        <property name="secret_type" value="DYNAMIC_ROLE"/><property name="username_key" value=""/><property name="password_key" value=""/>
        """
        let c = try JetBrainsImport.parse(
            dataSources: xml(shared(driver: "mysql.8", url: "jdbc:mysql://db.example:3306", props: props)),
            local: local(body: "<user-name>first.last</user-name><auth-provider>vault</auth-provider><ssl-config use-ide-store=\"x\"><enabled>true</enabled><mode>REQUIRE</mode></ssl-config>"))
        XCTAssertEqual(c.count, 1)
        let cfg = try XCTUnwrap(c[0].config)
        XCTAssertEqual(cfg.kind, .mysql); XCTAssertEqual(cfg.host, "db.example"); XCTAssertEqual(cfg.port, 3306)
        XCTAssertEqual(cfg.auth, .vault)
        XCTAssertEqual(cfg.vault?.secret, "db/creds/app")
        XCTAssertEqual(cfg.vault?.address, "https://vault.example")
        XCTAssertEqual(cfg.vault?.tokenFile, "~/.vault-token")
        XCTAssertEqual(cfg.vault?.secretType, .dynamicRole)
        XCTAssertEqual(cfg.vault?.usernameKey, "username")
        XCTAssertTrue(cfg.useTLS)
        XCTAssertEqual(c[0].uuid, "u1"); XCTAssertEqual(c[0].driver, "mysql.8")
    }

    func testParsesUserPasswordWithDatabase() throws {
        let c = try JetBrainsImport.parse(
            dataSources: xml(shared(driver: "mysql.8", url: "jdbc:mysql://h/app?useSSL=false")),
            local: local(body: "<user-name>bob</user-name>"))
        let cfg = try XCTUnwrap(c[0].config)
        XCTAssertEqual(cfg.host, "h"); XCTAssertEqual(cfg.port, 3306)
        XCTAssertEqual(cfg.database, "app"); XCTAssertEqual(cfg.user, "bob")
        XCTAssertNil(cfg.authMode); XCTAssertFalse(cfg.useTLS)
    }

    func testParsesClickHouseNoAuthHttps() throws {
        let c = try JetBrainsImport.parse(
            dataSources: xml(shared(driver: "clickhouse", url: "jdbc:clickhouse://ch.example:8443")),
            local: local(body: "<auth-provider>no-auth</auth-provider>"))
        let cfg = try XCTUnwrap(c[0].config)
        XCTAssertEqual(cfg.kind, .clickhouse); XCTAssertEqual(cfg.port, 8443)
        XCTAssertTrue(cfg.useTLS); XCTAssertEqual(cfg.auth, .none)
    }

    func testClickHouseExplicitHttpsUrlWithoutPort() throws {
        let c = try JetBrainsImport.parse(
            dataSources: xml(shared(driver: "clickhouse", url: "jdbc:clickhouse:https://ch.example/db")), local: nil)
        let cfg = try XCTUnwrap(c[0].config)
        XCTAssertTrue(cfg.useTLS); XCTAssertEqual(cfg.port, 8443); XCTAssertEqual(cfg.database, "db"); XCTAssertEqual(cfg.host, "ch.example")
    }

    func testUnsupportedDriverIsListedWithoutConfig() throws {
        let c = try JetBrainsImport.parse(dataSources: xml(shared(driver: "duckdb", url: "jdbc:duckdb:/tmp/x.db")), local: nil)
        XCTAssertEqual(c.count, 1); XCTAssertNil(c[0].config); XCTAssertEqual(c[0].driver, "duckdb")
    }

    func testMissingLocalFileStillParses() throws {
        let c = try JetBrainsImport.parse(dataSources: xml(shared(driver: "mariadb", url: "jdbc:mariadb://h:3307/d")), local: nil)
        let cfg = try XCTUnwrap(c[0].config)
        XCTAssertEqual(cfg.kind, .mysql); XCTAssertEqual(cfg.port, 3307); XCTAssertEqual(cfg.user, ""); XCTAssertNil(cfg.authMode)
    }

    func testLocalEntryWithUnknownUUIDIgnored() throws {
        let c = try JetBrainsImport.parse(
            dataSources: xml(shared(driver: "mysql.8", url: "jdbc:mysql://h")),
            local: local(uuid: "other", body: "<user-name>x</user-name>"))
        XCTAssertEqual(c.count, 1); XCTAssertEqual(c[0].config?.user, "")
    }

    func testApplicationRootAndKeyValueSecret() throws {
        let s = shared(driver: "mysql.8", url: "jdbc:mysql://h", props: "<property name=\"secret_type\" value=\"KEY_VALUE\"/><property name=\"username_key\" value=\"u\"/>")
            .replacingOccurrences(of: "project", with: "application")
        let c = try JetBrainsImport.parse(dataSources: xml(s), local: local(body: "<auth-provider>vault</auth-provider>"))
        let v = try XCTUnwrap(c[0].config?.vault)
        XCTAssertEqual(v.secretType, .keyValue); XCTAssertEqual(v.usernameKey, "u"); XCTAssertEqual(v.passwordKey, "password")
    }

    func testSourcesPickNewestVersionAndProjects() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("jb-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        func touch(_ p: String, file: Bool = true) throws {
            let d = home.appendingPathComponent(p)
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            if file { try Data("<project/>".utf8).write(to: d.appendingPathComponent("dataSources.xml")) }
        }
        try touch("Library/Application Support/JetBrains/DataGrip2026.2/options")
        try touch("Library/Application Support/JetBrains/DataGrip2026.3/options")
        try touch("Library/Application Support/JetBrains/PhpStorm2026.3/options", file: false)
        try touch("DataGripProjects/MM/.idea")
        let s = JetBrainsImport.sources(home: home, projectRoot: nil)
        XCTAssertEqual(s.map(\.title), ["DataGrip 2026.3 — Global", "DataGrip project MM"])
    }

    func testSourcesIncludeProjectRootAndNumericVersionOrder() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("jb-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        for p in ["Library/Application Support/JetBrains/PhpStorm2026.3/options", "Library/Application Support/JetBrains/PhpStorm2027.1/options", "proj/.idea"] {
            let d = home.appendingPathComponent(p)
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            try Data("<project/>".utf8).write(to: d.appendingPathComponent("dataSources.xml"))
        }
        let s = JetBrainsImport.sources(home: home, projectRoot: home.appendingPathComponent("proj").path)
        XCTAssertEqual(s.map(\.title), ["PhpStorm 2027.1 — Global", "This project"])
    }

    func testCandidatesReadsFilesAndUnreadableIsEmpty() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("jb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(shared(driver: "mysql.8", url: "jdbc:mysql://h").utf8).write(to: dir.appendingPathComponent("dataSources.xml"))
        try local(body: "<user-name>bob</user-name>").write(to: dir.appendingPathComponent("dataSources.local.xml"))
        let src = JetBrainsSource(title: "t", directory: dir)
        XCTAssertEqual(JetBrainsImport.candidates(in: src).first?.config?.user, "bob")
        XCTAssertTrue(JetBrainsImport.candidates(in: JetBrainsSource(title: "t", directory: dir.appendingPathComponent("nope"))).isEmpty)
    }

    func testDuplicateDetection() {
        let a = ConnectionConfig(name: "a", kind: .mysql, host: "h", port: 3306, user: "u", database: "d")
        let same = ConnectionConfig(name: "b", kind: .mysql, host: "h", port: 3306, user: "u", database: "d")
        XCTAssertTrue(JetBrainsImport.isDuplicate(same, of: [a]))
        var v1 = a; v1.authMode = .vault; v1.vault = VaultSettings(secret: "s1")
        var v2 = a; v2.authMode = .vault; v2.vault = VaultSettings(secret: "s2")
        XCTAssertFalse(JetBrainsImport.isDuplicate(v2, of: [v1]))
        XCTAssertTrue(JetBrainsImport.isDuplicate(v1, of: [v1]))
    }

    // MARK: Import sheet model

    private func candidate(_ uuid: String, _ name: String, host: String = "h", auth: DatabaseAuth = .password, supported: Bool = true) -> JetBrainsCandidate {
        var cfg = ConnectionConfig(name: name, kind: .mysql, host: host, port: 3306, user: "u", database: "d")
        cfg.authMode = auth
        return JetBrainsCandidate(uuid: uuid, name: name, driver: supported ? "mysql_8" : "postgresql", config: supported ? cfg : nil)
    }

    private func model(_ cands: [JetBrainsCandidate], existing: [ConnectionConfig] = []) -> JetBrainsImportModel {
        JetBrainsImportModel(sources: [(JetBrainsSource(title: "S", directory: URL(fileURLWithPath: "/nonexistent")), cands)], existing: existing)
    }

    func testDuplicatesStartUnticked() {
        let existing = candidate("x", "Dup", host: "dup.example").config!
        let m = model([candidate("a", "A"), candidate("x", "Dup", host: "dup.example")], existing: [existing])
        let rows = m.rows
        XCTAssertTrue(rows[0].isChecked); XCTAssertFalse(rows[0].isDuplicate)
        XCTAssertFalse(rows[1].isChecked); XCTAssertTrue(rows[1].isDuplicate)
        XCTAssertEqual(m.selectedConfigs().map(\.uuid), ["a"])
    }

    func testUnsupportedRowsCannotBeChecked() {
        var m = model([candidate("a", "A", supported: false)])
        XCTAssertFalse(m.rows[0].isSupported)
        XCTAssertFalse(m.rows[0].isChecked)
        m.setChecked(true, row: 0)
        XCTAssertFalse(m.rows[0].isChecked)
        XCTAssertTrue(m.selectedConfigs().isEmpty)
        XCTAssertFalse(m.canImport)
    }

    func testImportCopiesPasswordsOnlyForUserPasswordConnections() {
        let m = model([candidate("p", "P", host: "h1"), candidate("v", "V", host: "h2", auth: .vault), candidate("n", "N", host: "h3", auth: .none)])
        var looked: [String] = []; var saved: [(String, UUID)] = []
        let r = m.performImport(lookupPassword: { looked.append($0); return "pw" }, savePassword: { saved.append(($0, $1)) })
        XCTAssertEqual(looked, ["p"])
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved[0].0, "pw")
        XCTAssertEqual(r.configs.count, 3)
        XCTAssertEqual(saved[0].1, r.configs.first { $0.name == "P" }!.id)
        XCTAssertEqual(r.copied, 1); XCTAssertEqual(r.needPassword, 0)
        XCTAssertEqual(Set(r.configs.map(\.id)).count, 3)
    }

    func testImportWithoutCopyPasswordsNeverReadsKeychain() {
        var m = model([candidate("p", "P")])
        m.copyPasswords = false
        var called = false
        let r = m.performImport(lookupPassword: { _ in called = true; return "pw" }, savePassword: { _, _ in called = true })
        XCTAssertFalse(called)
        XCTAssertEqual(r.configs.count, 1)
        XCTAssertEqual(r.needPassword, 1)
    }

    func testSummaryText() {
        XCTAssertEqual(JetBrainsImportModel.summary(imported: 3, copied: 1, needPassword: 1),
                       "Imported 3 connections. 1 password copied; 1 needs a password.")
        XCTAssertEqual(JetBrainsImportModel.summary(imported: 1, copied: 2, needPassword: 2),
                       "Imported 1 connection. 2 passwords copied; 2 need a password.")
        XCTAssertEqual(JetBrainsImportModel.summary(imported: 2, copied: 0, needPassword: 0), "Imported 2 connections.")
    }

    func testFolderSourceUsesIdeaAndFolderName() {
        let s = JetBrainsImportModel.folderSource(URL(fileURLWithPath: "/tmp/proj"))
        XCTAssertEqual(s.title, "proj")
        XCTAssertEqual(s.directory.path, "/tmp/proj/.idea")
    }

    // MARK: Fix round 1

    func testKeychainMissForOneItem() {
        let m = model([candidate("a", "A", host: "h1"), candidate("b", "B", host: "h2")])
        var saved = 0
        let r = m.performImport(lookupPassword: { $0 == "a" ? "pw" : nil }, savePassword: { _, _ in saved += 1 })
        XCTAssertEqual(r.copied, 1); XCTAssertEqual(r.needPassword, 1); XCTAssertEqual(saved, 1)
    }

    func testAppendKeepsRowMapping() {
        var m = model([candidate("a", "A", host: "h1")])
        m.append(JetBrainsSource(title: "T", directory: URL(fileURLWithPath: "/other")), [candidate("b", "B", host: "h2")])
        XCTAssertEqual(m.rows.map(\.source), [0, 1])
        m.setChecked(false, row: 0)
        XCTAssertEqual(m.selectedConfigs().map(\.uuid), ["b"])
        let r = m.performImport(lookupPassword: { _ in "pw" }, savePassword: { _, _ in })
        XCTAssertEqual(r.configs.map(\.name), ["B"])
    }

    func testCandidateVersusCandidateDuplicateStartsUnticked() {
        var m = JetBrainsImportModel(sources: [
            (JetBrainsSource(title: "A", directory: URL(fileURLWithPath: "/a")), [candidate("a", "One")]),
            (JetBrainsSource(title: "B", directory: URL(fileURLWithPath: "/b")), [candidate("b", "Two")]),
        ], existing: [])
        XCTAssertTrue(m.rows[0].isChecked)
        XCTAssertTrue(m.rows[1].isDuplicate); XCTAssertFalse(m.rows[1].isChecked)
        m.setChecked(true, row: 1)
        let r = m.performImport(lookupPassword: { _ in nil }, savePassword: { _, _ in })
        XCTAssertEqual(r.configs.count, 1)
    }

    func testSameFolderAppendedTwiceAddsNothing() {
        var m = JetBrainsImportModel(sources: [], existing: [])
        let src = JetBrainsSource(title: "S", directory: URL(fileURLWithPath: "/folder/.idea"))
        m.append(src, [candidate("a", "A")])
        m.append(src, [candidate("a", "A")])
        XCTAssertEqual(m.rows.count, 1)
        XCTAssertEqual(m.sources.count, 1)
    }

    // MARK: Final fix wave

    private func sslConfig(_ mode: String?) -> Data {
        let m = mode.map { "<mode>\($0)</mode>" } ?? ""
        return local(body: "<user-name>u</user-name><ssl-config><enabled>true</enabled>\(m)</ssl-config>")
    }

    private func tlsConfig(mode: String?, enabled: Bool = true) throws -> ConnectionConfig {
        let l = enabled ? sslConfig(mode) : local(body: "<user-name>u</user-name><ssl-config><enabled>false</enabled></ssl-config>")
        let c = try JetBrainsImport.parse(dataSources: xml(shared(driver: "mysql.8", url: "jdbc:mysql://h:3306")), local: l)
        return try XCTUnwrap(c[0].config)
    }

    func testSslModeRequireDoesNotVerify() throws {
        let cfg = try tlsConfig(mode: "REQUIRE")
        XCTAssertTrue(cfg.useTLS); XCTAssertFalse(cfg.tlsVerify)
        let absent = try tlsConfig(mode: nil)
        XCTAssertTrue(absent.useTLS); XCTAssertFalse(absent.tlsVerify)
    }

    func testSslModeVerifyKeepsVerification() throws {
        for m in ["VERIFY_CA", "VERIFY_FULL", "VERIFY_IDENTITY"] {
            let cfg = try tlsConfig(mode: m)
            XCTAssertTrue(cfg.useTLS, m); XCTAssertTrue(cfg.tlsVerify, m)
        }
        let off = try tlsConfig(mode: "REQUIRE", enabled: false)
        XCTAssertFalse(off.useTLS); XCTAssertTrue(off.tlsVerify)
    }

    func testVaultDuplicateRequiresSameDatabase() {
        func vault(_ db: String?) -> ConnectionConfig {
            var c = ConnectionConfig(name: "V", kind: .mysql, host: "h", port: 3306, user: "", database: db)
            c.authMode = .vault
            var v = VaultSettings(); v.secret = "s"; c.vault = v
            return c
        }
        XCTAssertFalse(JetBrainsImport.isDuplicate(vault("a"), of: [vault("b")]))
        XCTAssertTrue(JetBrainsImport.isDuplicate(vault("a"), of: [vault("a")]))
        XCTAssertTrue(JetBrainsImport.isDuplicate(vault(nil), of: [vault("")]))
    }

    func testSummaryMentionsSkippedDuplicates() {
        XCTAssertEqual(JetBrainsImportModel.summary(imported: 2, copied: 0, needPassword: 0, skipped: 1),
                       "Imported 2 connections. 1 duplicate skipped.")
        XCTAssertEqual(JetBrainsImportModel.summary(imported: 1, copied: 1, needPassword: 0, skipped: 3),
                       "Imported 1 connection. 1 password copied; 0 need a password. 3 duplicates skipped.")
        XCTAssertEqual(JetBrainsImportModel.summary(imported: 1, copied: 0, needPassword: 0, skipped: 0), "Imported 1 connection.")
    }

    func testPerformImportCountsSkippedDuplicates() {
        var m = JetBrainsImportModel(sources: [
            (JetBrainsSource(title: "A", directory: URL(fileURLWithPath: "/a")), [candidate("a", "One")]),
            (JetBrainsSource(title: "B", directory: URL(fileURLWithPath: "/b")), [candidate("b", "Two")]),
        ], existing: [])
        m.setChecked(true, row: 1)
        let r = m.performImport(lookupPassword: { _ in nil }, savePassword: { _, _ in })
        XCTAssertEqual(r.configs.count, 1); XCTAssertEqual(r.skipped, 1)
    }

    func testRowTextAndDuplicateWording() {
        var vault = candidate("v", "Prod", host: "db.example", auth: .vault)
        XCTAssertEqual(JetBrainsImportModel(sources: [], existing: []).rowText(of: JetBrainsImportModel.Row(source: 0, candidate: vault, isDuplicate: false, isChecked: true)).detail,
                       "MySQL / MariaDB · db.example:3306 · Vault")
        vault.config?.authMode = DatabaseAuth.none
        let m = model([candidate("a", "A", host: "h1"), candidate("n", "N", host: "h2", auth: .none), candidate("x", "X", supported: false),
                       candidate("a2", "A2", host: "h1")], existing: [candidate("e", "E", host: "h3").config!])
        XCTAssertEqual(m.rowText(of: m.rows[0]).title, "A")
        XCTAssertEqual(m.rowText(of: m.rows[0]).detail, "MySQL / MariaDB · h1:3306 · u")
        XCTAssertEqual(m.rowText(of: m.rows[1]).detail, "MySQL / MariaDB · h2:3306 · No auth")
        XCTAssertEqual(m.rowText(of: m.rows[2]).detail, "postgresql (not supported)")
        XCTAssertEqual(m.rowText(of: m.rows[3]).detail, "MySQL / MariaDB · h1:3306 · u · Duplicate of a row above")
        let m2 = model([candidate("e", "E", host: "h3")], existing: [candidate("e", "E", host: "h3").config!])
        XCTAssertTrue(m2.rowText(of: m2.rows[0]).detail.hasSuffix("Already in Moka"))
        var empty = candidate("p", "P"); empty.config?.user = ""
        XCTAssertTrue(m.rowText(of: .init(source: 0, candidate: empty, isDuplicate: false, isChecked: true)).detail.hasSuffix("User & Password"))
    }

    func testLocalAdditionalPropertiesOverrideShared() throws {
        let sharedProps = "<property name=\"vault_address\" value=\"https://old\"/><property name=\"vault_secret\" value=\"s/old\"/>"
        let l = local(body: "<auth-provider>vault</auth-provider><jdbc-additional-properties><property name=\"vault_secret\" value=\"s/new\"/></jdbc-additional-properties>")
        let c = try JetBrainsImport.parse(dataSources: xml(shared(driver: "mysql.8", url: "jdbc:mysql://h", props: sharedProps)), local: l)
        let cfg = try XCTUnwrap(c[0].config)
        XCTAssertEqual(cfg.vault?.secret, "s/new")
        XCTAssertEqual(cfg.vault?.address, "https://old")
    }
}
