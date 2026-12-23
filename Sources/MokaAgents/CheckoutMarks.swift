import Foundation
import MokaCore
import MokaGit

/// The files of a checkout at one moment as git sees them (without the ignored ones), what was staged, and the commit.
struct FilesMark: Codable, Equatable, Sendable {
    /// Git's tree of the files, whether staged or not.
    var tree: String
    /// The tree of what was staged; nil when git could not tell.
    var index: String?
    var head: String
    /// `refs/heads/main`, or `HEAD` when no branch is checked out.
    var branch: String
    /// Changed files whose content is not in `tree` (too large, credentials, unreadable), and how they were.
    var left: [String: String] = [:]
}

enum CheckoutMarksError: LocalizedError {
    case git(String), busy, otherBranch, tooMuch, lost

    var errorDescription: String? {
        switch self {
        case .git(let message): return message
        case .busy: return "A merge or a rebase is in progress. Finish it or abort it first."
        case .otherBranch: return "Another branch is checked out now."
        case .tooMuch: return "Too many files changed for Moka to keep a copy of them."
        case .lost: return "Moka no longer has the files as they were. Nothing was changed."
        }
    }
}

/// Takes marks of a checkout's files and goes from one to another. Marks are git trees made through a copy of the index,
/// and their files go to a folder of Moka's own: neither the user's index nor the repository notices.
struct CheckoutMarks: Sendable {
    /// Larger files are not copied, so they cannot be put back: they are left as they are.
    static let largestFile = 10 << 20
    private static let mostFiles = 5_000
    private static let mostBytes = 256 << 20

    let root: String
    /// Where the marks' files are stored.
    let objects: String
    /// Files Moka never copies: credentials.
    let excluding: CopiedFileSet

    enum Commits: Equatable, Sendable {
        case none
        /// The branch goes to the other mark's commit, which takes this many commits off it (none, going forward).
        case moved(Int)
        /// Commits were pushed, or made since: the branch stays, and the files differ from it.
        case stay
    }

    /// What going from one mark to another would do now.
    struct Plan: Sendable {
        /// The files that are still as they were at `from`.
        var files: [String]
        /// The files that changed since `from`.
        var changedSince: [String]
        /// The files that differ but have no stored copy.
        var left: [String]
        var commits: Commits
        fileprivate let from, to, now: FilesMark
    }

    struct Outcome: Sendable {
        /// The files that were put back.
        var files: [String]
        /// The files left as they are because they had changed since.
        var kept: [String]
        var left: [String]
        /// What went wrong, a line a file.
        var failures: [String]
        var commits: Commits
        /// The files just before, and after. Going from `result` to `now` takes it back.
        var now, result: FilesMark
    }

    // MARK: Marks

    func mark() async throws -> FilesMark {
        let place = try await place()
        guard !place.isBusy else { throw CheckoutMarksError.busy }
        return try await withIndex { index in
            if FileManager.default.fileExists(atPath: place.index) { try FileManager.default.copyItem(atPath: place.index, toPath: index) }
            let staged = try? await git(["write-tree"], place, index: index)
            async let modified = git(["diff-files", "--name-only", "-z", "--ignore-submodules=all"], place, index: index)
            async let untracked = git(["ls-files", "--others", "--exclude-standard", "-z"], place, index: index)
            var gone: [String] = [], changed: [String] = [], left: [String: String] = [:], bytes = 0
            for path in Set(try await names(modified) + names(untracked)) where !path.hasSuffix("/") {   // another repository
                switch state(path) {
                case .missing: if excluding.contains(path) { left[path] = "" } else { gone.append(path) }
                case .file(let size, let version):
                    guard size <= Self.largestFile, !excluding.contains(path) else { left[path] = version; continue }
                    changed.append(path); bytes += size
                case .other(let version): left[path] = version
                }
            }
            guard changed.count <= Self.mostFiles, bytes <= Self.mostBytes else { throw CheckoutMarksError.tooMuch }
            if !gone.isEmpty { try await git(["update-index", "--force-remove", "-z", "--stdin"], place, index: index, stdin: list(gone)) }
            if !changed.isEmpty {
                try await git(["update-index", "--add", "--remove", "--replace", "-z", "--stdin"], place, index: index, stdin: list(changed))
            }
            let tree = try await git(["write-tree"], place, index: index)
            return FilesMark(tree: tree.trimmed, index: staged?.trimmed, head: place.head, branch: place.branch, left: left)
        }
    }

    /// The files that differ, with the lines added and removed.
    func changes(from a: FilesMark, to b: FilesMark) async throws -> [TurnFile] {
        let out = try await git(["diff-tree", "-r", "-z", "--numstat", "--no-renames", "--ignore-submodules=all", a.tree, b.tree], place())
        let counted = GitPatch.fileCounts(out).map { TurnFile(path: $0.path, added: $0.added ?? 0, removed: $0.removed ?? 0) }
        let known = Set(counted.map(\.path))
        return (counted + leftChanged(a, b).subtracting(known).map { TurnFile(path: $0, added: 0) }).sorted { $0.path < $1.path }
    }

    // MARK: Going from one to another

