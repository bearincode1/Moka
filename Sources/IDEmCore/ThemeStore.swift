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
    /// A no-op (no invalidation, no notification) when the decoded themes equal the ones the registry already holds.
    /// Otherwise the registry is invalidated, which posts `ThemeRegistry.didChange` on the calling (main) thread.
    public func reload() {
        let themes = lock.withLock { readAll() }
        guard themes != registry.userThemes else { return }
        registry.userThemes = themes   // invalidates (and notifies observers)
    }

    /// Ids double as file names, so only plain slug characters are allowed (no separators, no leading dot).
    static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && !id.hasPrefix(".") && id.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" || $0 == ".")
        }
    }

    private func readAll() -> [Theme] {
        let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var themes: [Theme] = [], seen = Set<String>()
        for f in files {
            do {
                let fileID = f.deletingPathExtension().lastPathComponent
                guard Self.isValidID(fileID), seen.insert(fileID).inserted else { throw CocoaError(.fileReadCorruptFile) }
                var t = try JSONDecoder().decode(Theme.self, from: Data(contentsOf: f))
                t.id = fileID   // the file name is the identity; the id inside the JSON is ignored
                if let bg = t.editor["background"].flatMap(ThemeColor.parse), (Contrast.luminance(bg) < 0.5) != t.isDark {
                    log.warning("Theme \(fileID, privacy: .public): isDark=\(t.isDark) disagrees with its editor background")
                }
                t.source = f.lastPathComponent
                themes.append(t)
            } catch {
                log.error("Skipping unreadable theme \(f.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
        return themes
    }

    private func fileURL(_ id: String) throws -> URL {
        guard Self.isValidID(id) else { throw CocoaError(.fileWriteInvalidFileName) }
        return directory.appendingPathComponent("\(id).json")
    }

    public func save(_ t: Theme) throws {
        let url = try fileURL(t.id)
        try lock.withLock {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            var copy = t; copy.source = nil
            try enc.encode(copy).write(to: url, options: .atomic)
        }
        reload()
    }

    public func delete(id: String) throws {
        let u = try fileURL(id)
        try lock.withLock {
            if FileManager.default.fileExists(atPath: u.path) { try FileManager.default.removeItem(at: u) }
        }
        reload()
    }

    /// A copy of `t` under a new name; the id is the slugged name, with `-2`, `-3`… on collision (built-in ids included).
    public func duplicate(_ t: Theme, name: String) throws -> Theme {
        let slug = Self.slug(name)
        let taken = Set(registry.all.map(\.id))
        var id = slug, n = 2
        while taken.contains(id) || FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(id).json").path) { id = "\(slug)-\(n)"; n += 1 }
        var copy = t
        copy.id = id; copy.name = name; copy.source = nil
        try save(copy)
        return copy
    }

    static func slug(_ name: String) -> String {
        var out = "", pendingDash = false
        for ch in name.folding(options: .diacriticInsensitive, locale: nil).lowercased() {
            if ch.isASCII, ch.isLetter || ch.isNumber {
                if pendingDash, !out.isEmpty { out.append("-") }
                pendingDash = false
                out.append(ch)
            } else { pendingDash = true }
        }
        return out.isEmpty ? "theme" : out
    }
}
