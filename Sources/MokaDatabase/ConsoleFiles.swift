import Foundation

/// A persistent query console (DataGrip-style): a `.sql` file per console, grouped by connection,
/// remembering the schema it runs against.
public struct ConsoleFile: Hashable, Sendable {
    public var connectionID: UUID
    public var name: String
    public var url: URL
    public var database: String?
    public var modified: Date

    public init(connectionID: UUID, name: String, url: URL, database: String?, modified: Date) {
        self.connectionID = connectionID; self.name = name; self.url = url; self.database = database; self.modified = modified
    }
}

/// Stores consoles under `<dir>/<connection-id>/<name>.sql` with a small `consoles.json` index (schema per console).
public final class ConsoleFileStore: @unchecked Sendable {
    public let directory: URL
    private let lock = NSLock()

    public init(directory: URL) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func folder(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString, isDirectory: true) }
    private func indexURL(_ id: UUID) -> URL { folder(id).appendingPathComponent("consoles.json") }

    private func index(_ id: UUID) -> [String: String] {
        guard let d = try? Data(contentsOf: indexURL(id)), let m = try? JSONDecoder().decode([String: String].self, from: d) else { return [:] }
        return m
    }
    private func writeIndex(_ m: [String: String], _ id: UUID) {
        try? FileManager.default.createDirectory(at: folder(id), withIntermediateDirectories: true)
        try? JSONEncoder().encode(m).write(to: indexURL(id), options: .atomic)
    }

    /// Consoles of a connection, most recently modified first.
    public func list(connection id: UUID) -> [ConsoleFile] {
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: folder(id), includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let idx = index(id)
        return files.filter { $0.pathExtension == "sql" }.map { u in
            let name = u.deletingPathExtension().lastPathComponent
            let date = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return ConsoleFile(connectionID: id, name: name, url: u, database: idx[name].flatMap { $0.isEmpty ? nil : $0 }, modified: date)
        }.sorted { $0.modified > $1.modified }
    }

    /// Consoles of several connections, each list most recently modified first.
    public func allConsoles(connections: [UUID]) -> [UUID: [ConsoleFile]] {
        var out: [UUID: [ConsoleFile]] = [:]
        for id in connections { let l = list(connection: id); if !l.isEmpty { out[id] = l } }
        return out
    }

    /// Case-insensitive match on the console name or its SQL text; an empty query matches everything.
    public func matches(_ c: ConsoleFile, query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        if q.isEmpty { return true }
        return c.name.localizedCaseInsensitiveContains(q) || read(c).localizedCaseInsensitiveContains(q)
    }

    /// Whether the console's file is still on disk (it may have been renamed or deleted outside the app).
    public func exists(_ c: ConsoleFile) -> Bool { FileManager.default.fileExists(atPath: c.url.path) }

    public func console(connection id: UUID, name: String) -> ConsoleFile? { list(connection: id).first { $0.name == name } }

    /// Next free name: "console", "console_1", "console_2"… (DataGrip naming).
    public static func nextName(existing: Set<String>, base: String = "console") -> String {
        if !existing.contains(base) { return base }
        var i = 1
        while existing.contains("\(base)_\(i)") { i += 1 }
        return "\(base)_\(i)"
    }

    @discardableResult
    public func create(connection id: UUID, database: String?, sql: String = "") -> ConsoleFile {
        let names = Set(list(connection: id).map(\.name))
        let name = Self.nextName(existing: names)
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.createDirectory(at: folder(id), withIntermediateDirectories: true)
        let url = folder(id).appendingPathComponent(name + ".sql")
        try? sql.write(to: url, atomically: true, encoding: .utf8)
        var idx = index(id); idx[name] = database ?? ""; writeIndex(idx, id)
        return ConsoleFile(connectionID: id, name: name, url: url, database: database, modified: Date())
    }

    public func read(_ c: ConsoleFile) -> String { (try? String(contentsOf: c.url, encoding: .utf8)) ?? "" }

    public func save(_ c: ConsoleFile, sql: String, database: String?) {
        lock.lock(); defer { lock.unlock() }
        try? sql.write(to: c.url, atomically: true, encoding: .utf8)
        var idx = index(c.connectionID)
        if idx[c.name] != (database ?? "") { idx[c.name] = database ?? ""; writeIndex(idx, c.connectionID) }
    }

    /// Renames a console; returns the updated file or nil if the name is taken/invalid.
    public func rename(_ c: ConsoleFile, to newName: String) -> ConsoleFile? {
        let clean = newName.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "/", with: "-")
        guard !clean.isEmpty, clean != c.name, console(connection: c.connectionID, name: clean) == nil else { return nil }
        lock.lock(); defer { lock.unlock() }
        let dest = folder(c.connectionID).appendingPathComponent(clean + ".sql")
        guard (try? FileManager.default.moveItem(at: c.url, to: dest)) != nil else { return nil }
        var idx = index(c.connectionID); idx[clean] = idx.removeValue(forKey: c.name); writeIndex(idx, c.connectionID)
        var r = c; r.name = clean; r.url = dest
        return r
    }

    public func delete(_ c: ConsoleFile) {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.removeItem(at: c.url)
        var idx = index(c.connectionID); idx[c.name] = nil; writeIndex(idx, c.connectionID)
    }
}

extension ConnectionStore {
    /// Consoles live next to the connections file: `<store>-consoles/` (or `consoles/` for the global store).
    public var consoleFiles: ConsoleFileStore {
        let base = fileURL.deletingPathExtension().lastPathComponent
        let dir = fileURL.deletingLastPathComponent().appendingPathComponent(base == "databases" ? "consoles" : base.replacingOccurrences(of: "-databases", with: "") + "-consoles", isDirectory: true)
        return ConsoleFileStore(directory: dir)
    }
}
