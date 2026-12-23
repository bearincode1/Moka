import Foundation
import MokaAgents
import MokaCore
import MokaGit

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
        if let out = try? await Shell.output("git", ["diff", "--name-status", "--no-ext-diff", "-M", "-z", base], cwd: worktree) {
            var fields = out.split(separator: "\0").map(String.init).makeIterator()
            while let code = fields.next(), var path = fields.next() {
                if code.hasPrefix("R") || code.hasPrefix("C"), let new = fields.next() { path = new }
                status[path] = String(code.prefix(1))
            }
        }
        if let out = try? await Shell.output("git", ["diff", "--numstat", "--no-ext-diff", "-M", "-z", base], cwd: worktree) {
            for file in GitPatch.fileCounts(out) where !hidden.contains(file.path) {
                files.append(WorkflowChangedFile(status: file.oldPath != nil ? "R" : status[file.path] ?? "M", path: file.path, oldPath: file.oldPath,
                                                 additions: file.added ?? 0, deletions: file.removed ?? 0, isBinary: file.isBinary))
            }
        }
        if let out = try? await Shell.output("git", ["ls-files", "--others", "--exclude-standard", "-z"], cwd: worktree) {
            for path in out.split(separator: "\0", omittingEmptySubsequences: true).map(String.init) where !hidden.contains(path) {
                let text = Self.text(at: (worktree as NSString).appendingPathComponent(path))
                let binary = UncomparedFile.reason(old: "", new: text) == .binary
                files.append(WorkflowChangedFile(status: "A", path: path, additions: binary ? 0 : DiffText(text).lines.count, deletions: 0,
                                                 isBinary: binary))
            }
        }
        return files.sorted { $0.path < $1.path }
    }

    /// The tree Git would commit, written through a copy of the index: the worktree's own stays as it is.
    public func fingerprint(worktree: String) async -> String? {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("moka-index-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: dir) }
        guard (try? fm.createDirectory(at: dir, withIntermediateDirectories: true)) != nil,
              let out = try? await Shell.output("git", ["rev-parse", "--path-format=absolute", "--git-path", "index", "--git-path", "objects"],
                                                cwd: worktree) else { return nil }
        let paths = out.split(separator: "\n").map(String.init)
        guard paths.count == 2 else { return nil }
        let index = dir.appendingPathComponent("index").path
        let objects = dir.appendingPathComponent("objects").path
        try? fm.copyItem(atPath: paths[0], toPath: index)
        try? fm.createDirectory(atPath: objects, withIntermediateDirectories: true)
        // New blobs go to the temporary folder too, so the repository does not fill up with them.
        let env = ["GIT_INDEX_FILE=\(index)", "GIT_OBJECT_DIRECTORY=\(objects)", "GIT_ALTERNATE_OBJECT_DIRECTORIES=\(paths[1])", "git"]
        guard let added = try? await Shell.run("env", env + ["add", "-A"], cwd: worktree), added.succeeded,
              let tree = try? await Shell.run("env", env + ["write-tree"], cwd: worktree), tree.succeeded else { return nil }
        return tree.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func fileVersions(base: String, worktree: String, path: String) async -> (old: String, new: String) {
        let old = (try? await Shell.run("git", ["show", "\(base):\(path)"], cwd: worktree)).flatMap { $0.succeeded ? $0.stdout : nil } ?? ""
        return (old, Self.text(at: (worktree as NSString).appendingPathComponent(path)))
    }

    /// What Git would compare: a link is the path it points to, and other encodings and binary files are still content,
    /// not an empty file.
    private static func text(at path: String) -> String {
        if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path) { return target }
        return FileManager.default.contents(atPath: path).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}
