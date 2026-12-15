import Foundation
import MokaCore

/// What a "Switch to Worktree" button shows for a session's or a run's worktree. Shared by both headers.
public struct WorktreeSwitch: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case available
        /// Moka is on this worktree already. The button still works: it brings an open terminal here.
        case current
        /// Not created yet, or removed: the reason.
        case unavailable(String)
    }

    public let state: State
    public let branch: String?

    /// - Parameters:
    ///   - path: the worktree; nil when it has not been created yet.
    ///   - current: the worktree Moka is on.
    public init(path: String?, branch: String?, current: String?, removed: Bool = false) {
        self.branch = branch.flatMap { $0.isEmpty ? nil : $0 }
        if let path, !path.isEmpty {
            if removed || !FileManager.default.fileExists(atPath: path) {
                state = .unavailable("The worktree was removed")
            } else if let current, canonicalPath(path) == canonicalPath(current) {
                state = .current
            } else {
                state = .available
            }
        } else {
            state = .unavailable("The worktree has not been created yet")
        }
    }

    public var title: String { state == .current ? "Current Worktree" : "Switch to Worktree" }
    public var symbol: String { state == .current ? "checkmark" : "folder" }
    public var isEnabled: Bool { if case .unavailable = state { return false }; return true }

    public var toolTip: String {
        let suffix = branch.map { " (\($0))" } ?? ""
        switch state {
        case .available: return "Switch files, Git and terminal to this worktree" + suffix
        case .current: return "Moka is on this worktree" + suffix
        case .unavailable(let reason): return reason + suffix
        }
    }
}
