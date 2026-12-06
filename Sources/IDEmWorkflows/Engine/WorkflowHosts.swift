import Foundation
import IDEmAgents
import IDEmCodeReview
import IDEmCore
import IDEmTasks

/// The run's worktree and branch, and the session that anchors them in Agents.
public struct WorkflowWorkspaceInfo: Codable, Equatable, Sendable {
    public var anchorSession: UUID
    public var worktree: String
    public var branch: String

    public init(anchorSession: UUID, worktree: String, branch: String) {
        self.anchorSession = anchorSession; self.worktree = worktree; self.branch = branch
    }
}

/// Agent sessions, as the runner sees them.
@MainActor
public protocol WorkflowSessionHost: AnyObject {
    func createWorkspace(title: String, baseCommit: String, taskOrigin: TaskOrigin?) async throws -> WorkflowWorkspaceInfo
    /// `contextPaths`: worktree-relative paths that pick which file-specific steering rules the first prompt inlines.
    func startSession(title: String, prompt: String, agent: ResolvedAgent, worktree: String, readOnly: Bool,
                      taskOrigin: TaskOrigin?, contextPaths: [String]) async throws -> UUID
    func findSession(title: String, startedAfter: Date) -> UUID?
    func send(_ id: UUID, prompt: String) async
    /// nil when the session no longer exists.
    func status(_ id: UUID) -> SessionStatus?
    /// The agent messages of the session's last turn.
    func agentReplies(_ id: UUID) -> [String]
    /// The user turns queued in the session behind the current one (or waiting for an agent slot).
    func queuedTurns(_ id: UUID) -> Int
    func lastError(_ id: UUID) -> String?
    /// Whether the session's turn was cut short by a quit (Agents marks every session active at quit): an idle session
    /// that was interrupted did not finish its last turn, whatever its replies say.
    func wasInterrupted(_ id: UUID) -> Bool
    func cancel(_ id: UUID)
    func close(_ id: UUID)
    func isXal(_ profileID: String) -> Bool
    /// Called with the session id whenever a session's status changes.
    func onSessionChange(_ f: @escaping (UUID) -> Void)
    /// The session answering for `id` now: a Xal step's latest follow-up session, else `id` itself.
    func currentSession(_ id: UUID) -> UUID
    /// The id the runner knows a session by: the step's first session for any of its Xal follow-ups (superseded ones
    /// included), else `id` itself.
    func logicalSession(_ id: UUID) -> UUID
    /// Every follow-up session that answered for the step's session `id` (Xal), superseded ones included.
    func followUps(of id: UUID) -> [UUID]
    /// The run that owned these sessions was deleted: the host drops what it keeps about them (aliases, models).
    func forget(_ ids: [UUID])
    /// What this very session's agent reported spending so far, in USD (not its follow-ups'); nil when it reports none.
    func cost(_ id: UUID) -> Double?
    /// The project-instructions block the session's first prompt carried; nil when it carried none.
    func instructions(_ id: UUID) -> InjectedInstructions?
}

extension WorkflowSessionHost {
    /// Hosts without follow-up sessions: every session answers for itself.
    public func currentSession(_ id: UUID) -> UUID { id }
    public func logicalSession(_ id: UUID) -> UUID { id }
    public func followUps(of id: UUID) -> [UUID] { [] }
    public func forget(_ ids: [UUID]) {}
    public func cost(_ id: UUID) -> Double? { nil }
    public func instructions(_ id: UUID) -> InjectedInstructions? { nil }
}

/// A run's spend, as its sessions' agents report it.
public struct WorkflowRunCost: Equatable, Sendable {
    public var usd: Double
    /// False when some of the run's sessions report no cost: `usd` is then a lower bound.
    public var complete: Bool
}

public struct WorkflowChangedFile: Equatable, Sendable {
    public var status: String
    public var path: String
    public var additions: Int
    public var deletions: Int

    public init(status: String, path: String, additions: Int, deletions: Int) {
        self.status = status; self.path = path; self.additions = additions; self.deletions = deletions
    }
}

@MainActor
public protocol WorkflowGit: AnyObject {
    func headCommit() async throws -> String
    func isDirty() async -> Bool
    func setWritable(_ path: String, _ writable: Bool) async throws
    func changedFiles(base: String, worktree: String) async -> [WorkflowChangedFile]
    func fileVersions(base: String, worktree: String, path: String) async -> (old: String, new: String)
}

@MainActor
public protocol WorkflowReviewer: AnyObject {
    func review(key: String, title: String, base: String, worktree: String, agent: ResolvedAgent, excludedPaths: [String],
                onProgress: @escaping @MainActor (String) -> Void) async throws -> StoredReview
    /// The review stored under `key`, as `review` saved it.
    func storedReview(key: String) -> StoredReview?
    func removeReviews(runID: UUID)
}

public struct CommandResult: Equatable, Sendable {
    public var exitCode: Int32
    public var output: String
    public var timedOut: Bool

    public init(exitCode: Int32, output: String, timedOut: Bool) {
        self.exitCode = exitCode; self.output = output; self.timedOut = timedOut
    }
}

public protocol WorkflowCommandRunner: Sendable {
    func run(_ command: String, cwd: String, timeoutSec: Int) async -> CommandResult
}
