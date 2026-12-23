import Foundation
import MokaAgents
import MokaCodeReview
import MokaCore
import MokaTasks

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
    /// How the session's last turn ended; nil while one runs, when it failed or when that is not known.
    func turnEnd(_ id: UUID) -> StopReason?
    /// When the session goes on by itself after a usage limit broke off its turn; nil while it does not wait for one.
    func waitsUntil(_ id: UUID) -> Date?
    /// Whether the agent did anything on the session's last prompt: it got it, and going on beats starting again.
    func hasWork(_ id: UUID) -> Bool
    /// Ends the agent processes of sessions the run does not need for now; a later prompt starts them again where they
    /// were. A session at work is left alone.
    func release(_ ids: [UUID])
    func cancel(_ id: UUID)
    func close(_ id: UUID)
    /// Called with the session id whenever a session's status changes.
    func onSessionChange(_ f: @escaping (UUID) -> Void)
    /// The run that owned these sessions was deleted: the host drops what it keeps about them (their models).
    func forget(_ ids: [UUID])
    /// What the session's agent reported spending so far, in USD; nil when it reports none.
    func cost(_ id: UUID) -> Double?
    /// The project-instructions block the session's first prompt carried; nil when it carried none.
    func instructions(_ id: UUID) -> InjectedInstructions?
    /// The tokens the session's agent reported in all; nil when it reported none.
    func tokens(_ id: UUID) -> TokenUsage?
}

extension WorkflowSessionHost {
    public func turnEnd(_ id: UUID) -> StopReason? { nil }
    public func hasWork(_ id: UUID) -> Bool { false }
    public func waitsUntil(_ id: UUID) -> Date? { nil }
    public func release(_ ids: [UUID]) {}
    public func forget(_ ids: [UUID]) {}
    public func cost(_ id: UUID) -> Double? { nil }
    public func instructions(_ id: UUID) -> InjectedInstructions? { nil }
    public func tokens(_ id: UUID) -> TokenUsage? { nil }
}

/// A run's spend, as its sessions' agents report it.
/// Tokens reported by some piece of a run's work (sessions, reviews): what they add up to, and how many reported counts
/// and how many did not.
public struct WorkflowUsage: Equatable, Sendable {
    public var tokens = TokenUsage()
    public var reported = 0
    public var unreported = 0
    public init() {}
    public var isEmpty: Bool { reported == 0 && unreported == 0 }
    /// Work ran but none of it reported counts.
    public var isUnavailable: Bool { reported == 0 && unreported > 0 }
    /// Some of the work reported no counts, so the tokens are a lower bound.
    public var isPartial: Bool { reported > 0 && unreported > 0 }
    mutating func add(_ t: TokenUsage?) {
        if let t { tokens = tokens + t; reported += 1 } else { unreported += 1 }
    }
    mutating func add(_ u: WorkflowUsage) { tokens = tokens + u.tokens; reported += u.reported; unreported += u.unreported }
}

public struct WorkflowStepUsage: Equatable, Sendable {
    public var nodeID: String
    public var title: String
    public var usage: WorkflowUsage
}

/// A run's tokens: per step (agent steps and reviews that ran, in recipe order) and in all.
public struct WorkflowRunUsage: Equatable, Sendable {
    public var steps: [WorkflowStepUsage]
    public var total: WorkflowUsage
}

public struct WorkflowRunCost: Equatable, Sendable {
    public var usd: Double
    /// False when some of the run's sessions report no cost: `usd` is then a lower bound.
    public var complete: Bool
}

public struct WorkflowChangedFile: Equatable, Sendable {
    /// "A", "M", "D" or, with `oldPath`, "R".
    public var status: String
    public var path: String
    /// The name a renamed file had.
    public var oldPath: String?
    public var additions: Int
    public var deletions: Int
    /// Git counts no lines in it.
    public var isBinary: Bool

    public init(status: String, path: String, oldPath: String? = nil, additions: Int, deletions: Int, isBinary: Bool = false) {
        self.status = status; self.path = path; self.oldPath = oldPath
        self.additions = additions; self.deletions = deletions; self.isBinary = isBinary
    }
}

@MainActor
public protocol WorkflowGit: AnyObject {
    func headCommit() async throws -> String
    func isDirty() async -> Bool
    func setWritable(_ path: String, _ writable: Bool) async throws
    func changedFiles(base: String, worktree: String) async -> [WorkflowChangedFile]
    func fileVersions(base: String, worktree: String, path: String) async -> (old: String, new: String)
    /// Equal for two moments between which no file of the worktree changed; nil when it cannot be told.
    func fingerprint(worktree: String) async -> String?
}

extension WorkflowGit {
    public func fingerprint(worktree: String) async -> String? { nil }
}

@MainActor
public protocol WorkflowReviewer: AnyObject {
    /// `onUsage`: the review agent's tokens so far (cumulative), whenever it reports them. `brief`: the run's goal,
    /// task, approved specs and the review node's checks; `level`: how picky the review is.
    func review(key: String, title: String, base: String, worktree: String, agent: ResolvedAgent, excludedPaths: [String],
                brief: ReviewBrief, level: ReviewLevel, onUsage: @escaping @MainActor (TokenUsage) -> Void,
                onProgress: @escaping @MainActor (String) -> Void) async throws -> StoredReview
    /// The review stored under `key`, as `review` saved it.
    func storedReview(key: String) -> StoredReview?
    func removeReviews(runID: UUID)
}

/// Publishes a run's spec for review in a draft pull/merge request, for a gate of a run launched with
/// `specReviewInPR`.
@MainActor
public protocol WorkflowSpecPublisher: AnyObject {
    /// Commits the worktree's changes as `message`, pushes the run's branch and opens a draft request, or pushes to
    /// the one already open. Returns its URL and the ids of the reviews it has now (read before pushing), only those
    /// submitted by `seenBefore` when given (the time the gate was answered: later ones were not acted on yet).
    func publishSpec(run: WorkflowRun, title: String, body: String, message: String,
                     seenBefore: Date?) async throws -> (url: String, seen: [String])
}

/// An approval gate waiting on its draft pull/merge request: the reviews in `seen` and comments before `since` belong
/// to earlier rounds.
public struct SpecGate: Equatable, Sendable {
    public var runID: UUID
    public var key: String
    public var url: String
    public var seen: Set<String>
    public var since: Date
    public var artifacts: [String]

    public init(runID: UUID, key: String, url: String, seen: Set<String>, since: Date, artifacts: [String]) {
        self.runID = runID; self.key = key; self.url = url; self.seen = seen; self.since = since; self.artifacts = artifacts
    }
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
