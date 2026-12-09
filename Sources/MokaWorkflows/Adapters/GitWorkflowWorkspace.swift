import Foundation
import MokaAgents
import MokaCore

public enum GitWorkflowWorkspaceError: Error, LocalizedError {
    case projectRoot(String)
    public var errorDescription: String? {
        switch self {
        case .projectRoot(let p):
            return "Refusing to change the permissions of the project checkout, a folder holding it or the home folder (\(p))."
        }
    }
}

/// `WorkflowGit` over git in the project checkout and the run's worktree.
@MainActor
public final class GitWorkflowWorkspace: WorkflowGit {
    private let projectRoot: String
    private let excluding: (String) -> CopiedFileSet

    /// `excluding`: for a worktree, the credential files Moka copied into it; they are not listed as changes.
    public init(projectRoot: String, excluding: @escaping (String) -> CopiedFileSet = { _ in .none }) {
        self.projectRoot = projectRoot
        self.excluding = excluding
    }

    public func headCommit() async throws -> String {
        try await Shell.output("git", ["rev-parse", "HEAD"], cwd: projectRoot).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether `git status --porcelain` lists anything (untracked files included).
    public func isDirty() async -> Bool {
        guard let out = try? await Shell.output("git", ["status", "--porcelain"], cwd: projectRoot) else { return false }
        return !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// `chmod -R a-w` / `chmod -R u+w`. Never the project checkout, a folder holding it, or the user's home.
    public func setWritable(_ path: String, _ writable: Bool) async throws {
        guard !Self.refusesPermissions(of: path, projectRoot: projectRoot, home: NSHomeDirectory()) else {
            throw GitWorkflowWorkspaceError.projectRoot(path)
        }
        _ = try await Shell.output("chmod", ["-R", writable ? "u+w" : "a-w", path])
    }

    /// Whether `path` is the project checkout, one of its ancestors (whose permissions would reach the checkout) or
    /// the user's home folder.
    static func refusesPermissions(of path: String, projectRoot: String, home: String) -> Bool {
        let target = canonicalPath(path)
        let root = canonicalPath(projectRoot)
        if target == root || target == canonicalPath(home) { return true }
        return root.hasPrefix(target == "/" ? "/" : target + "/")
    }

    public func changedFiles(base: String, worktree: String) async -> [WorkflowChangedFile] {
        let hidden = excluding(worktree)
        var files: [WorkflowChangedFile] = []
        var status: [String: String] = [:]
        if let out = try? await Shell.output("git", ["diff", "--name-status", "--no-renames", "-z", base], cwd: worktree) {
            let parts = out.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
            var i = 0
            while i + 1 < parts.count { status[parts[i + 1]] = String(parts[i].prefix(1)); i += 2 }
        }
        if let out = try? await Shell.output("git", ["diff", "--numstat", "--no-renames", "-z", base], cwd: worktree) {
            for entry in out.split(separator: "\0", omittingEmptySubsequences: true) {
                let cols = entry.split(separator: "\t", maxSplits: 2).map(String.init)
                guard cols.count == 3, !hidden.contains(cols[2]) else { continue }
                files.append(WorkflowChangedFile(status: status[cols[2]] ?? "M", path: cols[2],
                                                 additions: Int(cols[0]) ?? 0, deletions: Int(cols[1]) ?? 0))
            }
        }
        if let out = try? await Shell.output("git", ["ls-files", "--others", "--exclude-standard", "-z"], cwd: worktree) {
            for path in out.split(separator: "\0", omittingEmptySubsequences: true).map(String.init) where !hidden.contains(path) {
                let text = (try? String(contentsOfFile: (worktree as NSString).appendingPathComponent(path), encoding: .utf8)) ?? ""
                let lines = text.isEmpty ? 0 : text.components(separatedBy: "\n").count - (text.hasSuffix("\n") ? 1 : 0)
                files.append(WorkflowChangedFile(status: "A", path: path, additions: lines, deletions: 0))
            }
        }
        return files.sorted { $0.path < $1.path }
    }

    public func fileVersions(base: String, worktree: String, path: String) async -> (old: String, new: String) {
        let old = (try? await Shell.run("git", ["show", "\(base):\(path)"], cwd: worktree)).flatMap { $0.succeeded ? $0.stdout : nil } ?? ""
        let new = (try? String(contentsOfFile: (worktree as NSString).appendingPathComponent(path), encoding: .utf8)) ?? ""
        return (old, new)
    }
}
