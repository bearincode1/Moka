import Foundation
import os

/// Persists review runs per project: `<directory>/reviews.json`, keyed by `provider|number`.
public final class ReviewStore: @unchecked Sendable {
    private let directory: URL
    private let fm = FileManager.default
    private let lock = NSLock()
    private let log = Logger(subsystem: "IDEm", category: "ReviewStore")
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

    public init(directory: URL) { self.directory = directory }

    private var fileURL: URL { directory.appendingPathComponent("reviews.json") }

    public func load() -> [String: StoredReview] {
        lock.lock(); defer { lock.unlock() }
        return loadUnlocked()
    }

    public func review(key: String) -> StoredReview? {
        load()[key]
    }

    public func save(_ review: StoredReview) throws {
        lock.lock(); defer { lock.unlock() }
        var all = loadUnlocked()
        all[review.key] = review
        try writeUnlocked(all)
    }

    /// Applies `mutate` to a stored review and writes it back. No-op when the key is unknown.
    public func update(key: String, _ mutate: (inout StoredReview) -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        var all = loadUnlocked()
        guard var review = all[key] else { return }
        mutate(&review)
        all[key] = review
        try writeUnlocked(all)
    }

    /// Removes every review whose key starts with `prefix`.
    public func remove(keysWithPrefix prefix: String) throws {
        lock.lock(); defer { lock.unlock() }
        var all = loadUnlocked()
        let before = all.count
        all = all.filter { !$0.key.hasPrefix(prefix) }
        guard all.count != before else { return }
        try writeUnlocked(all)
    }

    private func loadUnlocked() -> [String: StoredReview] {
        guard fm.fileExists(atPath: fileURL.path) else { return [:] }
        do {
            return try decoder.decode([String: StoredReview].self, from: Data(contentsOf: fileURL))
        } catch {
            let stamp = Int(Date().timeIntervalSince1970)
            var bak = directory.appendingPathComponent("reviews.json.bak-\(stamp)")
            var n = 1
            while fm.fileExists(atPath: bak.path) {
                bak = directory.appendingPathComponent("reviews.json.bak-\(stamp)-\(n)")
                n += 1
            }
            do { try fm.moveItem(at: fileURL, to: bak) } catch {
                log.error("Could not back up unreadable reviews.json: \(error.localizedDescription)")
            }
            log.error("reviews.json unreadable (\(error.localizedDescription)); moved to \(bak.lastPathComponent)")
            return [:]
        }
    }

    private func writeUnlocked(_ all: [String: StoredReview]) throws {
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try encoder.encode(all).write(to: fileURL, options: .atomic)
    }
}
