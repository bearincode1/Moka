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
        try loadIfNeeded()
        task.title = cleanTitle
        cached?.append(task)
        try save()
        return task
    }

    public func update(_ task: TaskRecord) async throws -> TaskRecord {
        let cleanTitle = task.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { throw TaskProviderError.invalidTitle }
        try loadIfNeeded()
        guard let index = cached?.firstIndex(where: { $0.id == task.id }) else { throw TaskProviderError.notFound }
        var updated = task
        updated.title = cleanTitle
        updated.updatedAt = Date()
        cached?[index] = updated
        try save()
        return updated
    }

    public func delete(_ task: TaskRecord) async throws {
        try loadIfNeeded()
        guard cached?.contains(where: { $0.id == task.id }) == true else { throw TaskProviderError.notFound }
        cached?.removeAll { $0.id == task.id }
        try save()
    }

    public func move(_ task: TaskRecord, to status: TaskStatus) async throws -> TaskRecord {
        var changed = task
        changed.status = status
        return try await update(changed)
    }

    public func setLinkedSession(_ sessionID: UUID?, for taskID: UUID) throws -> TaskRecord {
        try loadIfNeeded()
        guard let index = cached?.firstIndex(where: { $0.id == taskID }) else { throw TaskProviderError.notFound }
        cached?[index].linkedSessionID = sessionID
        cached?[index].updatedAt = Date()
        try save()
        return cached![index]
    }

    /// Moves the task with `key` as `milestone` says; false when there is no such task or it stays where it is.
    public func advance(key: String, _ milestone: TaskMilestone) throws -> Bool {
        try loadIfNeeded()
        guard let index = cached?.firstIndex(where: { $0.key == key }),
              let next = cached.flatMap({ milestone.status(after: $0[index].status) }) else { return false }
        cached?[index].status = next
        cached?[index].updatedAt = Date()
        try save()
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

    private func save() throws {
        let parent = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(cached ?? []).write(to: fileURL, options: .atomic)
        } catch {
            throw TaskProviderError.unavailable("Could not save local tasks: \(error.localizedDescription)")
        }
    }

    private func sorted(_ tasks: [TaskRecord]) -> [TaskRecord] {
        tasks.sorted { $0.createdAt < $1.createdAt }
    }
}
