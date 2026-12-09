@_exported import MokaCore
import Foundation

public struct Worktree: Hashable, Sendable, Identifiable {
    public var id: String { path }
    public var path: String
    public var head: String
    public var branch: String?
    public var isMain: Bool
    public var isDetached: Bool
    public var isLocked: Bool
    public var isPrunable: Bool
    public var isBare: Bool

    public init(path: String, head: String = "", branch: String? = nil, isMain: Bool = false, isDetached: Bool = false,
                isLocked: Bool = false, isPrunable: Bool = false, isBare: Bool = false) {
        self.path = path; self.head = head; self.branch = branch; self.isMain = isMain; self.isDetached = isDetached
        self.isLocked = isLocked; self.isPrunable = isPrunable; self.isBare = isBare
    }

    /// Branch name, or the short sha when detached.
    public var displayName: String {
        if let branch { return branch }
        return head.isEmpty ? (path as NSString).lastPathComponent : String(head.prefix(7))
    }
}

public enum FileStatus: String, Sendable { case modified, added, deleted, renamed, untracked, conflicted, ignored }

public struct GitStatus: Sendable, Equatable {
    public var branch: String?
    public var upstream: String?
    public var ahead: Int
    public var behind: Int
    public var files: [String: FileStatus]
    public var changedCount: Int { files.values.filter { $0 != .ignored }.count }
    public init(branch: String? = nil, upstream: String? = nil, ahead: Int = 0, behind: Int = 0, files: [String: FileStatus] = [:]) {
        self.branch = branch; self.upstream = upstream; self.ahead = ahead; self.behind = behind; self.files = files
    }
}

public struct WorktreeCreateRequest: Sendable {
    public enum Mode: Sendable {
        case existingBranch(String), newBranch(name: String, base: String), remoteBranch(String), detached(String)
    }
    public var mode: Mode
    public var path: String?
    public init(mode: Mode, path: String? = nil) { self.mode = mode; self.path = path }
}

public enum GitError: Error, LocalizedError {
    case gitNotFound
    case notARepository(String)
    case commandFailed(command: String, message: String)
    case invalidOutput(String)

    public var errorDescription: String? {
        switch self {
        case .gitNotFound: return "git was not found on this Mac."
        case .notARepository(let p): return "\(p) is not inside a git repository."
        case .commandFailed(let c, let m):
            let msg = m.trimmingCharacters(in: .whitespacesAndNewlines)
            return msg.isEmpty ? "\(c) failed." : msg
        case .invalidOutput(let m): return "Unexpected git output: \(m)"
        }
    }
}
