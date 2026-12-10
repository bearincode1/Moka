import Foundation

public struct JiraIssue: Decodable, Sendable {
    public struct Field: Decodable, Sendable {
        public struct Named: Decodable, Sendable { public var name: String?; public var id: String? }
        public var summary: String?
        public var description: JSONValue?
        public var status: Named?
        public var assignee: JiraUser?
    }
    public var key: String
    public var fields: Field
}

public struct JiraUser: Decodable, Sendable, Hashable {
    public var accountId: String?
    public var displayName: String?
    /// Avatar URLs by size, e.g. "48x48".
    public var avatarUrls: [String: String]?

    /// The largest avatar Jira offers up to 48 px, which stays sharp on a Retina card.
    public var avatarURL: URL? {
        guard let urls = avatarUrls else { return nil }
        for size in ["48x48", "32x32", "24x24", "16x16"] { if let value = urls[size], let url = URL(string: value) { return url } }
        return nil
    }
}

public struct JiraBoard: Decodable, Identifiable, Sendable, Hashable {
    public var id: Int
    public var name: String
    public var type: String
}

public struct JiraSprint: Decodable, Identifiable, Sendable, Hashable {
    public var id: Int
    public var name: String
    public var state: String
}

public enum JSONValue: Decodable, Sendable {
    case string(String)
    case object([String: JSONValue])
    case array([JSONValue])
    case number(Double)
    case bool(Bool)
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([String: JSONValue].self) { self = .object(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else { self = .null }
    }

    public var plainText: String {
        switch self {
        case .string(let value): return value
        // An Atlassian Document Format node: its text, else its children. Its type, attrs and marks are not text.
        case .object(let values): return values["text"]?.plainText ?? values["content"]?.plainText ?? ""
        case .array(let values): return values.map(\.plainText).filter { !$0.isEmpty }.joined(separator: "\n")
        default: return ""
        }
    }
}

public actor JiraClient {
    public struct Transition: Decodable, Sendable {
        public struct Destination: Decodable, Sendable { public var id: String?; public var name: String? }
        public var id: String
        public var name: String
        public var to: Destination?
    }
    private struct SearchResult: Decodable { var issues: [JiraIssue]; var nextPageToken: String?; var isLast: Bool? }
    private struct TransitionResult: Decodable { var transitions: [Transition] }
    private struct Page<T: Decodable>: Decodable { var values: [T]; var startAt: Int?; var maxResults: Int?; var total: Int?; var isLast: Bool? }

    static let notFoundMessage = "The Jira project or issue could not be found. Check the project key in Settings."

    private let configuration: JiraConfiguration
    private let token: String
    private let session: URLSession

    public init(configuration: JiraConfiguration, token: String, session: URLSession = .shared) {
        self.configuration = configuration
        self.token = token
        self.session = session
    }

    public func checkConnection() async throws {
        _ = try await request(path: "/rest/api/3/myself", query: [])
    }

    /// The account the API token belongs to.
    public func myself() async throws -> JiraUser {
        try decode(JiraUser.self, from: try await request(path: "/rest/api/3/myself", query: []))
    }

    /// An avatar's image bytes. The credentials go only to the Jira site itself, never to another host (Atlassian's
    /// avatar service and Gravatar serve pictures without them).
    public func avatar(at url: URL) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 15)
        if url.host?.lowercased() == configuration.siteURL.host?.lowercased() {
            request = try makeRequest(path: url.path, query: URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            request.setValue("image/*", forHTTPHeaderField: "Accept")
        }
        return try await send(request)
    }

    public func boards(projectKey: String) async throws -> [JiraBoard] {
        var all: [JiraBoard] = []
        var startAt = 0
        while true {
            let query = [URLQueryItem(name: "projectKeyOrId", value: projectKey),
                         URLQueryItem(name: "type", value: "scrum"),
                         URLQueryItem(name: "startAt", value: String(startAt)),
                         URLQueryItem(name: "maxResults", value: "50")]
            let data = try await request(path: "/rest/agile/1.0/board", query: query)
            let page = try decode(Page<JiraBoard>.self, from: data)
            let scrumBoards = page.values.filter { $0.type.lowercased() == "scrum" }
            all.append(contentsOf: scrumBoards)
            if page.isLast == true || page.values.isEmpty { break }
            let nextStart = (page.startAt ?? startAt) + page.values.count
            guard nextStart > startAt else { throw TaskProviderError.unavailable("Jira board pagination did not advance.") }
            startAt = nextStart
            if let total = page.total, startAt >= total { break }
        }
        return all
    }

