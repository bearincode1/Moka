import Foundation
import os

/// Persists runs: `<directory>/runs/<run-id>/run.json` plus `outputs/`, `prompts/` and `approvals/` in the run folder.
@MainActor
public final class WorkflowStore {
    private let directory: URL
    private let fm = FileManager.default
    private let log = Logger(subsystem: "Moka", category: "WorkflowStore")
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

    private var runsURL: URL { directory.appendingPathComponent("runs") }
    private func folder(_ id: UUID) -> URL { runsURL.appendingPathComponent(id.uuidString) }
    private func runFile(_ id: UUID) -> URL { folder(id).appendingPathComponent("run.json") }

    /// Safe file name for an execution key or artifact: `/` becomes `--`, `[` and `]` become `_`, plus `.md`.
    public nonisolated static func fileName(for key: String) -> String {
        key.replacingOccurrences(of: "/", with: "--")
            .replacingOccurrences(of: "[", with: "_")
            .replacingOccurrences(of: "]", with: "_") + ".md"
    }

    /// All readable runs, newest first. An unreadable `run.json` is moved to `run.json.bak-<ts>` and skipped.
    public func loadAll() -> [WorkflowRun] {
        guard let entries = try? fm.contentsOfDirectory(atPath: runsURL.path) else { return [] }
        var runs: [WorkflowRun] = []
        for name in entries {
            guard let id = UUID(uuidString: name) else { continue }
            let file = runFile(id)
            guard fm.fileExists(atPath: file.path) else { continue }
            do {
                runs.append(try decoder.decode(WorkflowRun.self, from: Data(contentsOf: file)))
            } catch {
                let stamp = Int(Date().timeIntervalSince1970)
                let dir = file.deletingLastPathComponent()
                var bak = dir.appendingPathComponent("run.json.bak-\(stamp)")
                var n = 1
                while fm.fileExists(atPath: bak.path) {
                    bak = dir.appendingPathComponent("run.json.bak-\(stamp)-\(n)")
                    n += 1
                }
                do { try fm.moveItem(at: file, to: bak) } catch {
                    log.error("Could not back up unreadable run.json: \(error.localizedDescription)")
                }
                log.error("run.json unreadable (\(error.localizedDescription)); moved to \(bak.lastPathComponent)")
            }
        }
        return runs.sorted { $0.createdAt > $1.createdAt }
    }

    public func save(_ r: WorkflowRun) throws {
        try fm.createDirectory(at: folder(r.id), withIntermediateDirectories: true)
        try encoder.encode(r).write(to: runFile(r.id), options: .atomic)
    }

    public func delete(_ id: UUID) throws {
        let f = folder(id)
        if fm.fileExists(atPath: f.path) { try fm.removeItem(at: f) }
    }

    public func writeOutput(_ s: String, run: UUID, key: String) throws {
        try write(s, to: file("outputs", run: run, name: Self.fileName(for: key)))
    }

    public func output(run: UUID, key: String) -> String? {
        read(file("outputs", run: run, name: Self.fileName(for: key)))
    }

    /// A step that ran as a command: what the command printed (its last lines), kept next to the digest it handed on.
    /// Nil removes it.
    public func writeFullOutput(_ s: String?, run: UUID, key: String) throws {
        let url = file("full-outputs", run: run, name: Self.fileName(for: key))
        if let s { try write(s, to: url) } else if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    public func fullOutput(run: UUID, key: String) -> String? {
        read(file("full-outputs", run: run, name: Self.fileName(for: key)))
    }

    public func writePrompt(_ s: String, run: UUID, key: String) throws {
        try write(s, to: file("prompts", run: run, name: Self.fileName(for: key)))
    }

    public func prompt(run: UUID, key: String) -> String? {
        read(file("prompts", run: run, name: Self.fileName(for: key)))
    }

    @discardableResult
    public func writeRevision(_ s: String, run: UUID, artifact: String, revision: Int) throws -> URL {
        let url = revisionURL(run: run, artifact: artifact, revision: revision)
        try write(s, to: url)
        return url
    }

    public func revision(run: UUID, artifact: String, revision: Int) -> String? {
        read(revisionURL(run: run, artifact: artifact, revision: revision))
    }

    private func revisionURL(run: UUID, artifact: String, revision: Int) -> URL {
        let stem = String(Self.fileName(for: artifact).dropLast(3))
        return file("approvals", run: run, name: "\(stem)-r\(revision).md")
    }

    private func file(_ sub: String, run: UUID, name: String) -> URL {
        folder(run).appendingPathComponent(sub).appendingPathComponent(name)
    }

    private func write(_ s: String, to url: URL) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(s.utf8).write(to: url, options: .atomic)
    }

    private func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }
}
