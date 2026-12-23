import Foundation
@_exported import MokaCore
import MokaGit
import MokaTasks
import MokaReview

public enum SessionStatus: String, Codable, Sendable {
    case starting, working, needsApproval, asking, needsInput, idle, doneUnreviewed, done, failed

    /// `needsInput`: the turn ended on a question for the user (see `replyAsksUser`), so it waits for a reply.
    /// `asking`: the running turn waits on a question the agent asked with options (see `QuestionForm`).
    public var needsUser: Bool { self == .needsApproval || self == .asking || self == .needsInput }
    /// A turn is running (or about to): it can be stopped and new messages queue behind it. A session that
    /// asked a question has no turn running, so `needsInput` is not active.
    public var isActive: Bool { self == .starting || self == .working || waitsInTurn }
    /// The running turn is held until the user answers.
    public var waitsInTurn: Bool { self == .needsApproval || self == .asking }
}

/// Which part of Moka started a session: the Agents tool itself, or a stage of a flow, or a step of a workflow.
public enum SessionOrigin: String, Codable, Hashable, Sendable, CaseIterable {
    case agents
    case flow
    case workflow
}

public enum FinishState: Codable, Hashable, Sendable {
    case none, mrOpened(String), merged, discarded
}

/// A PR/MR Moka opened for a session and watches until it is merged or closed.
public struct SessionPullRequest: Codable, Hashable, Sendable {
    public var url: String
    public var number: Int
    /// What the watcher last saw; nil until the first poll.
    public var status: PullRequestStatus?
    public var lastPolled: Date?
    public var lastError: String?
    /// False once the PR is merged or closed, or the user stopped watching it.
    public var watching: Bool
    /// True while the request is the draft holding a workflow run's spec for review; Finish marks it ready (and clears
    /// this) once the code is in.
    public var specDraft: Bool?

    // Review fix rounds (all optional: records saved before them still decode).
    /// nil means Prepare; see `mode`.
    public var fixMode: FixMode?
    /// Items that came in and wait for the next round.
    public var inbox: [FixItem]?
    /// Ids of every item already seen (in a round, in the inbox, or present at the first sighting); nil until then.
    public var seenItems: [String]?
    /// When the last loose comment came in, for the quiet period.
    public var quietSince: Date?
    /// The current or last round.
    public var round: FixRound?
    /// Rounds run so far, for numbering.
    public var roundCount: Int?
    /// Automatic rounds since the user last acted (a push, a send, a mode change).
    public var autoRounds: Int?
    /// Signatures of the checks the last automatic round fixed (`FixInbox.signature`).
    public var lastAutoFailures: [String]?
    /// Why the session needs the user about its review fixes; nil when it doesn't.
    public var attention: String?
    /// Replies the agent drafted, waiting for the user to send, edit or skip them.
    public var replies: [FixReply]?

    public var mode: FixMode { fixMode ?? .prepare }

    public init(url: String, number: Int, status: PullRequestStatus? = nil, lastPolled: Date? = nil,
                lastError: String? = nil, watching: Bool = true, specDraft: Bool? = nil) {
        self.url = url; self.number = number; self.status = status; self.lastPolled = lastPolled
        self.lastError = lastError; self.watching = watching; self.specDraft = specDraft
    }
}

public enum ReviewPhase: Equatable, Sendable { case inReview, merged, closed }

public struct DiffStat: Codable, Hashable, Sendable {
    public var added: Int
    public var removed: Int
    public var files: Int
    public init(added: Int, removed: Int, files: Int) { self.added = added; self.removed = removed; self.files = files }
}