    public func activeSprints(boardID: Int) async throws -> [JiraSprint] {
        var all: [JiraSprint] = []
        var startAt = 0
        while true {
            let query = [URLQueryItem(name: "state", value: "active"),
                         URLQueryItem(name: "startAt", value: String(startAt)),
                         URLQueryItem(name: "maxResults", value: "50")]
            let data = try await request(path: "/rest/agile/1.0/board/\(boardID)/sprint", query: query)
            let page = try decode(Page<JiraSprint>.self, from: data)
            all.append(contentsOf: page.values.filter { $0.state.lowercased() == "active" })
            if page.isLast == true || page.values.isEmpty { break }
            let nextStart = (page.startAt ?? startAt) + page.values.count
            guard nextStart > startAt else { throw TaskProviderError.unavailable("Jira sprint pagination did not advance.") }
            startAt = nextStart
            if let total = page.total, startAt >= total { break }
        }
        return all
    }

    public func issues(projectKey: String, sprintIDs: [Int]) async throws -> [JiraIssue] {
        let sprintIDs = Array(Set(sprintIDs)).sorted()
        guard !sprintIDs.isEmpty else { return [] }
        let sprintList = sprintIDs.map(String.init).joined(separator: ", ")
        let jql = "project = \(projectKey) AND sprint in (\(sprintList)) ORDER BY updated DESC"
        var all: [JiraIssue] = []
        var tokenPage: String?
        repeat {
            var query: [URLQueryItem] = [
                URLQueryItem(name: "jql", value: jql),
                URLQueryItem(name: "maxResults", value: "100"),
                URLQueryItem(name: "fields", value: "summary,description,status,assignee"),
            ]
            if let tokenPage { query.append(URLQueryItem(name: "nextPageToken", value: tokenPage)) }
            let data = try await request(path: "/rest/api/3/search/jql", query: query)
            let page = try decode(SearchResult.self, from: data)
            all.append(contentsOf: page.issues)
            tokenPage = page.isLast == true ? nil : page.nextPageToken
        } while tokenPage != nil
        return all
    }

    /// One issue by key, with its summary, description and status; nil when Jira has no such issue (or hides it).
    public func issue(key: String) async throws -> JiraIssue? {
        let request = try makeRequest(path: "/rest/api/3/issue/\(escaped(key))",
                                      query: [URLQueryItem(name: "fields", value: "summary,description,status")])
        do {
            return try decode(JiraIssue.self, from: try await send(request))
        } catch TaskProviderError.unavailable(let message) where message == Self.notFoundMessage {
            return nil
        }
    }

    public func transitions(issueKey: String) async throws -> [Transition] {
        let data = try await request(path: "/rest/api/3/issue/\(escaped(issueKey))/transitions", query: [])
        return try decode(TransitionResult.self, from: data).transitions
    }

    public func performTransition(issueKey: String, transitionID: String) async throws {
        var urlRequest = try makeRequest(path: "/rest/api/3/issue/\(escaped(issueKey))/transitions", query: [])
        urlRequest.httpMethod = "POST"
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: ["transition": ["id": transitionID]])
        _ = try await send(urlRequest)
    }

    private func request(path: String, query: [URLQueryItem]) async throws -> Data {
        try await send(makeRequest(path: path, query: query))
    }

    private func makeRequest(path: String, query: [URLQueryItem]) throws -> URLRequest {
        var components = URLComponents(url: configuration.siteURL, resolvingAgainstBaseURL: false)!
        components.path = path
        components.queryItems = query.isEmpty ? nil : query
        guard let url = components.url else { throw TaskProviderError.unavailable("The Jira request URL is invalid.") }
        var request = URLRequest(url: url, timeoutInterval: 25)
        let credentials = Data("\(configuration.accountEmail):\(token)".utf8).base64EncodedString()
        request.setValue("Basic \(credentials)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    private func send(_ request: URLRequest) async throws -> Data {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw TaskProviderError.unavailable("Jira returned an invalid response.") }
            if http.statusCode == 429 { throw TaskProviderError.unavailable("Jira rate limited the request. Wait a moment and retry.") }
            guard (200..<300).contains(http.statusCode) else {
                let message: String
                switch http.statusCode {
                case 401: message = "Jira rejected the account email or API token. Check Settings."
                case 403: message = "This Jira account does not have permission to access that project or issue."
                case 404: message = Self.notFoundMessage
                default: message = "Jira request failed with HTTP \(http.statusCode)."
                }
                throw TaskProviderError.unavailable(message)
            }
            return data
        } catch let error as TaskProviderError { throw error }
        catch { throw TaskProviderError.unavailable("Could not reach Jira: \(error.localizedDescription)") }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw TaskProviderError.unavailable("Jira returned an unexpected response.") }
    }

    private func escaped(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? value
    }
}
