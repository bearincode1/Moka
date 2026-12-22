import Foundation
import MokaGit

/// Git operations used by the Commit / Git tool windows. Errors carry git's stderr.
public struct GitOperations: Sendable {
    public let root: String
    public init(root: String) { self.root = root }

    // MARK: plumbing

    /// How long a command that found the index locked waits before each new try (seconds, about 3 s in all).
    public static let defaultLockRetryDelays: [Double] = [0.2, 0.4, 0.8, 1.6]
    nonisolated(unsafe) static var lockRetryDelays = defaultLockRetryDelays

    /// Whether git failed only because another git process holds the index (`index.lock`): an agent's or an editor's
    /// `git status` in the same worktree holds it for a moment.
    static func isIndexLockBusy(_ r: GitResult) -> Bool {
        r.stderr.contains("index.lock") && r.stderr.contains("File exists")
    }

    @discardableResult
    func git(_ args: [String], stdin: String? = nil) async throws -> String {
        var r = try await GitRunner.run(args, cwd: root, stdin: stdin)
        for delay in Self.lockRetryDelays where !r.succeeded && Self.isIndexLockBusy(r) {
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            r = try await GitRunner.run(args, cwd: root, stdin: stdin)
        }
        guard r.succeeded else {
            let msg = r.stderr.isEmpty ? r.stdout : r.stderr
            throw GitError.commandFailed(command: "git " + (args.first ?? ""), message: msg)
        }
        return r.stdout
    }

    func relative(_ path: String) -> String {
        if path.hasPrefix(root + "/") { return String(path.dropFirst(root.count + 1)) }
        return path
    }

    // MARK: status / staging

    /// `renames: false` reports a rename as a delete plus an add (the form `git diff --cached --no-renames` uses).
    public func status(renames: Bool = true) async throws -> [StatusEntry] {
        GitParsers.parseStatusZ(try await git(["status", "--porcelain=v1", "-z", "-uall"] + (renames ? [] : ["--no-renames"])))
    }

    public func stage(_ paths: [String]) async throws {
        guard !paths.isEmpty else { return }
        try await git(["add", "-A", "--"] + paths.map(relative))
    }

    public func unstage(_ paths: [String]) async throws {
        guard !paths.isEmpty else { return }
        if await hasHead() {
            try await git(["reset", "-q", "HEAD", "--"] + paths.map(relative))
        } else {
            try await git(["rm", "-r", "-q", "--cached", "--"] + paths.map(relative))
        }
    }

    public func stageAll() async throws { try await git(["add", "-A"]) }

    /// Reverts tracked files to HEAD; untracked files go to the Trash; newly added files are just unstaged.
    public func discard(_ paths: [String]) async throws {
        let rels = paths.map(relative)
        let entries = try await status()
        var tracked: [String] = [], untracked: [String] = [], added: [String] = []
        for rel in rels {
            guard let e = entries.first(where: { $0.path == rel }) else { tracked.append(rel); continue }
            if e.isUntracked { untracked.append(rel) }
            else if e.index == "A" { added.append(rel) }
            else { tracked.append(rel) }
        }
        for rel in untracked {
            var out: NSURL?
            try FileManager.default.trashItem(at: URL(fileURLWithPath: root + "/" + rel), resultingItemURL: &out)
        }
        if !added.isEmpty { try await unstage(added) }
        if !tracked.isEmpty { try await git(["restore", "--staged", "--worktree", "--source=HEAD", "--"] + tracked) }
    }

    func hasHead() async -> Bool {
        (try? await GitRunner.run(["rev-parse", "--verify", "-q", "HEAD"], cwd: root))?.succeeded ?? false
    }

    // MARK: commit / remote

    public func commit(message: String, amend: Bool = false, signoff: Bool = false) async throws {
        var args = ["commit"]
        if amend { args.append("--amend") }
        if signoff { args.append("--signoff") }
        if amend && message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { args.append("--no-edit") }
        else { args += ["-F", "-"] }
        try await git(args, stdin: message)
    }

