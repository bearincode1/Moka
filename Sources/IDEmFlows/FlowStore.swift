import Foundation
import os

/// Persists flows: `<directory>/flows.json`, specs at `<directory>/<flow-id>/spec-v<N>.md`.
@MainActor
public final class FlowStore {
    private let directory: URL
    private let fm = FileManager.default
    private let log = Logger(subsystem: "IDEm", category: "FlowStore")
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

    private var fileURL: URL { directory.appendingPathComponent("flows.json") }

    public func load() -> [Flow] {
        guard fm.fileExists(atPath: fileURL.path) else { return [] }
        do {
            return try decoder.decode([Flow].self, from: Data(contentsOf: fileURL))
        } catch {
            let stamp = Int(Date().timeIntervalSince1970)
            var bak = directory.appendingPathComponent("flows.json.bak-\(stamp)")
            var n = 1
            while fm.fileExists(atPath: bak.path) {
                bak = directory.appendingPathComponent("flows.json.bak-\(stamp)-\(n)")
                n += 1
            }
            do { try fm.moveItem(at: fileURL, to: bak) } catch {
                log.error("Could not back up unreadable flows.json: \(error.localizedDescription)")
            }
            log.error("flows.json unreadable (\(error.localizedDescription)); moved to \(bak.lastPathComponent)")
            return []
        }
    }

    public func save(_ flow: Flow) throws {
        var all = load()
        if let i = all.firstIndex(where: { $0.id == flow.id }) { all[i] = flow } else { all.append(flow) }
        try write(all)
    }

    public func delete(_ id: UUID) throws {
        try write(load().filter { $0.id != id })
        let folder = directory.appendingPathComponent(id.uuidString)
        if fm.fileExists(atPath: folder.path) { try fm.removeItem(at: folder) }
    }

    public func specURL(flow: UUID, version: Int) -> URL {
        directory.appendingPathComponent(flow.uuidString).appendingPathComponent("spec-v\(version).md")
    }

    @discardableResult
    public func writeSpec(_ text: String, flow: UUID, version: Int) throws -> URL {
        let url = specURL(flow: flow, version: version)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url, options: .atomic)
        return url
    }

    public func spec(flow: UUID, version: Int) -> String? {
        try? String(contentsOf: specURL(flow: flow, version: version), encoding: .utf8)
    }

    private func write(_ all: [Flow]) throws {
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try encoder.encode(all).write(to: fileURL, options: .atomic)
    }
}
