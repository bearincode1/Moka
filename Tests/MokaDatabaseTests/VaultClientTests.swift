import XCTest
@testable import MokaDatabase

/// Answers Vault requests with one canned response and records what was asked.
final class VaultStubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var answer: (status: Int, body: String) = (200, "{}")
    nonisolated(unsafe) static var requests: [URLRequest] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.append(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.answer.status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.answer.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class VaultClientTests: XCTestCase {
    private var tokenFile: String!

    private func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [VaultStubProtocol.self]
        return URLSession(configuration: config)
    }

    override func setUp() {
        VaultStubProtocol.answer = (200, "{}"); VaultStubProtocol.requests = []
        tokenFile = NSTemporaryDirectory() + "vault-token-\(UUID().uuidString)"
        try? "tok\n".write(toFile: tokenFile, atomically: true, encoding: .utf8)
    }
    override func tearDown() { try? FileManager.default.removeItem(atPath: tokenFile) }

    private func settings(address: String = "https://vault.test", secret: String = "database/creds/app",
                          namespace: String = "", type: VaultSecretType = .dynamicRole,
                          usernameKey: String = "username", passwordKey: String = "password") -> VaultSettings {
        VaultSettings(address: address, secret: secret, tokenFile: tokenFile, namespace: namespace,
                      secretType: type, usernameKey: usernameKey, passwordKey: passwordKey)
    }

    private func message(_ s: VaultSettings, environment: [String: String] = [:]) async -> String? {
        do { _ = try await VaultClient.credentials(s, environment: environment, session: session()); return nil }
        catch { return (error as? DatabaseError).flatMap { $0.errorDescription } ?? "\(error)" }
    }

    func testOldConnectionJSONDecodesAsPassword() throws {
        var config = ConnectionConfig(name: "x", kind: .mysql)
        config.authMode = .vault; config.vault = settings()
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as! [String: Any]
        object.removeValue(forKey: "authMode"); object.removeValue(forKey: "vault")
        let old = try JSONDecoder().decode(ConnectionConfig.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(old.auth, .password)
        XCTAssertNil(old.vault)
    }

    func testDynamicRoleReadsUsernameAndPassword() async throws {
        VaultStubProtocol.answer = (200, #"{"data":{"username":"v-u","password":"p"}}"#)
        let creds = try await VaultClient.credentials(settings(namespace: "team"), environment: [:], session: session())
        XCTAssertEqual(creds, VaultCredentials(username: "v-u", password: "p"))
        let request = VaultStubProtocol.requests[0]
        XCTAssertEqual(request.url?.absoluteString, "https://vault.test/v1/database/creds/app")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Vault-Token"), "tok")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Vault-Namespace"), "team")

        _ = try await VaultClient.credentials(settings(), environment: [:], session: session())
        XCTAssertNil(VaultStubProtocol.requests[1].value(forHTTPHeaderField: "X-Vault-Namespace"))
    }

    func testLeaseDurationSetsExpiry() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        VaultStubProtocol.answer = (200, #"{"lease_duration":3600,"data":{"username":"u","password":"p"}}"#)
        let leased = try await VaultClient.credentials(settings(), environment: [:], session: session(), now: now)
        XCTAssertEqual(leased.expires, now.addingTimeInterval(3600))
        VaultStubProtocol.answer = (200, #"{"lease_duration":0,"data":{"username":"u","password":"p"}}"#)
        let unleased = try await VaultClient.credentials(settings(), environment: [:], session: session(), now: now)
        XCTAssertNil(unleased.expires)
    }

    func testKeyValueV2AndV1() async throws {
        let s = settings(secret: "secret/data/db", type: .keyValue, usernameKey: "user", passwordKey: "pw")
        VaultStubProtocol.answer = (200, #"{"data":{"data":{"user":"a","pw":"b"}}}"#)
        let v2 = try await VaultClient.credentials(s, environment: [:], session: session())
        XCTAssertEqual(v2, VaultCredentials(username: "a", password: "b"))
        VaultStubProtocol.answer = (200, #"{"data":{"user":"a","pw":"b"}}"#)
        let v1 = try await VaultClient.credentials(s, environment: [:], session: session())
        XCTAssertEqual(v1, VaultCredentials(username: "a", password: "b"))
    }

    func testEnvTokenAndAddressWin() async throws {
        VaultStubProtocol.answer = (200, #"{"data":{"username":"u","password":"p"}}"#)
        _ = try await VaultClient.credentials(settings(address: ""),
                                              environment: ["VAULT_TOKEN": "envtok", "VAULT_ADDR": "https://env.vault"],
                                              session: session())
        let request = VaultStubProtocol.requests[0]
        XCTAssertEqual(request.url?.host, "env.vault")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Vault-Token"), "envtok")
    }

    func testMissingTokenOrForbiddenSaysVaultLogin() async {
        var s = settings(); s.tokenFile = "/nonexistent/vault-token"
        let missing = await message(s)
        XCTAssertTrue(missing?.contains("Run `vault login`") ?? false, missing ?? "nil")
        VaultStubProtocol.answer = (403, #"{"errors":["permission denied"]}"#)
        let forbidden = await message(settings())
        XCTAssertTrue(forbidden?.contains("Run `vault login`") ?? false, forbidden ?? "nil")
        XCTAssertEqual(forbidden, "Your Vault login has expired. Run `vault login`, then reconnect. (Vault: permission denied)")
        VaultStubProtocol.answer = (403, "")
        let bare = await message(settings())
        XCTAssertEqual(bare, VaultClient.loginMessage)
    }

    func testRequestsBypassCaches() async throws {
        VaultStubProtocol.answer = (200, #"{"data":{"username":"u","password":"p"}}"#)
        _ = try await VaultClient.credentials(settings(), environment: [:], session: session())
        XCTAssertEqual(VaultStubProtocol.requests[0].cachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
        XCTAssertNil(VaultClient.makeSession().configuration.urlCache)
    }

    func testRedirectToAnotherHostIsRefusedSameHostFollowed() async {
        let delegate = VaultClient.SessionDelegate(certificates: [], caPath: nil)
        let task = URLSession(configuration: .ephemeral).dataTask(with: URL(string: "https://vault.test/v1/x")!)
        let response = HTTPURLResponse(url: URL(string: "https://vault.test/v1/x")!, statusCode: 307, httpVersion: nil, headerFields: nil)!
        func redirect(to url: String) async -> URLRequest? {
            await withCheckedContinuation { cont in
                delegate.urlSession(URLSession.shared, task: task, willPerformHTTPRedirection: response,
                                    newRequest: URLRequest(url: URL(string: url)!)) { cont.resume(returning: $0) }
            }
        }
        let other = await redirect(to: "https://evil.test/v1/x")
        XCTAssertNil(other)
        let same = await redirect(to: "https://vault.test/v1/y")
        XCTAssertEqual(same?.url?.path, "/v1/y")
        let downgraded = await redirect(to: "http://vault.test/v1/y")
        XCTAssertNil(downgraded, "the token must not follow a redirect to plain http")
        let otherPort = await redirect(to: "https://vault.test:8443/v1/y")
        XCTAssertNil(otherPort)
    }

    func testOtherVaultErrorShowsVaultText() async {
        VaultStubProtocol.answer = (404, #"{"errors":["no handler for route"]}"#)
        let text = await message(settings())
        XCTAssertEqual(text, "Vault: no handler for route")
    }
}