    public func lastCommitMessage() async -> String? {
        try? await git(["log", "-1", "--format=%B"]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func currentBranch() async -> String? {
        guard let s = try? await git(["symbolic-ref", "--short", "-q", "HEAD"]) else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    public func currentBranchUpstream() async -> String? {
        guard let s = try? await git(["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"]) else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// (ahead, behind) relative to upstream, nil without upstream.
    public func aheadBehind() async -> (ahead: Int, behind: Int)? {
        guard await currentBranchUpstream() != nil,
              let s = try? await git(["rev-list", "--left-right", "--count", "HEAD...@{u}"]) else { return nil }
        let p = s.split(whereSeparator: { $0 == "\t" || $0 == " " || $0 == "\n" }).compactMap { Int($0) }
        return p.count == 2 ? (p[0], p[1]) : nil
    }

    public func push() async throws {
        if await currentBranchUpstream() != nil {
            try await git(["push"])
        } else {
            let remotes = try await git(["remote"]).split(separator: "\n").map(String.init)
            guard let remote = remotes.contains("origin") ? "origin" : remotes.first else {
                throw GitError.commandFailed(command: "git push", message: "No remote repository is configured.")
            }
            guard let branch = await currentBranch() else {
                throw GitError.commandFailed(command: "git push", message: "HEAD is detached; nothing to push.")
            }
            try await git(["push", "--set-upstream", remote, branch])
        }
    }

    public func pull(rebase: Bool = false) async throws { try await git(["pull", rebase ? "--rebase" : "--no-rebase"]) }
    public func fetch() async throws { try await git(["fetch", "--all", "--prune"]) }

    // MARK: branches

    public func branches() async throws -> [BranchInfo] {
        let fmt = ["%(refname)", "%(HEAD)", "%(upstream:short)", "%(objectname:short)"].joined(separator: "%1f")
        let out = try await git(["for-each-ref", "--format=" + fmt, "refs/heads", "refs/remotes"])
        var result: [BranchInfo] = []
        for line in out.split(separator: "\n") {
            let f = line.components(separatedBy: "\u{1f}")
            guard f.count >= 4 else { continue }
            let ref = f[0]
            if ref.hasPrefix("refs/heads/") {
                result.append(BranchInfo(name: String(ref.dropFirst(11)), isRemote: false, isCurrent: f[1] == "*",
                                         upstream: f[2].isEmpty ? nil : f[2], sha: f[3]))
            } else if ref.hasPrefix("refs/remotes/") {
                let n = String(ref.dropFirst(13))
                if n.hasSuffix("/HEAD") { continue }
                result.append(BranchInfo(name: n, isRemote: true, isCurrent: false, upstream: nil, sha: f[3]))
            }
        }
        return result
    }

    /// Runs an arbitrary git command in the root; throws `GitError.commandFailed` on a non-zero exit.
    @discardableResult
    public func run(_ args: [String]) async throws -> String { try await git(args) }

    public func refExists(_ ref: String) async -> Bool {
        (try? await GitRunner.run(["show-ref", "--verify", "-q", ref], cwd: root))?.succeeded ?? false
    }

    public func checkout(branch: String) async throws {
        if await !refExists("refs/heads/" + branch), await refExists("refs/remotes/" + branch) {
            try await git(["checkout", "--track", branch])
        } else {
            try await git(["checkout", branch])
        }
    }

    public func createBranch(name: String, from: String? = nil, checkout: Bool = true) async throws {
        if checkout {
            try await git(["checkout", "-b", name] + (from.map { [$0] } ?? []))
        } else {
            try await git(["branch", name] + (from.map { [$0] } ?? []))
        }
    }

    public func deleteBranch(name: String, force: Bool = false) async throws {
        try await git(["branch", force ? "-D" : "-d", name])
    }

    public func merge(branch: String) async throws { try await git(["merge", branch]) }

    // MARK: stash

    public func stash(message: String? = nil) async throws {
        var args = ["stash", "push", "--include-untracked"]
        if let m = message, !m.isEmpty { args += ["-m", m] }
        try await git(args)
    }
    public func stashPop() async throws { try await git(["stash", "pop"]) }
    public func stashCount() async -> Int {
        ((try? await git(["stash", "list"])) ?? "").split(separator: "\n").count
    }

    // MARK: history

    /// `ref` may be a branch, "--all" or a range such as "a..b". nil means HEAD.
    public func log(limit: Int = 300, path: String? = nil, skip: Int = 0, ref: String? = nil) async throws -> [CommitInfo] {
        guard await hasHead() else { return [] }
        var args = ["log", "--date-order", "--decorate=short", "--format=" + GitParsers.logFormat, "-n", String(limit)]
        if skip > 0 { args += ["--skip=\(skip)"] }
        args.append(ref ?? "HEAD")
        args.append("--")
        if let path { args.append(relative(path)) }
        return GitParsers.parseLog(try await git(args))
    }

    public func show(commit: String) async throws -> [ChangedFile] {
        let parents = try await git(["rev-list", "--parents", "-n", "1", commit])
            .split(separator: " ").dropFirst().map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        var args = ["diff-tree", "--no-commit-id", "--name-status", "-z", "-r", "-M"]
        if let p = parents.first { args += [p, commit] } else { args += ["--root", commit] }
        return GitParsers.parseNameStatusZ(try await git(args))
    }

    /// Whether `sha` is in `ref`'s history.
    public func isAncestor(_ sha: String, of ref: String = "HEAD") async -> Bool {
        (try? await GitRunner.run(["merge-base", "--is-ancestor", sha, ref], cwd: root))?.succeeded ?? false
    }

    public func parent(of commit: String) async -> String? {
        let out = (try? await git(["rev-list", "--parents", "-n", "1", commit])) ?? ""
        let parts = out.split(whereSeparator: { $0 == " " || $0 == "\n" })
        return parts.count > 1 ? String(parts[1]) : nil
    }

    /// File content at a ref ("HEAD", a sha, or "" / ":" for the index). Nil when absent there.
    public func fileAt(ref: String, path: String) async -> String? {
        let spec = (ref.isEmpty || ref == ":" ? ":" : ref + ":") + relative(path)
        guard let r = try? await GitRunner.run(["show", spec], cwd: root), r.succeeded else { return nil }
        return r.stdout
    }

    /// `fileAt` for a comparison: empty when there is no such file at `ref` (or no commit yet), nil when Git failed to
    /// read it. Taking a failure for an empty file would show the whole file as added or deleted.
    public func versionAt(ref: String, path: String) async -> String? {
        if let text = await fileAt(ref: ref, path: path) { return text }
        let inIndex = ref.isEmpty || ref == ":"
        if !inIndex {
            guard let commit = try? await GitRunner.run(["rev-parse", "-q", "--verify", ref + "^{commit}"], cwd: root) else { return nil }
            if commit.exitCode == 1 { return "" }
        }
        let list = inIndex ? ["ls-files", "--stage"] : ["ls-tree", ref]
        guard let r = try? await GitRunner.run(["--literal-pathspecs"] + list + ["--", relative(path)], cwd: root), r.succeeded else { return nil }
        return r.stdout.isEmpty ? "" : nil
    }

    public func diff(path: String, staged: Bool) async throws -> String {
        try await git(["diff"] + (staged ? ["--cached"] : []) + ["--", relative(path)])
    }

    /// With `contents`, blames that text (the editor buffer) instead of the file on disk; its new lines come back
    /// uncommitted.
    public func blame(path: String, contents: String? = nil) async throws -> [BlameLine] {
        // git rejects a path HEAD lacks only after it started; asking first spares a process and the stdin write.
        if contents != nil {
            let inHead = (try? await GitRunner.run(["cat-file", "-e", "HEAD:" + relative(path)], cwd: root))?.succeeded ?? false
            guard inHead else { throw GitError.commandFailed(command: "git blame", message: "\(relative(path)) is not in HEAD") }
        }
        let args = ["blame", "--porcelain"] + (contents == nil ? [] : ["--contents", "-"]) + ["--", relative(path)]
        return GitParsers.parseBlamePorcelain(try await git(args, stdin: contents))
    }

    public func appendToGitignore(_ rel: String) throws {
        let url = URL(fileURLWithPath: root + "/.gitignore")
        var text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
        text += "/" + rel + "\n"
        try text.write(to: url, atomically: true, encoding: .utf8)
    }
}

@MainActor public final class BlameController {
    public static func blame(path: String, contents: String? = nil) async throws -> [BlameLine] {
        let dir = (path as NSString).deletingLastPathComponent
        let top = try await GitRunner.run(["rev-parse", "--show-toplevel"], cwd: dir)
        guard top.succeeded else { throw GitError.notARepository(dir) }
        let root = top.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedRoot = (root as NSString).resolvingSymlinksInPath
        let resolvedPath = (path as NSString).resolvingSymlinksInPath
        let p = resolvedPath.hasPrefix(resolvedRoot + "/") ? String(resolvedPath.dropFirst(resolvedRoot.count + 1)) : path
        return try await GitOperations(root: root).blame(path: p, contents: contents)
    }
}
