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
    /// Every agent message of the session's last turn (since the last user prompt), oldest first.
    func agentReplies(_ id: UUID) -> [String]
    /// The session's last error as its transcript reports it (agent exit, refused prompt …); nil when none.
    func lastError(_ id: UUID) -> String?
    /// The session currently answering for a logical session id: a Xal fix round runs in a new session.
    func currentSession(_ id: UUID) -> UUID
    /// The model the session's agent reports it is using (nil until connected or when it reports none).
    func currentModel(_ id: UUID) -> String?
    /// Token counts the session's agent reported for its latest turn; nil when it reported none. Resolves the
    /// session answering for `id` now (a Xal fix round runs in a new session).
    func turnUsage(_ id: UUID) -> TokenUsage?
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
    /// `onProgress` receives the engine's progress text ("Analyzing batch 2 of 4") while the review runs.
    /// `onUsage` receives the token counts the review agent reported so far, after every prompt, so they are kept
    /// even when the review fails or is interrupted.
    func review(key: String, title: String, base: String, worktree: String, choice: FlowStageChoice,
                onProgress: @escaping @MainActor (String) -> Void,
                onUsage: @escaping @MainActor (TokenUsage) -> Void) async throws -> StoredReview
    /// Drops the stored reviews of a deleted flow (keys `flow|<id>|*`).
    func removeReviews(flowID: UUID)
}

/// A file the coder changed, against the flow's base commit.
public struct FlowChangedFile: Equatable, Sendable {
    /// "A" added (or untracked), "M" modified, "D" deleted.
    public var status: String
    /// Relative to the worktree.
    public var path: String
    public var additions: Int
    public var deletions: Int
    public init(status: String, path: String, additions: Int, deletions: Int) {
        self.status = status; self.path = path; self.additions = additions; self.deletions = deletions
    }
}

/// Git operations on the project checkout.
@MainActor
public protocol FlowWorkspace: AnyObject {
    func makePlannerWorktree(base: String) async throws -> String
    func removePlannerWorktree(_ path: String) async
    func diffStat(base: String, worktree: String) async -> String
    /// The files changed in `worktree` against `base` (committed, uncommitted and untracked).
    func changedFiles(base: String, worktree: String) async -> [FlowChangedFile]
    /// A changed file's text at `base` and in the worktree ("" where it does not exist).
    func fileVersions(base: String, worktree: String, path: String) async -> (old: String, new: String)
    func headCommit() async throws -> String
    func isDirty() async -> Bool
}
