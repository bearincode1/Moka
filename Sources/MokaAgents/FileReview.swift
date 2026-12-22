import CryptoKit
import Darwin
import Foundation
import MokaCore
import MokaGit
import MokaGitUI

public struct PendingReviewFile: Equatable, Sendable {
    public var path: String { change.path }
    public let isLastTurn: Bool
    public let change: SessionChange
    public let version: String
    /// Set for a copied credential file that was committed on the session branch: Finish is blocked until it is removed.
    public var warning: String?
    /// The lines added and removed against what the review compares the file with; nil when nobody could count them.
    public var stats: ChangedFileItem.Stats?
}

enum ReviewWarning {
    static let committedCredential = "Credential file committed (a copy, or an edited copy) — Finish is blocked until it is removed from the branch"
}

/// A kept (or current) file state. Bytes are stored only for small UTF-8 text; everything else is mode + size + digest.
struct ReviewSnapshot: Codable, Equatable {
    /// Everything kept in one review may hold at most this many bytes of file content; beyond it files are stored digest-only.
    static let maxStoredBytes = 8 << 20

    enum Skip: String, Codable { case tooLarge, binary, unreadable }
    /// Files above this are never read: they are listed as pending but not shown or stored.
    static let maxBytes = 1 << 20

    var mode: Int
    var size: Int
    var digest: String
    var bytes: Data?
    var skip: Skip?

    init(mode: Int, size: Int = 0, digest: String = "", bytes: Data? = nil, skip: Skip? = nil) {
        self.mode = mode; self.size = size; self.digest = digest; self.bytes = bytes; self.skip = skip
    }

    /// Reviews written before size/digest existed hold only mode and bytes: derive the digest so kept history survives.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decode(Int.self, forKey: .mode)
        bytes = try c.decodeIfPresent(Data.self, forKey: .bytes)
        if mode == 0 { bytes = nil }
        skip = try c.decodeIfPresent(Skip.self, forKey: .skip)
        size = try c.decodeIfPresent(Int.self, forKey: .size) ?? (bytes?.count ?? 0)
        digest = try c.decodeIfPresent(String.self, forKey: .digest) ?? (mode == 0 ? "" : Data(SHA256.hash(data: bytes ?? Data())).base64EncodedString())
    }

    /// Identity is mode + size + digest (the digest covers the bytes); whether the bytes are stored does not matter.
    static func == (a: Self, b: Self) -> Bool { a.mode == b.mode && a.size == b.size && a.digest == b.digest }

    /// The same snapshot without its bytes, for a review that is over its aggregate budget.
    var digestOnly: Self { var s = self; s.bytes = nil; if s.skip == nil, mode != 0, mode != 0o120000 { s.skip = .tooLarge }; return s }

    /// The lines added and removed from `old` to this; nil when either is no stored text.
    func lines(since old: Self) -> (added: Int, removed: Int)? {
        func text(_ s: Self) -> String? { s.mode == 0 ? "" : s.bytes.flatMap { String(data: $0, encoding: .utf8) } }
        guard let before = text(old), let after = text(self) else { return nil }
        let hunks = LineDiff.compare(old: DiffText(before), new: DiffText(after))
        return (hunks.reduce(0) { $0 + $1.new.count }, hunks.reduce(0) { $0 + $1.old.count })
    }

    static let missing = Self(mode: 0)
    var version: String { "\(mode):\(digest)" }

    private static func unreadable(_ st: stat? = nil) -> Self {
        guard let st else { return Self(mode: 0o100644, digest: "U", skip: .unreadable) }
        return Self(mode: 0o100644, size: Int(st.st_size), digest: "U\(st.st_mode):\(st.st_size):\(st.st_ino)", skip: .unreadable)
    }

    private static func digest(_ d: Data) -> String { Data(SHA256.hash(data: d)).base64EncodedString() }

    /// Throws only for an invalid path name; any unreadable file becomes an `.unreadable` snapshot instead.
    static func read(root: String, path: String) throws -> Self {
        let parts = path.components(separatedBy: "/")
        guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0 == ".git" }) else { throw CocoaError(.fileReadInvalidFileName) }
        return readChecked(root: root, parts: parts)
    }

    private static func readChecked(root: String, parts: [String]) -> Self {
        var dir = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { return unreadable() }
        defer { close(dir) }
        for part in parts.dropLast() {
            let next = openat(dir, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if next < 0 && [ENOENT, ENOTDIR, ELOOP].contains(errno) { return .missing }
            guard next >= 0 else { return unreadable() }
            close(dir); dir = next
        }
        let name = parts.last!
        let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return .missing }
        if fd < 0 && errno == ELOOP {
            var bytes = [CChar](repeating: 0, count: Int(PATH_MAX))
            let count = readlinkat(dir, name, &bytes, bytes.count)
            guard count >= 0 else { return unreadable() }
            let data = Data(bytes: bytes, count: count)
            return Self(mode: 0o120000, size: count, digest: digest(data), bytes: data)
        }
        guard fd >= 0 else { return unreadable() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var st = stat()
        guard fstat(fd, &st) == 0 else { return unreadable() }
        if st.st_mode & S_IFMT == S_IFDIR { return .missing }
        guard st.st_mode & S_IFMT == S_IFREG else { return unreadable(st) }
        let mode = st.st_mode & 0o100 == 0 ? 0o100644 : 0o100755
        let mtime = "\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)"
        if Int(st.st_size) > maxBytes {
            return Self(mode: mode, size: Int(st.st_size), digest: "L\(st.st_size):\(mtime)", skip: .tooLarge)
        }
        guard let data = try? handle.read(upToCount: maxBytes + 1) else { return unreadable(st) }
        if data.count > maxBytes { return Self(mode: mode, size: data.count, digest: "L\(data.count):\(mtime)", skip: .tooLarge) }
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil else {
            return Self(mode: mode, size: data.count, digest: digest(data), skip: .binary)
        }
        return Self(mode: mode, size: data.count, digest: digest(data), bytes: data)
    }
}

