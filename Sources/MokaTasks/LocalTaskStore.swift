import Foundation

@MainActor
public final class LocalTaskStore: TaskProvider {
    public let source: TaskSource = .local
    public let displayName = "Local"
    public let fileURL: URL
    private var cached: [TaskRecord]?

    public init(fileURL: URL) { self.fileURL = fileURL }

    public func listTasks() async throws -> [TaskRecord] {
        try loadIfNeeded()
        return sorted(cached ?? [])
    }

    public func refresh() async throws -> [TaskRecord] {
        return try await listTasks()
    }

    public func create(title: String, description: String) async throws -> TaskRecord {
        try insert(TaskRecord(title: title, description: description))
    }

    public func insert(_ record: TaskRecord) throws -> TaskRecord {
        var task = record
        let cleanTitle = task.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { throw TaskProviderError.invalidTitle }
        try TaskImage.validate(task.images)
        try loadIfNeeded()
        task.title = cleanTitle
        var next = cached ?? []
        next.append(task)
        try write(next)
        cached = next
        return task
    }

    public func update(_ task: TaskRecord) async throws -> TaskRecord {
        let cleanTitle = task.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { throw TaskProviderError.invalidTitle }
        try TaskImage.validate(task.images)
        try loadIfNeeded()
        guard let index = cached?.firstIndex(where: { $0.id == task.id }) else { throw TaskProviderError.notFound }
        var updated = task
        updated.title = cleanTitle
        updated.updatedAt = Date()
        var next = cached ?? []
        next[index] = updated
        try write(next)
        cached = next
        return updated
    }

    public func delete(_ task: TaskRecord) async throws {
        try loadIfNeeded()
        guard cached?.contains(where: { $0.id == task.id }) == true else { throw TaskProviderError.notFound }
        // The images are embedded in the record, so they go with it.
        let next = (cached ?? []).filter { $0.id != task.id }
        try write(next)
        cached = next
    }

    public func move(_ task: TaskRecord, to status: TaskStatus) async throws -> TaskRecord {
        var changed = task
        changed.status = status
        return try await update(changed)
    }

    public func setLinkedSession(_ sessionID: UUID?, for taskID: UUID) throws -> TaskRecord {
        try loadIfNeeded()
        guard let index = cached?.firstIndex(where: { $0.id == taskID }) else { throw TaskProviderError.notFound }
        var next = cached ?? []
        next[index].linkedSessionID = sessionID
        next[index].updatedAt = Date()
        try write(next)
        cached = next
        return next[index]
    }

    /// Moves the task with `key` as `milestone` says; false when there is no such task or it stays where it is.
    public func advance(key: String, _ milestone: TaskMilestone) throws -> Bool {
        try loadIfNeeded()
        guard let index = cached?.firstIndex(where: { $0.key == key }),
              let status = cached.flatMap({ milestone.status(after: $0[index].status) }) else { return false }
        var next = cached ?? []
        next[index].status = status
        next[index].updatedAt = Date()
        try write(next)
        cached = next
        return true
    }

    private func loadIfNeeded() throws {
        guard cached == nil else { return }
        guard FileManager.default.fileExists(atPath: fileURL.path) else { cached = []; return }
        do {
            let data = try Data(contentsOf: fileURL)
            cached = try JSONDecoder().decode([TaskRecord].self, from: data)
        } catch {
            throw TaskProviderError.unavailable("Could not read local tasks: \(error.localizedDescription)")
        }
    }

    /// Writes `records` atomically; callers publish them to the cache only once this returns.
    private func write(_ records: [TaskRecord]) throws {
        let parent = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(records).write(to: fileURL, options: .atomic)
        } catch {
            throw TaskProviderError.unavailable("Could not save local tasks: \(error.localizedDescription)")
        }
    }

    private func sorted(_ tasks: [TaskRecord]) -> [TaskRecord] {
        tasks.sorted { $0.createdAt < $1.createdAt }
    }
}
