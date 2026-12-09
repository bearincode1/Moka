import Foundation
import MokaCore
import MokaGitUI

/// One file a session changed between the commit it started from and its last commit.
public struct HistoryFile: Codable, Hashable, Sendable {
    public var path: String
    public var oldPath: String?
    /// A, M, D or R (git's name-status letter).
    public var status: String
    public init(path: String, oldPath: String? = nil, status: String) { self.path = path; self.oldPath = oldPath; self.status = status }
}

/// A session's changes stay readable after its worktree and branch are gone: the last commit is kept under a hidden
/// ref so git never prunes it, and files are read from git.
extension SessionManager {
    public static func historyRef(_ id: UUID) -> String { "refs/moka/sessions/\(id.uuidString)" }

    /// Records the session's base and tip and points the history ref at the tip. No-op for in-place sessions and when
    /// no tip can be found.
    public func saveHistory(_ id: UUID) async {
        guard let rec = sessions.first(where: { $0.id == id }), !isInPlace(rec) else { return }
        var tip = await Self.revParse("refs/heads/\(rec.branch)^{commit}", cwd: projectRoot)
        if tip == nil, !rec.worktreeRemoved { tip = await Self.revParse("HEAD", cwd: rec.worktreePath) }
        guard let tip else { return }
        var base = rec.baseCommit
        if base == nil,
           let out = try? await Shell.run("git", ["merge-base", rec.baseBranch, tip], cwd: projectRoot), out.succeeded {
            let t = out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { base = t }
        }
        _ = try? await Shell.run("git", ["update-ref", Self.historyRef(id), tip], cwd: projectRoot)
        setHistory(id, base: base, tip: tip)
    }

    /// True when the session's base and tip commits are recorded.
    public func hasHistory(_ id: UUID) -> Bool {
        guard let r = sessions.first(where: { $0.id == id }) else { return false }
        return r.baseCommit != nil && r.tipCommit != nil
    }

    /// The files changed from base to tip; cached on the record after the first read. nil when the commits are unknown
    /// or no longer readable.
    public func historyFiles(_ id: UUID) async -> [HistoryFile]? {
        guard let r = sessions.first(where: { $0.id == id }) else { return nil }
        if let cached = r.historyFiles { return cached }
        guard let base = r.baseCommit, let tip = r.tipCommit,
              let out = try? await Shell.run("git", ["diff", "--name-status", "-z", "--find-renames", base, tip], cwd: projectRoot),
              out.succeeded else { return nil }
        let files = Self.parseNameStatus(out.stdout)
        cacheHistoryFiles(id, files)
        return files
    }

    /// The file before the session (at base, under `oldPath` when renamed) and after it (at tip); "" for a side where
    /// it does not exist. nil when the commits are unknown or no longer readable.
    public func historyContents(_ id: UUID, path: String, oldPath: String?) async -> (old: String, new: String)? {
        guard let r = sessions.first(where: { $0.id == id }), let base = r.baseCommit, let tip = r.tipCommit,
              await Self.revParse("\(tip)^{commit}", cwd: projectRoot) != nil else { return nil }
        let ops = GitOperations(root: projectRoot)
        let old = await ops.fileAt(ref: base, path: oldPath ?? path) ?? ""
        let new = await ops.fileAt(ref: tip, path: path) ?? ""
        return (old, new)
    }

    /// Removes the history ref (the session record is going away).
    func deleteHistoryRef(_ id: UUID) async {
        _ = try? await Shell.run("git", ["update-ref", "-d", Self.historyRef(id)], cwd: projectRoot)
    }

    static func parseNameStatus(_ out: String) -> [HistoryFile] {
        var fields = out.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var files: [HistoryFile] = []
        while !fields.isEmpty {
            let code = fields.removeFirst()
            guard let letter = code.first else { continue }
            if letter == "R" || letter == "C", fields.count >= 2 {
                let old = fields.removeFirst(), new = fields.removeFirst()
                files.append(HistoryFile(path: new, oldPath: old, status: letter == "R" ? "R" : "A"))
            } else if !fields.isEmpty {
                files.append(HistoryFile(path: fields.removeFirst(), status: String(letter)))
            }
        }
        return files
    }

    private static func revParse(_ spec: String, cwd: String) async -> String? {
        guard let r = try? await Shell.run("git", ["rev-parse", "--verify", "-q", spec], cwd: cwd), r.succeeded else { return nil }
        let t = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}