extension ReviewSnapshot {
    struct NotStored: LocalizedError {
        let skip: Skip?
        var errorDescription: String? {
            let why = switch skip {
            case .binary?: "it is a binary file"
            case .tooLarge?: "it was too large"
            default: "it could not be read"
            }
            return "Moka did not store the kept version, because \(why)."
        }
    }

    /// Puts this state back at `path`: its content and mode, a symbolic link, or no file at all. Like `read`, it never
    /// goes through a linked folder, and it replaces a link instead of writing to what the link points to.
    func write(root: String, path: String) throws {
        let parts = path.components(separatedBy: "/")
        guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0 == ".git" }) else { throw CocoaError(.fileWriteInvalidFileName) }
        guard mode == 0 || bytes != nil else { throw NotStored(skip: skip) }
        func failure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var dir = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw failure() }
        defer { close(dir) }
        for part in parts.dropLast() {
            var next = openat(dir, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if next < 0, errno == ENOENT {
                if mode == 0 { return }
                guard mkdirat(dir, part, 0o755) == 0 else { throw failure() }
                next = openat(dir, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard next >= 0 else { throw failure() }
            close(dir); dir = next
        }
        let name = parts.last!
        guard mode != 0, let bytes else {
            guard unlinkat(dir, name, 0) == 0 || errno == ENOENT else { throw failure() }
            return
        }
        // Written next to the file and moved over it, so a failure half way leaves the file as it was.
        let temporary = ".moka-\(UUID().uuidString)"
        do {
            if mode == 0o120000 {
                guard symlinkat(String(decoding: bytes, as: UTF8.self), dir, temporary) == 0 else { throw failure() }
            } else {
                let permissions: mode_t = mode == 0o100755 ? 0o755 : 0o644
                let fd = openat(dir, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, permissions)
                guard fd >= 0 else { throw failure() }
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                defer { try? handle.close() }
                try handle.write(contentsOf: bytes)
                guard fchmod(fd, permissions) == 0 else { throw failure() }
            }
            guard renameat(dir, temporary, dir, name) == 0 else { throw failure() }
        } catch {
            unlinkat(dir, temporary, 0)
            throw error
        }
    }
}

struct ReviewEntry: Codable, Equatable {
    let path: String
    let oldPath: String?
    let kind: String
    let base: String
    let version: String
    var last: Bool
    var warning: String?
    var added: Int?
    var removed: Int?
    var file: PendingReviewFile {
        PendingReviewFile(isLastTurn: last, change: SessionChange(path: path, oldPath: oldPath, kind: ChangedFile.Kind(rawValue: kind) ?? .other), version: version, warning: warning,
                          stats: added.flatMap { a in removed.map { .init(added: a, removed: $0) } })
    }
}

struct FileReview: Codable, Equatable {
    var kept: [String: ReviewSnapshot] = [:]
    var pending: [String: ReviewEntry] = [:]

    var storedBytes: Int { kept.values.reduce(0) { $0 + ($1.bytes?.count ?? 0) } }

    /// Marks a file kept; past the aggregate byte budget only its digest is stored.
    mutating func keep(_ path: String, _ value: ReviewSnapshot) {
        let others = storedBytes - (kept[path]?.bytes?.count ?? 0)
        kept[path] = others + (value.bytes?.count ?? 0) > ReviewSnapshot.maxStoredBytes ? value.digestOnly : value
    }

    /// Use NUL-delimited Git output so tabs, newlines and non-ASCII names retain their identity.
    /// `excluding`: paths Moka itself copied into the worktree (.env ...): they are not the agent's work and must never be stored.
    static func scan(_ rec: AgentSessionRecord, previous: FileReview, turnStart: [String: String]?,
                     excluding: CopiedFileSet = .none) async throws -> FileReview {
        let root = rec.worktreePath
        let base = try await Shell.output("git", ["merge-base", rec.baseBranch, "HEAD"], cwd: root).trimmingCharacters(in: .whitespacesAndNewlines)
        let diff = try await Shell.output("git", ["diff", "--name-status", "--no-ext-diff", "-z", "-M", base, "--"], cwd: root)
        let others = try await Shell.output("git", ["ls-files", "--others", "--exclude-standard", "-z"], cwd: root)
        let numbers = try await Shell.output("git", ["diff", "--numstat", "--no-ext-diff", "-z", "-M", base, "--"], cwd: root)
        let counts = Dictionary(GitPatch.fileCounts(numbers).map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        var changes: [String: SessionChange] = [:]
        var fields = diff.split(separator: "\0").map(String.init).makeIterator()
        while let status = fields.next(), let name = fields.next() {
            let rename = status.hasPrefix("R") || status.hasPrefix("C")
            let path = rename ? (fields.next() ?? name) : name
            let kinds: [Character: ChangedFile.Kind] = ["A": .added, "D": .deleted, "R": .renamed, "C": .copied, "M": .modified, "T": .typeChanged]
            changes[path] = SessionChange(path: path, oldPath: rename ? name : nil, kind: kinds[status.first!] ?? .other)
        }
        for part in others.split(separator: "\0") where !part.hasSuffix("/") {
            let path = String(part)
            changes[path] = SessionChange(path: path, oldPath: nil, kind: .added)
        }
        // A copied credential that is in the committed range is not hidden: it is shown as a blocking warning.
        let committedRange = try await Shell.output("git", ["diff", "--name-only", "-z", "--no-renames", base, "HEAD", "--"], cwd: root)
        var committedNames = committedRange.split(separator: "\0").map(String.init)
        // The session branch itself, and every path in its history since the fork (a copy committed and deleted later too): exactly
        // the set the Finish gate looks at, so the warning shows whenever Finish would block.
        if let branchBase = try? await Shell.output("git", ["merge-base", rec.baseBranch, "refs/heads/\(rec.branch)"], cwd: root).trimmingCharacters(in: .whitespacesAndNewlines),
           !branchBase.isEmpty,
           let objects = try? await Shell.output("git", ["rev-list", "--objects", "\(branchBase)..refs/heads/\(rec.branch)"], cwd: root) {
            for line in objects.split(separator: "\n") {
                let parts = line.split(separator: " ", maxSplits: 1)
                if parts.count == 2 { committedNames.append(String(parts[1])) }
            }
        }
        let committedCredentials = Set(committedNames.filter { excluding.contains($0) })
        func hidden(_ p: String) -> Bool { excluding.contains(p) && !committedCredentials.contains(p) }
        for p in committedCredentials where changes[p] == nil { changes[p] = SessionChange(path: p, oldPath: nil, kind: .modified) }
        changes = changes.filter { !hidden($0.key) }
        var result = previous
        result.kept = result.kept.filter { !hidden($0.key) }
        result.pending = [:]
        for path in Set(changes.keys).union(previous.kept.keys) where !hidden(path) {
            let value = (try? ReviewSnapshot.read(root: root, path: path)) ?? .init(mode: 0o100644, digest: "U", skip: .unreadable)
            var change = changes[path] ?? SessionChange(path: path, oldPath: nil, kind: .modified)
            if let kept = previous.kept[path] {
                guard kept != value else { continue }
                change.oldPath = nil
                change.kind = kept.mode == 0 ? .added : value.mode == 0 ? .deleted : .modified
            }
            let version = value.version
            let last = turnStart.map { $0[path] != version } ?? previous.pending[path]?.last ?? false
            let lines: (added: Int, removed: Int)?
            if let kept = previous.kept[path] {
                lines = previous.pending[path].flatMap { e in e.version == version ? e.added.flatMap { a in e.removed.map { (a, $0) } } : nil }
                    ?? value.lines(since: kept)
            } else {
                lines = counts[path].map { c in c.added.flatMap { a in c.removed.map { (a, $0) } } } ?? value.lines(since: .missing)
            }
            result.pending[path] = ReviewEntry(path: path, oldPath: change.oldPath, kind: change.kind.rawValue, base: base, version: version, last: last,
                                                warning: committedCredentials.contains(path) ? ReviewWarning.committedCredential : nil,
                                                added: lines?.added, removed: lines?.removed)
        }
        return result
    }
}

/// A set of left-out files as one command-line argument, for the helper process that serves a review's tools.
extension CopiedFileSet {
    private struct Encoded: Codable {
        var paths: [String]?
        var patterns: [String]
        var files: [String]
        var directories: [String]
    }

    public var isEmpty: Bool { (paths ?? patterns).isEmpty && extraFiles.isEmpty && directories.isEmpty }

    public var encoded: String {
        let value = Encoded(paths: paths, patterns: patterns, files: extraFiles, directories: directories)
        return (try? JSONEncoder().encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    public init?(encoded: String) {
        guard let value = try? JSONDecoder().decode(Encoded.self, from: Data(encoded.utf8)) else { return nil }
        self.init(paths: value.paths, patterns: value.patterns)
        extraFiles = value.files
        directories = value.directories
    }
}
