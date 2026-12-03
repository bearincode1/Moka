import Foundation
import IDEmAgents
import IDEmCodeReview
import IDEmCore
import IDEmTasks

/// Where a flow session runs.
public enum FlowWorktree: Equatable, Sendable {
    /// In place, in an existing (write-protected) directory — the planner.
    case readOnlyAt(path: String)
    /// In a fresh isolated worktree branched from `commit` — the coder.
    case isolatedFrom(commit: String)
}

/// The agent sessions the orchestrator drives (real adapter: `SessionManager`).
@MainActor
public protocol FlowSessionHost: AnyObject {
    func startSession(title: String, prompt: String, choice: FlowStageChoice, worktree: FlowWorktree, readOnly: Bool,
                      taskOrigin: TaskOrigin?) async throws -> UUID
    func send(_ id: UUID, prompt: String) async
    func status(_ id: UUID) -> SessionStatus?
    func lastReply(_ id: UUID) -> String?
    func worktreePath(_ id: UUID) -> String?
    func cancel(_ id: UUID)
    /// Stops the session's agent process (its record and transcript stay).
    func close(_ id: UUID)
    func isXal(_ profileID: String) -> Bool
    func onSessionChange(_ f: @escaping (UUID) -> Void)
}

/// Runs one AI review of a local worktree against a base commit.
@MainActor
public protocol FlowReviewer: AnyObject {
    func review(key: String, title: String, base: String, worktree: String, choice: FlowStageChoice) async throws
        -> StoredReview
}

/// Git operations on the project checkout.
@MainActor
public protocol FlowWorkspace: AnyObject {
    func makePlannerWorktree(base: String) async throws -> String
    func removePlannerWorktree(_ path: String) async
    func diffStat(base: String, worktree: String) async -> String
    func headCommit() async throws -> String
    func isDirty() async -> Bool
}
