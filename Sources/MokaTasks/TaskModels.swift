import Foundation

public enum TaskStatus: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case todo
    case inProgress
    case review
    case done

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .todo: return "Beans"
        case .inProgress: return "Brewing"
        case .review: return "Tasting"
        case .done: return "Served"
        }
    }
}

/// Something that happened to a task's agent work, which moves a local task along the board.
public enum TaskMilestone: Sendable {
    /// A session or workflow run started.
    case started
    /// A run completed, or a merge request was opened.
    case readyForReview
    case merged

    /// Where a task in `current` goes; nil leaves it where it is.
    public func status(after current: TaskStatus) -> TaskStatus? {
        switch self {
        case .started: return current == .inProgress ? nil : .inProgress
        case .readyForReview: return current == .todo || current == .inProgress ? .review : nil
        case .merged: return current == .done ? nil : .done
        }
    }
}

public enum TaskSource: String, Codable, Hashable, Sendable {
    case local
    case jira
}

public struct TaskOrigin: Codable, Hashable, Sendable {
    public var source: TaskSource
    public var key: String
    public var url: URL?
    public var title: String

    public init(source: TaskSource, key: String, url: URL? = nil, title: String) {
        self.source = source
        self.key = key
        self.url = url
        self.title = title
    }
}

public enum TaskPriority: String, Codable, CaseIterable, Sendable {
    case low = "Low"
    case medium = "Medium"
    case high = "High"
}

public struct TaskRecord: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var key: String
    public var title: String
    public var description: String
    public var status: TaskStatus
    public var source: TaskSource
    public var sourceURL: URL?
    public var sourceStatusID: String?
    public var sourceStatusName: String?
    public var statusMappingMissing: Bool
    public var createdAt: Date
    public var updatedAt: Date
    public var assignee: String?
    public var sprint: String?
    public var priority: TaskPriority?
    public var linkedSessionID: UUID?

    public init(id: UUID = UUID(), key: String? = nil, title: String, description: String = "",
                status: TaskStatus = .todo, source: TaskSource = .local, sourceURL: URL? = nil,
                sourceStatusID: String? = nil, sourceStatusName: String? = nil, statusMappingMissing: Bool = false,
                createdAt: Date = Date(), updatedAt: Date = Date(), linkedSessionID: UUID? = nil) {
        self.id = id
        self.key = key ?? String(id.uuidString.prefix(8))
        self.title = title
        self.description = description
        self.status = status
        self.source = source
        self.sourceURL = sourceURL
        self.sourceStatusID = sourceStatusID
        self.sourceStatusName = sourceStatusName
        self.statusMappingMissing = statusMappingMissing
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.linkedSessionID = linkedSessionID
    }

    public var origin: TaskOrigin {
        TaskOrigin(source: source, key: key, url: sourceURL, title: title)
    }
}

public enum TaskProviderError: LocalizedError, Sendable {
    case invalidTitle
    case notFound
    case unavailable(String)

    public var errorDescription: String? {
        switch self {
        case .invalidTitle: return "A task title is required."
        case .notFound: return "This task is no longer available."
        case .unavailable(let message): return message
        }
    }
}

@MainActor
public protocol TaskProvider: AnyObject {
    var source: TaskSource { get }
    var displayName: String { get }
    func listTasks() async throws -> [TaskRecord]
    func create(title: String, description: String) async throws -> TaskRecord
    func update(_ task: TaskRecord) async throws -> TaskRecord
    func delete(_ task: TaskRecord) async throws
    func move(_ task: TaskRecord, to status: TaskStatus) async throws -> TaskRecord
    func availableMoves(for task: TaskRecord) async throws -> [TaskStatus]
    func refresh() async throws -> [TaskRecord]
}

public extension TaskProvider {
    func availableMoves(for task: TaskRecord) async throws -> [TaskStatus] {
        TaskStatus.allCases.filter { $0 != task.status }
    }
}
