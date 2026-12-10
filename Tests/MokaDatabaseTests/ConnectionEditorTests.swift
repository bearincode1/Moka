import XCTest
@testable import MokaDatabase

@MainActor
final class ConnectionEditorTests: XCTestCase {
    private func model(_ config: ConnectionConfig? = nil, password: String? = nil, env: [String: String] = [:]) -> ConnectionEditorModel {
        ConnectionEditorModel(config: config ?? ConnectionConfig(name: "db", kind: .mysql), password: password, environment: env)
    }

    func testEditorDefaultsToUserAndPasswordForOldConfig() {
        let m = model()
        XCTAssertEqual(m.auth, .password)
        XCTAssertNil(m.config.authMode)
        XCTAssertNil(m.config.vault)
        XCTAssertEqual(m.vault.secretType, .dynamicRole)
    }

    func testChoosingVaultSavesVaultSettingsAndNoPassword() {
        let m = model(password: "old")
        m.auth = .vault
        m.vault.address = "https://vault.example"; m.vault.secret = "database/creds/app"
        let cfg = m.config
        XCTAssertEqual(cfg.authMode, .vault)
        XCTAssertEqual(cfg.vault?.secret, "database/creds/app")
        XCTAssertEqual(cfg.vault?.address, "https://vault.example")
        XCTAssertNil(m.passwordToStore)
    }

    func testNoAuthSavesNoPasswordAndNoVault() {
        let m = model(password: "old")
        m.auth = .none
        XCTAssertEqual(m.config.authMode, DatabaseAuth.none)
        XCTAssertNil(m.config.vault)
        XCTAssertNil(m.passwordToStore)
    }

    func testPasswordAuthStoresPassword() {
        let m = model(password: "pw")
        XCTAssertEqual(m.passwordToStore, "pw")
    }

    func testVaultAddressPrefillsFromEnvironment() {
        XCTAssertEqual(model(env: ["VAULT_ADDR": "https://env.vault"]).vault.address, "https://env.vault")
        var c = ConnectionConfig(name: "db", kind: .mysql)
        c.authMode = .vault; c.vault = VaultSettings(address: "https://mine", secret: "s")
        XCTAssertEqual(model(c, env: ["VAULT_ADDR": "https://env.vault"]).vault.address, "https://mine")
    }

    func testVaultSettingsRoundTripAndDefaultTokenFile() {
        var c = ConnectionConfig(name: "db", kind: .mysql)
        c.authMode = .vault
        c.vault = VaultSettings(address: "a", secret: "s", secretType: .keyValue, usernameKey: "u", passwordKey: "p")
        let m = model(c)
        XCTAssertEqual(m.auth, .vault)
        XCTAssertEqual(m.vault.tokenFile, "")   // default shows as the placeholder
        XCTAssertEqual(m.config.vault?.tokenFile, "~/.vault-token")
        XCTAssertEqual(m.config.vault?.secretType, .keyValue)
        XCTAssertEqual(m.config.vault?.usernameKey, "u")
    }
}
