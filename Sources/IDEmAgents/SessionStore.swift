import Foundation

/// Persists session records (`sessions.json`) and per-session transcripts (`<id>/transcript.jsonl`).
public final class SessionStore {
    private let directory: URL
    private let fm = FileManager.default
    private let lock = NSLock()

    public init(directory: URL) { self.directory = directory }

    private var sessionsURL: URL { directory.appendingPathComponent("sessions.json") }
    private func transcriptURL(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString).appendingPathComponent("transcript.jsonl")
    }

    public func load() -> [AgentSessionRecord] {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: sessionsURL) else { return [] }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([AgentSessionRecord].self, from: data)) ?? []
    }

    public func save(_ records: [AgentSessionRecord]) {
        lock.lock(); defer { lock.unlock() }
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(records) else { return }
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: sessionsURL, options: .atomic)
    }

    public func appendTranscript(_ line: Data, session: UUID) {
        lock.lock(); defer { lock.unlock() }
        let url = transcriptURL(session)
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        defer { try? h.close() }
        _ = try? h.seekToEnd()
        var d = line
        d.append(0x0A)
        try? h.write(contentsOf: d)
    }

    public func transcript(session: UUID) -> [Data] {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: transcriptURL(session)) else { return [] }
        return data.split(separator: 0x0A, omittingEmptySubsequences: true).map { Data($0) }
    }

    public func delete(session: UUID) {
        lock.lock(); defer { lock.unlock() }
        try? fm.removeItem(at: directory.appendingPathComponent(session.uuidString))
    }
}
