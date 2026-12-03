import Foundation

public final class GitRepository: @unchecked Sendable {
    public let worktreeRoot: String
    public let commonDir: String
    public let mainWorktreePath: String

    init(worktreeRoot: String, commonDir: String, mainWorktreePath: String) {
        self.worktreeRoot = worktreeRoot; self.commonDir = commonDir; self.mainWorktreePath = mainWorktreePath
    }

    // MARK: Discovery

    public static func discover(path: String) async -> GitRepository? {
        guard Shell.which("git") != nil else { return nil }
        var isDir: ObjCBool = false
        var dir = path
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue {
            dir = (path as NSString).deletingLastPathComponent
        }
        guard FileManager.default.fileExists(atPath: dir) else { return nil }
        guard let r = try? await Shell.run("git", ["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir"], cwd: dir),
              r.succeeded else { return nil }
        let lines = r.stdout.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard lines.count >= 2 else { return nil }
        let top = lines[0], common = lines[1]
        var main = top
        if let list = try? await listWorktrees(cwd: top), let first = list.first { main = first.path }
        return GitRepository(worktreeRoot: top, commonDir: common, mainWorktreePath: main)
    }

    // MARK: Plumbing

    @discardableResult
    static func git(_ args: [String], cwd: String) async throws -> String {
        guard Shell.which("git") != nil else { throw GitError.gitNotFound }
        let r: ShellResult
        do { r = try await Shell.run("git", args, cwd: cwd) } catch { throw GitError.commandFailed(command: "git", message: error.localizedDescription) }
        guard r.succeeded else {
            throw GitError.commandFailed(command: "git " + args.joined(separator: " "), message: r.stderr.isEmpty ? r.stdout : r.stderr)
        }
        return r.stdout
    }

    // MARK: Worktrees

    static func listWorktrees(cwd: String) async throws -> [Worktree] {
        let out = try await git(["worktree", "list", "--porcelain"], cwd: cwd)
        return parseWorktrees(out)
    }

