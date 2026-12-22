import Foundation

/// A project in the recent-projects list. A project is a folder (usually a git repo's main checkout).
public struct ProjectRecord: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var rootPath: String
    public var lastOpened: Date
    public init(id: UUID = UUID(), name: String, rootPath: String, lastOpened: Date = Date()) {
        self.id = id; self.name = name; self.rootPath = rootPath; self.lastOpened = lastOpened
    }
}

/// What a single worktree (or the plain project folder) remembers.
public struct WorktreeState: Codable, Equatable, Sendable {
    public var openFiles: [String] = []          // absolute paths, tab order
    public var activeFile: String? = nil
    public var cursorOffsets: [String: Int] = [:] // path -> utf16 offset
    public var expandedFolders: [String] = []
    public var terminalCount: Int = 1
    /// How the editor was divided; nil in states saved before splits were kept.
    public var editorPanes: PaneTabs? = nil
    public init() {}
}

/// Window/layout state per project, plus each worktree's state.
public struct ProjectState: Codable, Equatable, Sendable {
    public var activeWorktreePath: String? = nil
    public var worktrees: [String: WorktreeState] = [:]
    public var structureExpanded: Bool?
    public var sidebarWidth: Double = 260
    public var terminalHeight: Double = 220
    /// The bottom dock's height for each tool the user has resized it for, by tool name.
    public var bottomHeights: [String: Double]? = nil
    public var terminalVisible: Bool = false
    public var windowFrame: String? = nil
    public init() {}

    public func state(for worktreePath: String) -> WorktreeState { worktrees[worktreePath] ?? WorktreeState() }
}

/// Persists recents, global settings and per-project state under Application Support.
public final class ProjectStore: @unchecked Sendable {
    public static let shared = ProjectStore()

    public let baseURL: URL
    private let lock = NSLock()
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    public init(baseURL: URL? = nil) {
        if let baseURL {
            self.baseURL = baseURL
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            self.baseURL = support.appendingPathComponent("Moka", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: self.baseURL.appendingPathComponent("projects"), withIntermediateDirectories: true)
    }

    // MARK: Recents

    private var recentsURL: URL { baseURL.appendingPathComponent("recent-projects.json") }

    public func recentProjects() -> [ProjectRecord] {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: recentsURL),
              let list = try? decoder.decode([ProjectRecord].self, from: data) else { return [] }
        return list.sorted { $0.lastOpened > $1.lastOpened }
    }

    /// Adds or bumps a project in the recents list and returns its record.
    @discardableResult
    public func touchProject(path: String) -> ProjectRecord {
        let normalized = canonicalPath(path)
        var list = recentProjects()
        lock.lock(); defer { lock.unlock() }
        var record: ProjectRecord
        if let i = list.firstIndex(where: { $0.rootPath == normalized }) {
            list[i].lastOpened = Date()
            record = list[i]
        } else {
            record = ProjectRecord(name: (normalized as NSString).lastPathComponent, rootPath: normalized)
            list.append(record)
        }
        list.sort { $0.lastOpened > $1.lastOpened }
        if list.count > 40 { list = Array(list.prefix(40)) }
        try? encoder.encode(list).write(to: recentsURL, options: .atomic)
        return record
    }

    public func removeProject(id: UUID) {
        var list = recentProjects()
        lock.lock(); defer { lock.unlock() }
        list.removeAll { $0.id == id }
        try? encoder.encode(list).write(to: recentsURL, options: .atomic)
    }

    // MARK: Per-project state

    private func stateURL(for record: ProjectRecord) -> URL {
        baseURL.appendingPathComponent("projects/\(record.id.uuidString).json")
    }

    public func loadState(for record: ProjectRecord) -> ProjectState {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: stateURL(for: record)),
              let s = try? decoder.decode(ProjectState.self, from: data) else { return ProjectState() }
        return s
    }

    public func saveState(_ state: ProjectState, for record: ProjectRecord) {
        lock.lock(); defer { lock.unlock() }
        try? encoder.encode(state).write(to: stateURL(for: record), options: .atomic)
    }

    // MARK: Settings

    private var settingsURL: URL { baseURL.appendingPathComponent("settings.json") }

    public func loadSettings() -> AppSettings {
        guard let data = try? Data(contentsOf: settingsURL),
              let s = try? decoder.decode(AppSettings.self, from: data) else { return AppSettings() }
        return s
    }

    public func saveSettings(_ s: AppSettings) {
        try? encoder.encode(s).write(to: settingsURL, options: .atomic)
    }

    /// Reads `<root>/.moka/project.json` if present.
    public func loadProjectSettings(root: String) -> ProjectSettings {
        let url = URL(fileURLWithPath: root).appendingPathComponent(".moka/project.json")
        guard let data = try? Data(contentsOf: url),
              let s = try? decoder.decode(ProjectSettings.self, from: data) else { return ProjectSettings() }
        return s
    }

    public func saveProjectSettings(_ s: ProjectSettings, root: String) throws {
        let dir = URL(fileURLWithPath: root).appendingPathComponent(".moka", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try encoder.encode(s).write(to: dir.appendingPathComponent("project.json"), options: .atomic)
    }
}

/// Absolute, symlink-resolved path (so /tmp and /private/tmp, or ~/x and /Users/me/x, compare equal).
public func canonicalPath(_ path: String) -> String {
    let expanded = (path as NSString).expandingTildeInPath
    let url = URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath()
    var p = url.path
    if p.count > 1 && p.hasSuffix("/") { p.removeLast() }
    return p
}
