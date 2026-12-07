import Foundation
import os

/// Persists session records (`sessions.json`) and per-session transcripts (`<id>/transcript.jsonl`).
public final class SessionStore {
    private let directory: URL
    private let fm = FileManager.default
    private let lock = NSLock()
    private let log = Logger(subsystem: "Moka", category: "SessionStore")

    public init(directory: URL) { self.directory = directory }

    private var sessionsURL: URL { directory.appendingPathComponent("sessions.json") }
    private func transcriptURL(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString).appendingPathComponent("transcript.jsonl")
    }

    public func load() -> [AgentSessionRecord] {
        lock.lock(); defer { lock.unlock() }
        guard fm.fileExists(atPath: sessionsURL.path) else { return [] }
        do {
            let data = try Data(contentsOf: sessionsURL)
            return try JSONDecoder().decode([AgentSessionRecord].self, from: data)
        } catch {
            let stamp = Int(Date().timeIntervalSince1970)
            var bak = directory.appendingPathComponent("sessions.json.bak-\(stamp)")
            var n = 1
            while fm.fileExists(atPath: bak.path) { bak = directory.appendingPathComponent("sessions.json.bak-\(stamp)-\(n)"); n += 1 }
            do { try fm.moveItem(at: sessionsURL, to: bak) } catch {
                log.error("Could not back up unreadable sessions.json: \(error.localizedDescription)")
            }
            log.error("sessions.json unreadable (\(error.localizedDescription)); moved to \(bak.lastPathComponent)")
            return []
        }
    }

    public func save(_ records: [AgentSessionRecord]) {
        lock.lock(); defer { lock.unlock() }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try enc.encode(records)
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: sessionsURL, options: .atomic)
        } catch {
            log.error("Failed to save sessions.json: \(error.localizedDescription)")
        }
    }

    public func appendTranscript(_ line: Data, session: UUID) {
        lock.lock(); defer { lock.unlock() }
        let url = transcriptURL(session)
        do {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
            let h = try FileHandle(forWritingTo: url)
            defer { try? h.close() }
            try h.seekToEnd()
            var d = line
            d.append(0x0A)
            try h.write(contentsOf: d)
        } catch {
            log.error("Failed to append transcript: \(error.localizedDescription)")
        }
    }

    public func transcript(session: UUID) -> [Data] {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: transcriptURL(session)) else { return [] }
        return data.split(separator: 0x0A, omittingEmptySubsequences: true).map { Data($0) }
    }

    private func reviewURL(_ id: UUID) -> URL {
        transcriptURL(id).deletingLastPathComponent().appendingPathComponent("review.json")
    }

    func review(_ id: UUID) -> FileReview {
        guard let data = try? Data(contentsOf: reviewURL(id)) else { return FileReview() }
        return (try? JSONDecoder().decode(FileReview.self, from: data)) ?? FileReview()
    }

    func saveReview(_ review: FileReview, _ id: UUID) throws {
        let url = reviewURL(id)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // review.json holds verbatim source of the developer's repo: owner-only, from the moment the file exists.
        let tmp = url.deletingLastPathComponent().appendingPathComponent("review.json.tmp")
        guard fm.createFile(atPath: tmp.path, contents: try JSONEncoder().encode(review), attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        if rename(tmp.path, url.path) != 0 { try? fm.removeItem(at: tmp); throw CocoaError(.fileWriteUnknown) }
    }

    func deleteReview(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        try? fm.removeItem(at: reviewURL(id))
    }

    public func delete(session: UUID) {
        lock.lock(); defer { lock.unlock() }
        let u = directory.appendingPathComponent(session.uuidString)
        guard fm.fileExists(atPath: u.path) else { return }
        do { try fm.removeItem(at: u) } catch { log.error("Failed to delete session data: \(error.localizedDescription)") }
    }
}
