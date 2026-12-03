import Foundation

@MainActor
public final class JiraTaskProvider: TaskProvider {
    public let source: TaskSource = .jira
    public let displayName = "Jira"
    private let configuration: JiraConfiguration
    private let client: JiraClient
    private let boardID: Int
    private var cache: [TaskRecord] = []

    public init(configuration: JiraConfiguration, token: String, boardID: Int) {
        self.configuration = configuration
        self.boardID = boardID
        client = JiraClient(configuration: configuration, token: token)
    }

    public func listTasks() async throws -> [TaskRecord] { cache }

    public func refresh() async throws -> [TaskRecord] {
        let sprints = try await client.activeSprints(boardID: boardID)
        let issues = try await client.issues(projectKey: configuration.projectKey, sprintIDs: sprints.map(\.id))
        cache = issues.map(makeTask)
        return cache
    }

    public func create(title: String, description: String) async throws -> TaskRecord {
        throw TaskProviderError.unavailable("Creating Jira issues from IDEm is not supported yet.")
    }

    public func update(_ task: TaskRecord) async throws -> TaskRecord {
        throw TaskProviderError.unavailable("Editing Jira issue fields from IDEm is not supported yet.")
    }

    public func delete(_ task: TaskRecord) async throws {
        throw TaskProviderError.unavailable("Deleting Jira issues from IDEm is not supported.")
    }

    public func move(_ task: TaskRecord, to status: TaskStatus) async throws -> TaskRecord {
        let transitions = try await client.transitions(issueKey: task.key)
        guard let transition = transitions.first(where: { mappedStatus(id: $0.to?.id, name: $0.to?.name) == status }) else {
            throw TaskProviderError.unavailable("Jira does not offer a transition from \(task.sourceStatusName ?? "the current status") to \(status.title).")
        }
        try await client.performTransition(issueKey: task.key, transitionID: transition.id)
        let tasks = try await refresh()
        guard let updated = tasks.first(where: { $0.key == task.key }) else { throw TaskProviderError.notFound }
        return updated
    }

    public func availableMoves(for task: TaskRecord) async throws -> [TaskStatus] {
        let transitions = try await client.transitions(issueKey: task.key)
        return Array(Set(transitions.compactMap { transition in
            guard let target = mappedStatus(id: transition.to?.id, name: transition.to?.name), target != task.status else { return nil }
            return target
        })).sorted { TaskStatus.allCases.firstIndex(of: $0)! < TaskStatus.allCases.firstIndex(of: $1)! }
    }

    public func checkConnection() async throws { try await client.checkConnection() }

    private func makeTask(_ issue: JiraIssue) -> TaskRecord {
        let statusID = issue.fields.status?.id
        let mapped = mappedStatus(id: statusID, name: issue.fields.status?.name)
        let base = configuration.siteURL.appendingPathComponent("browse").appendingPathComponent(issue.key)
        return TaskRecord(id: stableID(issue.key), key: issue.key, title: issue.fields.summary ?? issue.key,
                          description: issue.fields.description?.plainText ?? "", status: mapped ?? .todo,
                          source: .jira, sourceURL: base, sourceStatusID: statusID,
                          sourceStatusName: issue.fields.status?.name, statusMappingMissing: mapped == nil)
    }

    private func mappedStatus(id: String?, name: String?) -> TaskStatus? {
        if let id, let mapped = configuration.statusMapping[id.lowercased()] { return mapped }
        if let name, let mapped = configuration.statusMapping[name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] { return mapped }
        return nil
    }

    private func stableID(_ value: String) -> UUID {
        var first: UInt64 = 14_695_981_039_346_656_037
        var second: UInt64 = 10_995_116_282_11
        for byte in value.utf8 {
            first = (first ^ UInt64(byte)) &* 1_099_511_628_211
            second = (second ^ UInt64(byte &+ 17)) &* 1_099_511_628_211
        }
        let hex = String(format: "%016llx%016llx", first, second)
        let formatted = "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))-\(hex.dropFirst(16).prefix(4))-\(hex.suffix(12))"
        return UUID(uuidString: formatted) ?? UUID()
    }
}
