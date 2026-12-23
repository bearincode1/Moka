import Foundation
import os

/// Persists session records (`sessions.json`) and per-session transcripts (`<id>/transcript.jsonl`).
public final class SessionStore {
    private let directory: URL
    private let fm = FileManager.default
    private let lock = NSLock()
    private var transcriptHandles: [UUID: FileHandle] = [:]
    private let log = Logger(subsystem: "Moka", category: "SessionStore")

    public init(directory: URL) { self.directory = directory }

    deinit {
        for handle in transcriptHandles.values { try? handle.close() }
    }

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
        var data = line
        data.append(0x0A)
        for attempt in 0...1 {
            do {
                try transcriptHandle(session).write(contentsOf: data)
                return
            } catch {
                try? transcriptHandles.removeValue(forKey: session)?.close()
                if attempt == 1 { log.error("Failed to append transcript: \(error.localizedDescription)") }
            }
        }
    }

    private func transcriptHandle(_ id: UUID) throws -> FileHandle {
        if let handle = transcriptHandles[id] { return handle }
        let url = transcriptURL(id)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o666)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        transcriptHandles[id] = handle
        return handle
    }

    public func closeTranscript(session: UUID) {
        lock.lock(); defer { lock.unlock() }
        try? transcriptHandles.removeValue(forKey: session)?.close()
    }

    public func transcript(session: UUID) -> [Data] {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: transcriptURL(session)) else { return [] }
        return data.split(separator: 0x0A, omittingEmptySubsequences: true).map { Data($0) }
    }

    func transcriptEvents(session: UUID) -> [TranscriptEvent] {
        lock.lock()
        let data = try? Data(contentsOf: transcriptURL(session))
        lock.unlock()
        return data.map(TranscriptEvent.events(in:)) ?? []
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

    /// Where the files of a session's last turns are stored, a folder a turn (`TurnUndo`).
    func undoFolder(_ id: UUID) -> URL { transcriptURL(id).deletingLastPathComponent().appendingPathComponent("undo") }

    func undo(_ id: UUID) -> SavedUndo {
        guard let data = try? Data(contentsOf: undoFolder(id).appendingPathComponent("undo.json")) else { return SavedUndo() }
        return (try? JSONDecoder().decode(SavedUndo.self, from: data)) ?? SavedUndo()
    }

    /// Saves which turns can be undone and removes the files of the others.
    func saveUndo(_ undo: SavedUndo, _ id: UUID) {
        let folder = undoFolder(id), kept = Set([undo.last, undo.running].compactMap { $0?.id.uuidString })
        guard !kept.isEmpty else { try? fm.removeItem(at: folder); return }
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(undo).write(to: folder.appendingPathComponent("undo.json"), options: .atomic)
        } catch { log.error("Failed to save undo.json: \(error.localizedDescription)") }
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where UUID(uuidString: name) != nil && !kept.contains(name) {
            try? fm.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    public func delete(session: UUID) {
        lock.lock(); defer { lock.unlock() }
        try? transcriptHandles.removeValue(forKey: session)?.close()
        let u = directory.appendingPathComponent(session.uuidString)
        guard fm.fileExists(atPath: u.path) else { return }
        do { try fm.removeItem(at: u) } catch { log.error("Failed to delete session data: \(error.localizedDescription)") }
    }
}