    static func parseWorktrees(_ text: String) -> [Worktree] {
        var result: [Worktree] = []
        var cur: Worktree?
        func flush() { if var w = cur { w.isMain = result.isEmpty; result.append(w) }; cur = nil }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.isEmpty { flush(); continue }
            if line.hasPrefix("worktree ") { flush(); cur = Worktree(path: String(line.dropFirst(9))); continue }
            guard cur != nil else { continue }
            if line.hasPrefix("HEAD ") { cur!.head = String(line.dropFirst(5)) }
            else if line.hasPrefix("branch ") {
                var b = String(line.dropFirst(7))
                if b.hasPrefix("refs/heads/") { b = String(b.dropFirst(11)) }
                cur!.branch = b
            }
            else if line == "detached" { cur!.isDetached = true }
            else if line == "bare" { cur!.isBare = true }
            else if line.hasPrefix("locked") { cur!.isLocked = true }
            else if line.hasPrefix("prunable") { cur!.isPrunable = true }
        }
        flush()
        return result
    }

    public func worktrees() async throws -> [Worktree] { try await Self.listWorktrees(cwd: worktreeRoot) }

    public func localBranches() async throws -> [String] {
        let out = try await Self.git(["for-each-ref", "--format=%(refname:short)", "refs/heads"], cwd: worktreeRoot)
        return out.split(separator: "\n").map(String.init)
    }

    public func remoteBranches() async throws -> [String] {
        let out = try await Self.git(["for-each-ref", "--format=%(refname:short)", "refs/remotes"], cwd: worktreeRoot)
        return out.split(separator: "\n").map(String.init).filter { $0.contains("/") && !$0.hasSuffix("/HEAD") }
    }

    public func currentBranch(in worktree: String) async -> String? {
        guard let r = try? await Shell.run("git", ["symbolic-ref", "--short", "-q", "HEAD"], cwd: worktree), r.succeeded else { return nil }
        let s = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    // MARK: Status

    public func status(in worktree: String) async throws -> GitStatus {
        let out = try await Self.git(["status", "--porcelain=v2", "--branch", "-z"], cwd: worktree)
        return Self.parseStatus(out)
    }

    static func parseStatus(_ out: String) -> GitStatus {
        var st = GitStatus()
        let recs = out.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
        var i = 0
        while i < recs.count {
            let rec = recs[i]; i += 1
            if rec.hasPrefix("# ") {
                let parts = rec.dropFirst(2).split(separator: " ", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { continue }
                switch parts[0] {
                case "branch.head": st.branch = parts[1] == "(detached)" ? nil : parts[1]
                case "branch.upstream": st.upstream = parts[1]
                case "branch.ab":
                    for t in parts[1].split(separator: " ") {
                        if t.hasPrefix("+") { st.ahead = Int(t.dropFirst()) ?? 0 }
                        if t.hasPrefix("-") { st.behind = Int(t.dropFirst()) ?? 0 }
                    }
                default: break
                }
            } else if rec.hasPrefix("1 ") {
                let f = rec.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: false).map(String.init)
                if f.count == 9 { st.files[f[8]] = map(xy: f[1]) }
            } else if rec.hasPrefix("2 ") {
                let f = rec.split(separator: " ", maxSplits: 9, omittingEmptySubsequences: false).map(String.init)
                if f.count == 10 { st.files[f[9]] = .renamed }
                i += 1 // original path
            } else if rec.hasPrefix("u ") {
                let f = rec.split(separator: " ", maxSplits: 10, omittingEmptySubsequences: false).map(String.init)
                if f.count == 11 { st.files[f[10]] = .conflicted }
            } else if rec.hasPrefix("? ") {
                st.files[String(rec.dropFirst(2))] = .untracked
            } else if rec.hasPrefix("! ") {
                st.files[String(rec.dropFirst(2))] = .ignored
            }
        }
        return st
    }

    private static func map(xy: String) -> FileStatus {
        let c = Array(xy)
        let x = c.first ?? ".", y = c.count > 1 ? c[1] : "."
        if x == "A" { return .added }
        if x == "D" || y == "D" { return .deleted }
        if x == "R" || y == "R" { return .renamed }
        return .modified
    }

    // MARK: Creating worktrees

    static func sanitize(_ branch: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>| ")
        var s = branch.unicodeScalars.map { bad.contains($0) ? "-" : Character($0) }.map(String.init).joined()
        while s.contains("--") { s = s.replacingOccurrences(of: "--", with: "-") }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        return s.isEmpty ? "worktree" : s
    }

    public func defaultWorktreePath(branch: String, settings: ProjectSettings) -> String {
        let parent = (mainWorktreePath as NSString).deletingLastPathComponent
        let name = Self.sanitize(branch)
        if let dir = settings.worktreeDirectory?.trimmingCharacters(in: .whitespaces), !dir.isEmpty {
            let expanded = (dir as NSString).expandingTildeInPath
            let base = expanded.hasPrefix("/") ? expanded : (parent as NSString).appendingPathComponent(expanded)
            return ((base as NSString).appendingPathComponent(name) as NSString).standardizingPath
        }
        let repoName = (mainWorktreePath as NSString).lastPathComponent
        return (parent as NSString).appendingPathComponent("\(repoName).worktrees/\(name)")
    }

    public func createWorktree(_ request: WorktreeCreateRequest, settings: ProjectSettings) async throws -> Worktree {
        let label: String
        switch request.mode {
        case .existingBranch(let b): label = b
        case .newBranch(let n, _): label = n
        case .remoteBranch(let r): label = Self.localName(forRemote: r)
        case .detached(let ref): label = ref
        }
        let path = request.path ?? defaultWorktreePath(branch: label, settings: settings)
        var args = ["worktree", "add"]
        switch request.mode {
        case .existingBranch(let b): args += [path, b]
        case .newBranch(let n, let base): args += ["-b", n, path, base]
        case .remoteBranch(let r):
            let local = Self.localName(forRemote: r)
            if (try? await localBranches())?.contains(local) == true { args += [path, local] }
            else { args += ["--track", "-b", local, path, r] }
        case .detached(let ref): args += ["--detach", path, ref]
        }
        try await Self.git(args, cwd: worktreeRoot)
        let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let list = try await worktrees()
        if let w = list.first(where: { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path == real }) { return w }
        throw GitError.invalidOutput("created worktree \(path) not found in worktree list")
    }

    static func localName(forRemote r: String) -> String {
        guard let slash = r.firstIndex(of: "/") else { return r }
        return String(r[r.index(after: slash)...])
    }

    public func removeWorktree(path: String, force: Bool) async throws {
        try await Self.git(["worktree", "remove"] + (force ? ["--force"] : []) + [path], cwd: worktreeRoot)
    }

    public func prune() async throws { try await Self.git(["worktree", "prune"], cwd: worktreeRoot) }

    // MARK: Copy files

    /// Splits a `worktreeCopyFiles` entry into (directory, last component); nil for entries that are never copied.
    /// Normalised like git paths (empty and `.` components dropped, so `config/./x.key` is `config/x.key`).
    /// Globs (`*`, `?`) are only recognised in the last path component. Shared by the copy and by `matchesCopyPattern`.
    static func splitCopyPattern(_ pattern: String) -> (dir: String, last: String)? {
        let trimmed = pattern.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), !trimmed.contains("..") else { return nil }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: true).map(String.init).filter { $0 != "." }
        guard let last = parts.last else { return nil }
        return (parts.dropLast().joined(separator: "/"), last)
    }

    private static func normalizedPath(_ p: String) -> String {
        p.split(separator: "/", omittingEmptySubsequences: true).map(String.init).filter { $0 != "." }.joined(separator: "/")
    }

    /// True when `relativePath` is something `copyUntrackedFiles(patterns, ...)` would copy (same glob rules).
    public static func matchesCopyPattern(_ relativePath: String, patterns: [String]) -> Bool {
        let ns = normalizedPath(relativePath) as NSString
        let dir = ns.deletingLastPathComponent, name = ns.lastPathComponent
        for pattern in patterns {
            guard let (d, last) = splitCopyPattern(pattern), d == dir else { continue }
            if last.contains("*") || last.contains("?") { if fnmatch(last, name, 0) == 0 { return true } }
            else if last == name { return true }
        }
        return false
    }

    /// Relative paths of the regular files under `root` that the copy patterns select (what a copy would take).
    public static func filesMatchingCopyPatterns(_ patterns: [String], in root: String) -> [String] {
        let fm = FileManager.default
        var found: [String] = []
        for pattern in patterns {
            guard let (dirPart, last) = splitCopyPattern(pattern) else { continue }
            let srcDir = dirPart.isEmpty ? root : (root as NSString).appendingPathComponent(dirPart)
            let names: [String]
            if last.contains("*") || last.contains("?") {
                names = ((try? fm.contentsOfDirectory(atPath: srcDir)) ?? []).filter { fnmatch(last, $0, 0) == 0 }.sorted()
            } else { names = [last] }
            for name in names {
                let rel = dirPart.isEmpty ? name : dirPart + "/" + name
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: (root as NSString).appendingPathComponent(rel), isDirectory: &isDir), !isDir.boolValue,
                   !found.contains(rel) { found.append(rel) }
            }
        }
        return found
    }

    /// Copies the matching files that exist in the main checkout into `destination`; returns the relative paths copied.
    /// Never overwrites: a path that already exists there (e.g. a tracked file) is skipped and not returned.
    public func copyUntrackedFiles(_ patterns: [String], to destination: String) throws -> [String] {
        let fm = FileManager.default
        var copied: [String] = []
        for rel in Self.filesMatchingCopyPatterns(patterns, in: mainWorktreePath) {
            let src = (mainWorktreePath as NSString).appendingPathComponent(rel)
            let dst = (destination as NSString).appendingPathComponent(rel)
            guard !fm.fileExists(atPath: dst) else { continue }
            try fm.createDirectory(atPath: (dst as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try fm.copyItem(atPath: src, toPath: dst)
            copied.append(rel)
        }
        return copied
    }

    // MARK: HEAD content

    public func headContent(of absolutePath: String) async -> String? {
        let dir = (absolutePath as NSString).deletingLastPathComponent
        let name = (absolutePath as NSString).lastPathComponent
        guard let r = try? await Shell.run("git", ["show", "HEAD:./\(name)"], cwd: dir), r.succeeded else { return nil }
        return r.stdout
    }
}

/// Runs a project setup command through the login shell. The command comes from the project's own
/// `.idem/project.json`; this is the one place a shell is intentionally used.
public func runSetupCommand(_ command: String, in worktree: String) async throws -> ShellResult {
    try await Shell.run("/bin/zsh", ["-lc", command], cwd: worktree)
}