    func plan(from: FilesMark, to: FilesMark) async throws -> Plan {
        let now = try await mark(), place = try await place()
        guard now.branch == from.branch, now.branch == to.branch else { throw CheckoutMarksError.otherBranch }
        async let turn = entries(from.tree, to.tree, place)
        async let here = entries(now.tree, to.tree, place)
        async let since = entries(from.tree, now.tree, place)
        let differ = try await Set(turn.keys).intersection(here.keys)
        let unstored = differ.filter { from.left[$0] != nil || to.left[$0] != nil || now.left[$0] != nil }
        let changed = try await differ.subtracting(unstored).intersection(since.keys)
        return Plan(files: differ.subtracting(unstored).subtracting(changed).sorted(), changedSince: changed.sorted(),
                    left: unstored.union(leftChanged(from, to)).sorted(),
                    commits: try await commits(from: from, to: to, now: now, place), from: from, to: to, now: now)
    }

    /// Puts the files, the branch and what was staged as they were at the plan's target. Files that changed since go
    /// too when they are in `overwriting`. Nothing is touched unless every file is there to be put back.
    @discardableResult
    func move(_ plan: Plan, overwriting: Set<String> = []) async throws -> Outcome {
        let place = try await place(), from = plan.from, to = plan.to
        let replaced = plan.changedSince.filter(overwriting.contains)
        let paths = (plan.files + replaced).sorted()
        let target = try await entries(plan.now.tree, to.tree, place)
        let written = paths.filter { target[$0]?.mode != Self.none }, removed = paths.filter { target[$0]?.mode == Self.none }
        var failures: [String] = []
        try await withFolder { folder in
            if !written.isEmpty {
                try await withIndex { index in
                    do {
                        try await git(["read-tree", to.tree], place, index: index)
                        try await git(["checkout-index", "-q", "-f", "-z", "--stdin", "--prefix=\(folder)/"], place, index: index, stdin: list(written))
                    } catch { throw CheckoutMarksError.lost }
                }
            }
            let staged = try await stagedEntries(plan, place)
            if case .moved = plan.commits { try await moveBranch(from: from.head, to: to.head) }
            do { try await stage(staged) } catch {
                if case .moved = plan.commits { try? await moveBranch(from: to.head, to: from.head) }
                throw error
            }
            // Files go first: one may stand where a folder goes.
            for path in removed.reversed() {
                do { try ReviewSnapshot.missing.write(root: root, path: path); removeEmptyFolders(above: path) }
                catch { failures.append("\(path): \(error.localizedDescription)") }
            }
            for path in written {
                do { try stored(folder + "/" + path, mode: target[path]!.mode).write(root: root, path: path) }
                catch { failures.append("\(path): \(error.localizedDescription)") }
            }
        }
        _ = try? await Shell.run("git", ["update-index", "-q", "--refresh"], cwd: root)
        return Outcome(files: paths, kept: plan.changedSince.filter { !overwriting.contains($0) }, left: plan.left, failures: failures,
                       commits: plan.commits, now: plan.now, result: try await mark())
    }

    private func commits(from: FilesMark, to: FilesMark, now: FilesMark, _ place: Place) async throws -> Commits {
        if now.head == to.head { return .none }
        guard now.head == from.head else { return .stay }
        func count(_ more: [String]) async throws -> Int {
            Int(try await git(["rev-list", "--count", from.head, "^" + to.head] + more, place).trimmed) ?? 0
        }
        let dropped = try await count([]), unpushed = try await count(["--not", "--remotes"])
        return dropped == unpushed ? .moved(dropped) : .stay
    }

    private func moveBranch(from: String, to: String) async throws {
        let branch = try await place().branch
        try await run(["update-ref", "-m", "Moka: undo or redo a turn"] + (branch == "HEAD" ? ["--no-deref"] : []) + [branch, to, from])
    }

    /// The staged entries that go back: those that differ between the marks and were not staged anew since. None when the
    /// branch stays: what was staged on the other commit would read as staged changes to this one.
    private func stagedEntries(_ plan: Plan, _ place: Place) async throws -> [String: Entry] {
        guard plan.commits != .stay, let from = plan.from.index, let to = plan.to.index, let now = plan.now.index else { return [:] }
        let since = try await entries(from, now, place, links: true)
        return try await entries(from, to, place, links: true).filter { since[$0.key] == nil }
    }

    private func stage(_ entries: [String: Entry]) async throws {
        guard !entries.isEmpty else { return }
        let lines = entries.sorted { ($0.value.mode == Self.none ? 0 : 1, $0.key) < ($1.value.mode == Self.none ? 0 : 1, $1.key) }
            .map { "\($0.value.mode == Self.none ? "0" : $0.value.mode) \($0.value.id)\t\($0.key)\0" }
        try await run(["update-index", "--add", "--replace", "-z", "--index-info"], stdin: lines.joined())
    }

    /// Git keeps no empty folders: those a removed file leaves go with it.
    private func removeEmptyFolders(above path: String) {
        var folder = (path as NSString).deletingLastPathComponent
        while !folder.isEmpty, rmdir(root + "/" + folder) == 0 { folder = (folder as NSString).deletingLastPathComponent }
    }

