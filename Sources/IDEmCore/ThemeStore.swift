import Foundation
import OSLog

/// Reads and writes user themes (`<id>.json`) in a directory and publishes them to a `ThemeRegistry`.
public final class ThemeStore: @unchecked Sendable {
    public let directory: URL
    private let registry: ThemeRegistry
    private let log = Logger(subsystem: "IDEm", category: "themes")
    private let lock = NSLock()

    public init(directory: URL, registry: ThemeRegistry) {
        self.directory = directory
        self.registry = registry
    }

    /// `~/Library/Application Support/IDEm/themes`.
    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("IDEm", isDirectory: true).appendingPathComponent("themes", isDirectory: true)
    }

    /// Re-reads every `*.json` in the directory. Unreadable files are logged and skipped; the registry is invalidated afterwards.
    public func reload() {
        let themes = lock.withLock { readAll() }
        registry.userThemes = themes   // invalidates (and notifies observers)
    }

    private func readAll() -> [Theme] {
        let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var themes: [Theme] = [], seen = Set<String>()
        for f in files {
            do {
                var t = try JSONDecoder().decode(Theme.self, from: Data(contentsOf: f))
                guard !t.id.isEmpty, seen.insert(t.id).inserted else { throw CocoaError(.fileReadCorruptFile) }
                t.source = f.lastPathComponent
                themes.append(t)
            } catch {
                log.error("Skipping unreadable theme \(f.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
        return themes
    }

    private func fileURL(_ id: String) -> URL { directory.appendingPathComponent("\(id).json") }

    public func save(_ t: Theme) throws {
        try lock.withLock {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            var copy = t; copy.source = nil
            try enc.encode(copy).write(to: fileURL(t.id), options: .atomic)
        }
        reload()
    }

    public func delete(id: String) throws {
        try lock.withLock {
            let u = fileURL(id)
            if FileManager.default.fileExists(atPath: u.path) { try FileManager.default.removeItem(at: u) }
        }
        reload()
    }

    /// A copy of `t` under a new name; the id is the slugged name, with `-2`, `-3`… on collision (built-in ids included).
    public func duplicate(_ t: Theme, name: String) throws -> Theme {
        let slug = Self.slug(name)
        let taken = Set(registry.all.map(\.id))
        var id = slug, n = 2
        while taken.contains(id) || FileManager.default.fileExists(atPath: fileURL(id).path) { id = "\(slug)-\(n)"; n += 1 }
        var copy = t
        copy.id = id; copy.name = name; copy.source = nil
        try save(copy)
        return copy
    }

    static func slug(_ name: String) -> String {
        var out = "", pendingDash = false
        for ch in name.lowercased() {
            if ch.isASCII, ch.isLetter || ch.isNumber {
                if pendingDash, !out.isEmpty { out.append("-") }
                pendingDash = false
                out.append(ch)
            } else { pendingDash = true }
        }
        return out.isEmpty ? "theme" : out
    }
}
