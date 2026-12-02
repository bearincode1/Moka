import CryptoKit
import Darwin
import Foundation
import IDEmCore
import IDEmGitUI

public struct PendingReviewFile: Equatable, Sendable {
    public var path: String { change.path }
    public let isLastTurn: Bool
    public let change: SessionChange
    public let version: String
}

/// The kept bytes are independent of Git staging and survive branch updates and application restarts.
struct ReviewSnapshot: Codable, Equatable {
    var mode: Int
    var bytes: Data
    static let missing = Self(mode: 0, bytes: Data())
    var version: String { "\(mode):" + Data(SHA256.hash(data: bytes)).base64EncodedString() }

    static func read(root: String, path: String) throws -> Self {
        let parts = path.components(separatedBy: "/")
        guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0 == ".git" }) else { throw CocoaError(.fileReadInvalidFileName) }
        var dir = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw POSIXError(.EIO) }
        defer { close(dir) }
        for part in parts.dropLast() {
            let next = openat(dir, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if next < 0 && [ENOENT, ENOTDIR, ELOOP].contains(errno) { return .missing }
            guard next >= 0 else { throw POSIXError(.EIO) }
            close(dir); dir = next
        }
        let name = parts.last!
        let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return .missing }
        if fd < 0 && errno == ELOOP {
            var bytes = [CChar](repeating: 0, count: Int(PATH_MAX))
            let count = readlinkat(dir, name, &bytes, bytes.count)
            guard count >= 0 else { throw POSIXError(.EIO) }
            return Self(mode: 0o120000, bytes: Data(bytes: bytes, count: count))
        }
        guard fd >= 0 else { throw POSIXError(.EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw POSIXError(.EIO) }
        if st.st_mode & S_IFMT == S_IFDIR { return .missing }
        guard st.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }
        return Self(mode: st.st_mode & 0o100 == 0 ? 0o100644 : 0o100755, bytes: try handle.readToEnd() ?? Data())
    }
}

struct ReviewEntry: Codable, Equatable {
    let path: String
    let oldPath: String?
    let kind: String
    let base: String
    let version: String
    var last: Bool
    var file: PendingReviewFile {
        PendingReviewFile(isLastTurn: last, change: SessionChange(path: path, oldPath: oldPath, kind: ChangedFile.Kind(rawValue: kind) ?? .other), version: version)
    }
}

struct FileReview: Codable, Equatable {
    var kept: [String: ReviewSnapshot] = [:]
    var pending: [String: ReviewEntry] = [:]

    /// Use NUL-delimited Git output so tabs, newlines and non-ASCII names retain their identity.
    static func scan(_ rec: AgentSessionRecord, previous: FileReview, turnStart: [String: String]?) async throws -> FileReview {
        let root = rec.worktreePath
        let base = try await Shell.output("git", ["merge-base", rec.baseBranch, "HEAD"], cwd: root).trimmingCharacters(in: .whitespacesAndNewlines)
        let diff = try await Shell.output("git", ["diff", "--name-status", "--no-ext-diff", "-z", "-M", base, "--"], cwd: root)
        let others = try await Shell.output("git", ["ls-files", "--others", "--exclude-standard", "-z"], cwd: root)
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
        var result = previous
        result.pending = [:]
        for path in Set(changes.keys).union(previous.kept.keys) {
            let value = try ReviewSnapshot.read(root: root, path: path)
            var change = changes[path] ?? SessionChange(path: path, oldPath: nil, kind: .modified)
            if let kept = previous.kept[path] {
                guard kept != value else { continue }
                change.oldPath = nil
                change.kind = kept.mode == 0 ? .added : value.mode == 0 ? .deleted : .modified
            }
            let version = value.version
            let last = turnStart.map { $0[path] != version } ?? previous.pending[path]?.last ?? true
            result.pending[path] = ReviewEntry(path: path, oldPath: change.oldPath, kind: change.kind.rawValue, base: base, version: version, last: last)
        }
        return result
    }
}
