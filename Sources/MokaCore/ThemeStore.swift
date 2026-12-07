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

    /// Ids are file names for new themes, so only plain slug characters are allowed (no separators, no leading dot).
    static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && !id.hasPrefix(".") && id.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" || $0 == ".")
        }
    }

    /// id -> the file it was actually loaded from (guarded by `lock`).
    private var files: [String: URL] = [:]

    private func readAll() -> [Theme] {
        let urls = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "json" && !$0.lastPathComponent.hasPrefix(".") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var themes: [Theme] = [], found: [String: URL] = [:]
        for f in urls {
            do {
                // The file name is the identity (slugged, so a hand-dropped "Catppuccin Mocha.json" loads as `catppuccin-mocha`).
                let id = Self.slug(f.deletingPathExtension().lastPathComponent)
                guard found[id] == nil else {
                    log.error("Skipping \(f.lastPathComponent, privacy: .public): id \(id, privacy: .public) is already used by another file")
                    continue
                }
                var t = try JSONDecoder().decode(Theme.self, from: Data(contentsOf: f))
                t.id = id   // the id inside the JSON is ignored
                if let bg = t.editor["background"].flatMap(ThemeColor.parse), (Contrast.luminance(bg) < 0.5) != t.isDark {
                    log.warning("Theme \(id, privacy: .public): isDark=\(t.isDark) disagrees with its editor background")
                }
                themes.append(t)
                found[id] = f
            } catch {
                log.error("Skipping unreadable theme \(f.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
        files = found
        return themes
    }

    /// The file for `id`: the one it was loaded from, else `<id>.json`. Only files directly inside the themes directory qualify.
    private func targetURL(_ id: String) throws -> URL {
        guard Self.isValidID(id) else { throw CocoaError(.fileWriteInvalidFileName) }
        let url = files[id] ?? directory.appendingPathComponent("\(id).json")
        guard url.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        return url
    }

    /// The file a user theme was loaded from (nil for built-ins).
    public func fileURL(for id: String) -> URL? { lock.withLock { files[id] } }

    public func save(_ t: Theme) throws {
        try lock.withLock {
            let url = try targetURL(t.id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(t).write(to: url, options: .atomic)
        }
        reload()
    }

    /// Converts the VS Code theme file at `url` and saves it as `<slug>.json`; the result carries the import report.
    @discardableResult
    public func importVSCode(url: URL) throws -> ImportResult {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        let data = try h.read(upToCount: VSCodeThemeImport.maxBytes + 1) ?? Data()
        let result = try VSCodeThemeImport.parse(data: data, fileName: url.lastPathComponent)
        try save(result.theme)
        return result
    }

    public func delete(id: String) throws {
        try lock.withLock {
            let u = try targetURL(id)
            if FileManager.default.fileExists(atPath: u.path) { try FileManager.default.removeItem(at: u) }
        }
        reload()
    }

    /// Marks a theme made by `duplicate`; the rest of `source` is the id it was copied from.
    public static let duplicatePrefix = "duplicate:"

    /// A copy of `t` under a new name; the id is the slugged name, with `-2`, `-3`… on collision (built-in ids included).
    /// The copy's `source` is `duplicate:<original id>`.
    public func duplicate(_ t: Theme, name: String) throws -> Theme {
        try saveNew(t, name: name, source: Self.duplicatePrefix + t.id)
    }

    /// Saves `t` as a new user theme named `name` under a fresh id (never replaces an existing theme or shadows a built-in).
    public func saveNew(_ t: Theme, name: String, source: String?) throws -> Theme {
        let slug = Self.slug(name)
        let taken = Set(registry.all.map(\.id))
        var id = slug, n = 2
        while taken.contains(id) || lock.withLock({ files[id] != nil }) || FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(id).json").path) { id = "\(slug)-\(n)"; n += 1 }
        var copy = t
        copy.id = id; copy.name = name; copy.source = source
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