    private func stored(_ file: String, mode: String) throws -> ReviewSnapshot {
        let bytes = mode == "120000" ? Data(try FileManager.default.destinationOfSymbolicLink(atPath: file).utf8)
                                     : try Data(contentsOf: URL(fileURLWithPath: file))
        return ReviewSnapshot(mode: Int(mode, radix: 8) ?? 0o100644, size: bytes.count, bytes: bytes)
    }

    // MARK: Files

    private enum FileState { case missing, file(size: Int, version: String), other(String) }

    private func state(_ path: String) -> FileState {
        let full = root + "/" + path
        var st = stat()
        guard lstat(full, &st) == 0, st.st_mode & S_IFMT != S_IFDIR else { return .missing }
        let version = "\(st.st_size):\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)"
        switch st.st_mode & S_IFMT {
        case S_IFLNK: return .file(size: Int(st.st_size), version: version)
        case S_IFREG: return access(full, R_OK) == 0 ? .file(size: Int(st.st_size), version: version) : .other(version)
        default: return .other(version)
        }
    }

    /// The files without a stored copy that changed between the marks.
    private func leftChanged(_ a: FilesMark, _ b: FilesMark) -> Set<String> {
        Set(a.left.keys).union(b.left.keys).filter { a.left[$0] != b.left[$0] }
    }

    private func withFolder<T>(_ body: (String) async throws -> T) async throws -> T {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("moka-marks-\(UUID().uuidString)").path
        // What is written here is the developer's source.
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(atPath: folder) }
        return try await body(folder)
    }

    private func withIndex<T>(_ body: (String) async throws -> T) async throws -> T { try await withFolder { try await body($0 + "/index") } }

    // MARK: Git

    private struct Place: Sendable {
        var index, objects, head, branch: String
        /// A merge, a rebase or the like is under way.
        var isBusy: Bool
    }

    private func place() async throws -> Place {
        let operations = ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply"]
        let out = try await run(["rev-parse", "--path-format=absolute"] + (["index", "objects"] + operations).flatMap { ["--git-path", $0] }
                                + ["HEAD", "--symbolic-full-name", "HEAD"])
        let lines = out.split(separator: "\n").map(String.init)
        guard lines.count == operations.count + 4 else { throw CheckoutMarksError.git("Git gave no answer Moka understands.") }
        return Place(index: lines[0], objects: lines[1], head: lines[lines.count - 2], branch: lines[lines.count - 1],
                     isBusy: lines[2..<(2 + operations.count)].contains { FileManager.default.fileExists(atPath: $0) })
    }

    private struct Entry: Equatable, Sendable { var mode, id: String }
    /// The mode of a file that is not there.
    private static let none = "000000"

    /// The files that differ between two trees, as they are in the second. `links`: other repositories' commits too.
    private func entries(_ a: String, _ b: String, _ place: Place, links: Bool = false) async throws -> [String: Entry] {
        guard a != b else { return [:] }
        let out = try await git(["diff-tree", "-r", "-z", "--raw", "--no-abbrev", "--no-renames", a, b], place)
        var fields = out.split(separator: "\0").makeIterator(), found: [String: Entry] = [:]
        while let head = fields.next(), let path = fields.next() {   // :100644 100644 <id> <id> M
            let parts = head.dropFirst().split(separator: " ")
            guard parts.count == 5 else { throw CheckoutMarksError.git("Git gave no answer Moka understands.") }
            if !links, parts[0] == "160000" || parts[1] == "160000" { continue }
            found[String(path)] = Entry(mode: String(parts[1]), id: String(parts[3]))
        }
        return found
    }

    private func names(_ out: String) -> [String] { out.split(separator: "\0").map(String.init) }
    private func list(_ paths: [String]) -> String { paths.map { $0 + "\0" }.joined() }

    /// Git with the marks' own folder for what it writes, and with `index` for its index.
    @discardableResult
    private func git(_ args: [String], _ place: Place, index: String? = nil, stdin: String? = nil) async throws -> String {
        try FileManager.default.createDirectory(atPath: objects, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var env = ["GIT_OBJECT_DIRECTORY=\(objects)", "GIT_ALTERNATE_OBJECT_DIRECTORIES=\(place.objects)", "GIT_OPTIONAL_LOCKS=0"]
        if let index { env.append("GIT_INDEX_FILE=\(index)") }
        return try await checked(Shell.run("env", env + [Shell.which("git") ?? "git"] + Self.settings + args, cwd: root, stdin: stdin))
    }

    /// Git on the repository itself.
    @discardableResult
    private func run(_ args: [String], stdin: String? = nil) async throws -> String {
        try await checked(Shell.run("git", Self.settings + args, cwd: root, stdin: stdin))
    }

    private static let settings = ["-c", "core.safecrlf=false", "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false"]

    private func checked(_ result: ShellResult) throws -> String {
        guard result.succeeded else { throw CheckoutMarksError.git(result.stderr.isEmpty ? "git exited with \(result.exitCode)" : result.stderr.trimmed) }
        return result.stdout
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
