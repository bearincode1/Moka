import XCTest
import MokaTasks

/// Answers Jira requests from a table keyed by URL path.
final class JiraStubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var responses: [String: (status: Int, body: String)] = [:]
    nonisolated(unsafe) static var requested: [String] = []
    /// Each request's host and whether it carried credentials.
    nonisolated(unsafe) static var authorized: [String: Bool] = [:]
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        Self.requested.append(url.path + (url.query.map { "?" + $0 } ?? ""))
        Self.authorized[url.host ?? ""] = request.value(forHTTPHeaderField: "Authorization") != nil
        let answer = Self.responses[url.path] ?? (404, "{}")
        let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(answer.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// One issue by key, for the review brief's ticket.
final class JiraIssueTests: XCTestCase {
    private func client() -> JiraClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [JiraStubProtocol.self]
        return JiraClient(configuration: JiraConfiguration(siteURL: URL(string: "https://acme.atlassian.net")!,
                                                           accountEmail: "a@b.c", projectKey: "PROJ", statusMapping: [:]),
                          token: "t", session: URLSession(configuration: config))
    }

    override func setUp() { JiraStubProtocol.responses = [:]; JiraStubProtocol.requested = []; JiraStubProtocol.authorized = [:] }

    func testIssueByKey() async throws {
        JiraStubProtocol.responses["/rest/api/3/issue/PROJ-12"] = (200, """
        {"key":"PROJ-12","fields":{"summary":"Login redirect","description":{"type":"doc","content":[{"type":"paragraph","content":[{"type":"text","text":"Send users to the dashboard."}]}]},"status":{"name":"In Progress"}}}
        """)
        let issue = try await client().issue(key: "PROJ-12")
        XCTAssertEqual(issue?.key, "PROJ-12")
        XCTAssertEqual(issue?.fields.summary, "Login redirect")
        XCTAssertTrue(issue?.fields.description?.plainText.contains("Send users to the dashboard.") ?? false)
        XCTAssertEqual(JiraStubProtocol.requested, ["/rest/api/3/issue/PROJ-12?fields=summary,description,status"])
    }

    func testUnknownIssueIsNil() async throws {
        let issue = try await client().issue(key: "PROJ-999")
        XCTAssertNil(issue)
    }

    func testOtherFailuresThrow() async {
        JiraStubProtocol.responses["/rest/api/3/issue/PROJ-1"] = (401, "{}")
        do { _ = try await client().issue(key: "PROJ-1"); XCTFail("expected an error") } catch {}
    }

    func testDescriptionPlainTextKeepsOnlyTheText() throws {
        let json = #"{"type":"doc","version":1,"content":[{"type":"paragraph","content":[{"type":"text","text":"Round half up."}]},{"type":"bulletList","content":[{"type":"listItem","content":[{"type":"paragraph","content":[{"type":"text","text":"Refunds too","marks":[{"type":"strong"}]}]}]}]}]}"#
        let value = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        XCTAssertEqual(value.plainText, "Round half up.\nRefunds too")
    }

    func testAssigneeDecodesWithItsAvatar() throws {
        let json = #"{"key":"FN-1","fields":{"summary":"S","assignee":{"accountId":"acc-1","displayName":"Ana Ruiz","avatarUrls":{"16x16":"https://avatars.example/16.png","48x48":"https://avatars.example/48.png"}}}}"#
        let issue = try JSONDecoder().decode(JiraIssue.self, from: Data(json.utf8))
        XCTAssertEqual(issue.fields.assignee?.displayName, "Ana Ruiz")
        XCTAssertEqual(issue.fields.assignee?.accountId, "acc-1")
        XCTAssertEqual(issue.fields.assignee?.avatarURL?.absoluteString, "https://avatars.example/48.png")
    }

    func testAvatarFromTheSiteIsFetched() async throws {
        JiraStubProtocol.responses["/secure/useravatar"] = (200, "PNG")
        let data = try await client().avatar(at: URL(string: "https://acme.atlassian.net/secure/useravatar?ownerId=acc-1")!)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "PNG")
        XCTAssertEqual(JiraStubProtocol.requested, ["/secure/useravatar?ownerId=acc-1"])
        XCTAssertEqual(JiraStubProtocol.authorized["acme.atlassian.net"], true)
    }

    func testAvatarFromAnotherHostGetsNoCredentials() async throws {
        JiraStubProtocol.responses["/avatar/48.png"] = (200, "PNG")
        _ = try await client().avatar(at: URL(string: "https://avatars.example/avatar/48.png")!)
        XCTAssertEqual(JiraStubProtocol.authorized["avatars.example"], false)
    }
}
