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

/// An image attached to a task: the file's name and its bytes, stored with the record in the local store.
public struct TaskImage: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var filename: String
    public var data: Data

    public init(id: UUID = UUID(), filename: String, data: Data) {
        self.id = id
        self.filename = filename
        self.data = data
    }

    /// The most image bytes one task may carry. The board loads every task with the store, so the total stays bounded.
    public static let budgetBytes = 5 * 1024 * 1024

    /// The bytes `images` add up to.
    public static func totalBytes(_ images: [TaskImage]) -> Int { images.reduce(0) { $0 + $1.data.count } }

    /// Throws when `images` do not fit a task's budget.
    public static func validate(_ images: [TaskImage]) throws {
        guard totalBytes(images) <= budgetBytes else { throw TaskProviderError.imagesTooLarge }
    }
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
    /// The assignee's stable id in the task's source (a Jira account id); nil for local tasks, where the name is the id.
    public var assigneeID: String?
    /// Where the assignee's picture lives (a Jira avatar); the board loads it through its provider.
    public var assigneeAvatarURL: URL?
    public var sprint: String?
    public var priority: TaskPriority?
    public var linkedSessionID: UUID?
    public var images: [TaskImage]

    public init(id: UUID = UUID(), key: String? = nil, title: String, description: String = "",
                status: TaskStatus = .todo, source: TaskSource = .local, sourceURL: URL? = nil,
                sourceStatusID: String? = nil, sourceStatusName: String? = nil, statusMappingMissing: Bool = false,
                createdAt: Date = Date(), updatedAt: Date = Date(), linkedSessionID: UUID? = nil,
                images: [TaskImage] = []) {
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
        self.images = images
    }

    private enum CodingKeys: String, CodingKey {
        case id, key, title, description, status, source, sourceURL, sourceStatusID, sourceStatusName
        case statusMappingMissing, createdAt, updatedAt, assignee, assigneeID, assigneeAvatarURL, sprint, priority, linkedSessionID, images
    }

    /// Records saved before images existed decode with none.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        key = try container.decode(String.self, forKey: .key)
        title = try container.decode(String.self, forKey: .title)
        description = try container.decode(String.self, forKey: .description)
        status = try container.decode(TaskStatus.self, forKey: .status)
        source = try container.decode(TaskSource.self, forKey: .source)
        sourceURL = try container.decodeIfPresent(URL.self, forKey: .sourceURL)
        sourceStatusID = try container.decodeIfPresent(String.self, forKey: .sourceStatusID)
        sourceStatusName = try container.decodeIfPresent(String.self, forKey: .sourceStatusName)
        statusMappingMissing = try container.decode(Bool.self, forKey: .statusMappingMissing)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        assignee = try container.decodeIfPresent(String.self, forKey: .assignee)
        assigneeID = try container.decodeIfPresent(String.self, forKey: .assigneeID)
        assigneeAvatarURL = try container.decodeIfPresent(URL.self, forKey: .assigneeAvatarURL)
        sprint = try container.decodeIfPresent(String.self, forKey: .sprint)
        priority = try container.decodeIfPresent(TaskPriority.self, forKey: .priority)
        linkedSessionID = try container.decodeIfPresent(UUID.self, forKey: .linkedSessionID)
        images = try container.decodeIfPresent([TaskImage].self, forKey: .images) ?? []
    }

    /// Who the board's people filter files this task under: the assignee's id, else their name; nil when unassigned.
    public var assigneeKey: String? {
        if let assigneeID, !assigneeID.isEmpty { return assigneeID }
        guard let name = assignee?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        return name
    }

    public var origin: TaskOrigin {
        TaskOrigin(source: source, key: key, url: sourceURL, title: title)
    }
}

public enum TaskProviderError: LocalizedError, Sendable {
    case invalidTitle
    case notFound
    case unavailable(String)
    case imagesTooLarge

    public var errorDescription: String? {
        switch self {
        case .invalidTitle: return "A task title is required."
        case .notFound: return "This task is no longer available."
        case .unavailable(let message): return message
        case .imagesTooLarge: return "A task holds up to \(TaskImage.budgetBytes / 1_048_576) MB of images."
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
    /// The `assigneeKey` of the person signed in to this source, when the source knows it.
    var currentUserKey: String? { get }
    /// Assignee pictures loaded so far, by `assigneeAvatarURL`.
    var avatars: [URL: Data] { get }
}

public extension TaskProvider {
    var currentUserKey: String? { nil }
    var avatars: [URL: Data] { [:] }

    func availableMoves(for task: TaskRecord) async throws -> [TaskStatus] {
        TaskStatus.allCases.filter { $0 != task.status }
    }
}