public struct AgentSessionRecord: Codable, Identifiable, Hashable, Sendable {
    /// A conversation hosted outside a Git workspace, without file review or a finish workflow.
    public var conversationOnly: Bool?
    public var id: UUID
    public var title: String
    enum FirstMessageTitle: String, Codable { case useMessage, keepName }
    /// A pending first message, including how to title the session when it arrives.
    var firstMessageTitle: FirstMessageTitle?
    public var profileID: String
    public var worktreePath: String
    public var branch: String
    public var baseBranch: String
    public var createdAt: Date
    public var lastActivity: Date
    public var status: SessionStatus
    public var agentSessionID: String?
    public var finish: FinishState
    public var unread: Bool
    public var reviewed: Bool
    public var interrupted: Bool
    public var diffStat: DiffStat?
    public var taskOrigin: TaskOrigin?
    /// Where the session was started from. nil on records from before this was stored: treated as an Agents session.
    public var startedFrom: SessionOrigin?
    /// The part of Moka that started the session (`.agents` for records stored before `startedFrom` existed).
    public var origin: SessionOrigin { startedFrom ?? .agents }
    /// A read-only session (flow planner): the client refuses writes and auto-answers permissions. nil = false.
    public var readOnly: Bool?
    /// Spend reported by the agent (`usage_update` cost, USD); nil when the agent reports none.
    public var costUSD: Double?
    /// Token counts the agent reported for the session so far; nil when it never reported any.
    public var tokenUsage: TokenUsage?
    /// The last cumulative token snapshot the agent reported (`usage_update`), the baseline per-turn counts are
    /// taken from; nil when it reports no token counts.
    public var reportedTokens: TokenUsage?
    /// Context-window occupancy the agent last reported; a separate metric that never adds to `tokenUsage`.
    public var contextUsage: ContextUsage?
    /// How the session's last turn ended; nil while one runs, after one that failed, and on older records.
    var lastStop: StopReason?
    /// The account's usage limit broke off the last turn: when it resets, if the agent said it.
    public var limitResetsAt: Date?
    /// Moka goes on with that turn by itself at this time. The session reads `starting` until then.
    public var waitsUntil: Date?
    /// Set once the worktree was removed after finishing (the record stays as history). Optional so older stores decode.
    var worktreeGone: Bool?
    public var worktreeRemoved: Bool { worktreeGone ?? false }
    /// Relative paths Moka copied into the worktree at setup (.env, auth.json ...): the developer's real credentials.
    /// nil on records from before this was stored: fall back to the `worktreeCopyFiles` patterns.
    var copiedPaths: [String]?
    /// Git blob ids of the copied credential files (non-empty ones). nil on older records: derived from the project root.
    var copiedBlobs: [String]?
    /// Copied files whose content could not be hashed (e.g. a required filter is missing): checked by path name and secret values only.
    var copiedUnhashable: [String]?
    /// True until the session's first prompt is sent: that prompt gets the project-instructions block.
    /// nil on records from before this existed: never inject into them.
    public var instructionsPending: Bool?
    /// The PR/MR Finish opened for this session, while Moka follows it to its merge. nil: none, or finished before this existed.
    public var pr: SessionPullRequest?
    /// The commit the session's branch started from (isolated sessions). nil on older records.
    public var baseCommit: String?
    /// The last commit Moka pushed or saved for the session's branch.
    public var tipCommit: String?
    /// The files changed from `baseCommit` to `tipCommit`, cached once read (the worktree may be gone).
    public var historyFiles: [HistoryFile]?

    /// Where the session's PR stands; nil without a tracked PR.
    public var reviewPhase: ReviewPhase? {
        guard let pr else { return nil }
        switch pr.status?.state {
        case .merged: return .merged
        case .closed: return .closed
        case .open, nil: return .inReview
        }
    }

    public init(id: UUID = UUID(), title: String, profileID: String, worktreePath: String, branch: String,
                baseBranch: String, createdAt: Date = Date(),
                status: SessionStatus = .starting, agentSessionID: String? = nil, finish: FinishState = .none,
                unread: Bool = false, reviewed: Bool = false, interrupted: Bool = false, diffStat: DiffStat? = nil) {
        self.id = id; self.title = title; self.profileID = profileID; self.worktreePath = worktreePath
        self.branch = branch; self.baseBranch = baseBranch; self.createdAt = createdAt; self.lastActivity = createdAt
        self.status = status; self.agentSessionID = agentSessionID; self.finish = finish
        self.unread = unread; self.reviewed = reviewed; self.interrupted = interrupted; self.diffStat = diffStat
        self.taskOrigin = nil
    }
}

public enum BranchNaming {
    public static func slug(_ title: String) -> String {
        var out = ""
        var lastDash = true
        for ch in title.lowercased() {
            if ch.isASCII, ch.isLetter || ch.isNumber { out.append(ch); lastDash = false }
            else if !lastDash { out.append("-"); lastDash = true }
        }
        var s = String(out.prefix(40))
        while s.hasSuffix("-") { s.removeLast() }
        return s.isEmpty ? "session" : s
    }

    public static func branch(for title: String, existing: Set<String>) -> String {
        let base = "agent/" + slug(title)
        if !existing.contains(base) { return base }
        var n = 2
        while existing.contains("\(base)-\(n)") { n += 1 }
        return "\(base)-\(n)"
    }
}

/// The credential files Moka copied into one session worktree: they are never reviewed, committed or counted as pending.
public struct CopiedFileSet: Sendable {
    var paths: [String]?
    var patterns: [String]
    /// Added by `adding(paths:)`: exact files, and directory prefixes (ending in `/`) whose every file belongs to the set.
    var extraFiles: [String] = []
    var directories: [String] = []
    public static let none = CopiedFileSet(paths: [], patterns: [])
    /// `paths`: the exact files copied (nil on records from before they were stored); `patterns` apply only then.
    public init(paths: [String]?, patterns: [String]) {
        self.paths = paths
        self.patterns = patterns
    }
    public func contains(_ path: String) -> Bool {
        var p = path
        while p.hasPrefix("./") { p.removeFirst(2) }
        if extraFiles.contains(p) || directories.contains(where: { p.hasPrefix($0) }) { return true }
        if let paths { return paths.contains(p) }
        return GitRepository.matchesCopyPattern(p, patterns: patterns)
    }

    /// This set plus these paths. A path ending in `/` stands for everything under that directory.
    public func adding(paths extra: [String]) -> CopiedFileSet {
        var set = self
        for e in extra {
            if e.hasSuffix("/") { set.directories.append(e) } else { set.extraFiles.append(e) }
        }
        return set
    }
}
