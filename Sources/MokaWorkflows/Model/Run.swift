import Foundation
import MokaAgents
import MokaTasks

public enum NodeState: String, Codable, Sendable { case pending, running, needsUser, done, failed, skipped, interrupted, cancelled }

public enum NeedsUserReason: String, Codable, Sendable {
    case sessionWaiting, approval, questions, loopCap, nothingToReview
    /// A review found nothing blocking but did not read every changed file: only the user can let it count as approved.
    case reviewIncomplete
}

public enum RunStatus: Codable, Equatable, Sendable {
    case running
    case needsUser(NeedsUserReason)
    case paused(String?)
    case completed
    /// Finish pushed the work and opened a pull/merge request (its URL): the run waits for it to be merged or closed.
    case inReview(String)
    case failed(String)
    case stopped
    case finished(String)

    private enum CodingKeys: String, CodingKey { case kind, value }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "running": self = .running
        case "needsUser": self = .needsUser(try c.decode(NeedsUserReason.self, forKey: .value))
        case "paused": self = .paused(try c.decodeIfPresent(String.self, forKey: .value))
        case "completed": self = .completed
        case "inReview": self = .inReview(try c.decode(String.self, forKey: .value))
        case "failed": self = .failed(try c.decode(String.self, forKey: .value))
        case "stopped": self = .stopped
        case "finished": self = .finished(try c.decode(String.self, forKey: .value))
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "Unknown run status \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .running: try c.encode("running", forKey: .kind)
        case .needsUser(let n): try c.encode("needsUser", forKey: .kind); try c.encode(n, forKey: .value)
        case .paused(let s): try c.encode("paused", forKey: .kind); try c.encodeIfPresent(s, forKey: .value)
        case .completed: try c.encode("completed", forKey: .kind)
        case .inReview(let url): try c.encode("inReview", forKey: .kind); try c.encode(url, forKey: .value)
        case .failed(let s): try c.encode("failed", forKey: .kind); try c.encode(s, forKey: .value)
        case .stopped: try c.encode("stopped", forKey: .kind)
        case .finished(let s): try c.encode("finished", forKey: .kind); try c.encode(s, forKey: .value)
        }
    }
}

/// One of a question's suggested answers: a short label, what choosing it means, and whether the step recommends it.
public struct QuestionOption: Codable, Equatable, Sendable {
    public var label: String
    public var detail: String
    public var recommended: Bool

    public init(label: String, detail: String = "", recommended: Bool = false) {
        self.label = label; self.detail = detail; self.recommended = recommended
    }

    private enum CodingKeys: String, CodingKey { case label, detail, recommended }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        label = try c.decode(String.self, forKey: .label)
        detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
        recommended = try c.decodeIfPresent(Bool.self, forKey: .recommended) ?? false
    }
}

/// A step's clarifying question: what it asks, what the answer decides (`why`), the answers it suggests, and its
/// guess (the recommended option, sent when the user gives no answer). `answer` is the user's: an option's label, their
/// own text, or, when `askedBack`, a question of theirs for the step.
public struct WorkflowQuestion: Codable, Equatable, Sendable {
    public var text: String
    public var why: String
    public var options: [QuestionOption]
    public var guess: String
    public var answer: String?
    public var askedBack: Bool

    public init(text: String, guess: String, answer: String? = nil, why: String = "", options: [QuestionOption]? = nil,
                askedBack: Bool = false) {
        self.text = text; self.guess = guess; self.answer = answer; self.why = why; self.askedBack = askedBack
        self.options = options ?? (guess.isEmpty ? [] : [QuestionOption(label: guess, recommended: true)])
    }

    /// The option to start from: the recommended one, else the first.
    public var recommendedIndex: Int? { options.firstIndex { $0.recommended } ?? (options.isEmpty ? nil : 0) }

    private enum CodingKeys: String, CodingKey { case text, why, options, guess, answer, askedBack }
    /// Questions saved before options existed have only a guess: it becomes the one, recommended, option.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decode(String.self, forKey: .text)
        guess = try c.decodeIfPresent(String.self, forKey: .guess) ?? ""
        answer = try c.decodeIfPresent(String.self, forKey: .answer)
        why = try c.decodeIfPresent(String.self, forKey: .why) ?? ""
        askedBack = try c.decodeIfPresent(Bool.self, forKey: .askedBack) ?? false
        options = try c.decodeIfPresent([QuestionOption].self, forKey: .options)
            ?? (guess.isEmpty ? [] : [QuestionOption(label: guess, recommended: true)])
    }
}

/// The user's answer to one question: the step's guess, their own text (an option's label or what they wrote), or a
/// question of theirs back to the step.
public enum QuestionAnswer: Equatable, Sendable {
    case guess
    case text(String)
    case askBack(String)
}

/// An answered round of a step's questions, with the note the step wrote before them (its answers to the user's
/// questions back, for one).
public struct QuestionRound: Codable, Equatable, Sendable {
    public var note: String?
    public var questions: [WorkflowQuestion]

    public init(note: String? = nil, questions: [WorkflowQuestion]) { self.note = note; self.questions = questions }
}

public struct NodeExecution: Codable, Equatable, Sendable {
    public var key: String
    public var nodeID: String
    public var state: NodeState = .pending
    public var needs: NeedsUserReason?
    public var sessionID: UUID?
    public var launchedAt: Date?
    public var startedAt: Date?
    public var endedAt: Date?
    public var verdict: Verdict?
    public var hasOutput = false
    public var error: String?
    public var reviewKey: String?
    /// Command executions: the exit code, and whether the command was killed at its timeout.
    public var exitCode: Int32?
    public var timedOut = false
    /// A step that ran its command instead of an agent: its output is the digest, its full output stored apart.
    public var ranCommand = false
    /// Repeat executions: the current pass and the passes the user added after the cap.
    public var pass: Int?
    public var extraPasses = 0
    /// Steps that asked clarifying questions: the questions with the user's answers, whether the user answered them
    /// (a re-walk sends the answers) and whether they were sent to the step's session (a re-walk reconciles that turn).
    public var questions: [WorkflowQuestion]?
    public var answered = false
    public var answersSent = false
    /// The current round's note (what the step wrote before its questions), the rounds answered before it, and whether
    /// the user lets the step ask another round after these answers.
    public var questionsNote: String?
    public var questionRounds: [QuestionRound] = []
    public var followUps = true
    public var continuedByUser = false
    /// Approval gates: whether the revisions the gate asks about are stored (a re-walk asks again without storing
    /// more), and the user's requested changes until the revise turn has made them. While that turn runs, `sessionID`
    /// is the session it went to.
    public var asked = false
    public var pendingFeedback: String?
    /// A turn sent to a session that already had one (a continued step's pass, a step's answers): the session's last
    /// agent reply before the send ("" when it had none). Reconciling the turn after a quit takes an idle session's
    /// reply only when it differs: the same reply means the prompt never reached the session.
    public var replyBaseline: String?
    /// Approval gates: passage comments the user has written but not sent yet; nil when there are none.
    public var draftComments: [GateComment]?
    /// A review's tokens, as its agent last reported them (a review runs in the review engine, not a session).
    public var tokens: TokenUsage?
    /// Approval gates reviewed in a draft PR: its URL, the reviews it already had when this round was pushed (they do
    /// not answer the round) and when the round opened (comments before it are not this round's).
    public var specPR: String?
    public var specSeenReviews: [String]?
    public var specRoundStart: Date?
    /// When the gate's round in the draft PR was answered with changes (in Moka or from the PR): reviews and comments
    /// after it were not acted on, so the next round counts them.
    public var specAnsweredAt: Date?
    /// A failed step being retried in the session it failed in, which knows the work so far: `pending` until it is sent
    /// on, then `sent`, so a second Retry starts afresh instead of failing in the same session for good.
    public var sessionRetry: SessionRetry?
    /// Repeats waiting at their cap before their last pass: the pass changed nothing, so another would come out the same.
    public var changedNothing: Bool?
    /// Approval gates of a run reviewed in a draft PR: why the latest revision could not be published there, while it
    /// is not (Retry publishes it again); nil once it is.
    public var specPublishError: String?

    public init(key: String, nodeID: String, state: NodeState = .pending, needs: NeedsUserReason? = nil,
                sessionID: UUID? = nil, launchedAt: Date? = nil, startedAt: Date? = nil, endedAt: Date? = nil,
                verdict: Verdict? = nil, hasOutput: Bool = false, error: String? = nil, reviewKey: String? = nil,
                exitCode: Int32? = nil, timedOut: Bool = false, pass: Int? = nil, extraPasses: Int = 0,
                questions: [WorkflowQuestion]? = nil, answered: Bool = false, answersSent: Bool = false,
                continuedByUser: Bool = false, asked: Bool = false, pendingFeedback: String? = nil) {
        self.key = key; self.nodeID = nodeID; self.state = state; self.needs = needs; self.sessionID = sessionID
        self.launchedAt = launchedAt; self.startedAt = startedAt; self.endedAt = endedAt; self.verdict = verdict
        self.hasOutput = hasOutput; self.error = error; self.reviewKey = reviewKey; self.exitCode = exitCode
        self.timedOut = timedOut; self.pass = pass; self.extraPasses = extraPasses; self.questions = questions
        self.answered = answered; self.answersSent = answersSent
        self.continuedByUser = continuedByUser; self.asked = asked; self.pendingFeedback = pendingFeedback
    }

    /// Fields with a default may be missing (a run saved before they existed).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        nodeID = try c.decode(String.self, forKey: .nodeID)
        state = try c.decodeIfPresent(NodeState.self, forKey: .state) ?? .pending
        needs = try c.decodeIfPresent(NeedsUserReason.self, forKey: .needs)
        sessionID = try c.decodeIfPresent(UUID.self, forKey: .sessionID)
        launchedAt = try c.decodeIfPresent(Date.self, forKey: .launchedAt)
        startedAt = try c.decodeIfPresent(Date.self, forKey: .startedAt)
        endedAt = try c.decodeIfPresent(Date.self, forKey: .endedAt)
        verdict = try c.decodeIfPresent(Verdict.self, forKey: .verdict)
        hasOutput = try c.decodeIfPresent(Bool.self, forKey: .hasOutput) ?? false
        error = try c.decodeIfPresent(String.self, forKey: .error)
        reviewKey = try c.decodeIfPresent(String.self, forKey: .reviewKey)
        exitCode = try c.decodeIfPresent(Int32.self, forKey: .exitCode)
        timedOut = try c.decodeIfPresent(Bool.self, forKey: .timedOut) ?? false
        ranCommand = try c.decodeIfPresent(Bool.self, forKey: .ranCommand) ?? false
        pass = try c.decodeIfPresent(Int.self, forKey: .pass)
        extraPasses = try c.decodeIfPresent(Int.self, forKey: .extraPasses) ?? 0
        questions = try c.decodeIfPresent([WorkflowQuestion].self, forKey: .questions)
        answered = try c.decodeIfPresent(Bool.self, forKey: .answered) ?? false
        answersSent = try c.decodeIfPresent(Bool.self, forKey: .answersSent) ?? false
        questionsNote = try c.decodeIfPresent(String.self, forKey: .questionsNote)
        questionRounds = try c.decodeIfPresent([QuestionRound].self, forKey: .questionRounds) ?? []
        followUps = try c.decodeIfPresent(Bool.self, forKey: .followUps) ?? true
        continuedByUser = try c.decodeIfPresent(Bool.self, forKey: .continuedByUser) ?? false
        asked = try c.decodeIfPresent(Bool.self, forKey: .asked) ?? false
        pendingFeedback = try c.decodeIfPresent(String.self, forKey: .pendingFeedback)
        replyBaseline = try c.decodeIfPresent(String.self, forKey: .replyBaseline)
        tokens = try c.decodeIfPresent(TokenUsage.self, forKey: .tokens)
        draftComments = try c.decodeIfPresent([GateComment].self, forKey: .draftComments)
        specPR = try c.decodeIfPresent(String.self, forKey: .specPR)
        specSeenReviews = try c.decodeIfPresent([String].self, forKey: .specSeenReviews)
        specRoundStart = try c.decodeIfPresent(Date.self, forKey: .specRoundStart)
        specAnsweredAt = try c.decodeIfPresent(Date.self, forKey: .specAnsweredAt)
        specPublishError = try c.decodeIfPresent(String.self, forKey: .specPublishError)
        sessionRetry = try c.decodeIfPresent(SessionRetry.self, forKey: .sessionRetry)
        changedNothing = try c.decodeIfPresent(Bool.self, forKey: .changedNothing)
    }
}

extension WorkflowRun {
    /// "verify did not pass": the checks a completed run ended on; nil when they all passed.
    public var unresolvedText: String? {
        guard let open = unresolved, !open.isEmpty else { return nil }
        return open.map { recipe.node($0)?.displayTitle ?? $0 }.joined(separator: ", ") + " did not pass"
    }
}

public enum SessionRetry: String, Codable, Sendable { case pending, sent }

/// A comment on a passage of an artifact at an approval gate: the artifact's name as the gate lists it, the exact
/// text the user selected, and what they said about it.
public struct GateComment: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var artifact: String
    public var quote: String
    public var text: String

    public init(id: UUID = UUID(), artifact: String, quote: String, text: String) {
        self.id = id; self.artifact = artifact; self.quote = quote; self.text = text
    }
}

public struct ApprovalRecord: Codable, Equatable, Sendable {
    public var artifact: String
    public var sha256: String
    public var revision: Int
    public var approvedAt: Date

    public init(artifact: String, sha256: String, revision: Int, approvedAt: Date) {
        self.artifact = artifact; self.sha256 = sha256; self.revision = revision; self.approvedAt = approvedAt
    }
}

public struct RunEvent: Codable, Equatable, Sendable {
    public var at: Date
    public var text: String
    /// info | ok | warn | error
    public var level: String

    public init(at: Date, text: String, level: String) {
        self.at = at; self.text = text; self.level = level
    }
}

public struct WorkflowRun: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var title: String
    public var slug: String
    public var recipe: WorkflowRecipe
    public var recipeText: String
    public var recipeScope: WorkflowScope
    public var inputs: [String: String]
    /// Role id → resolved agent, and `"step:<id>"` → agent for a step with its own profile or model.
    public var agents: [String: ResolvedAgent]
    public var baseCommit: String
    public var branch: String?
    public var worktree: String?
    public var anchorSession: UUID?
    public var taskOrigin: TaskOrigin?
    public var createdAt: Date
    public var updatedAt: Date
    public var status: RunStatus
    public var executions: [String: NodeExecution]
    /// Node id → key of its latest completed execution.
    public var latest: [String: String]
    /// Artifact name → rendered path.
    public var artifacts: [String: String]
    public var approvals: [ApprovalRecord]
    /// Step id → session, for `continueSession`.
    public var stepSessions: [String: UUID]
    /// Artifact → number of approval revisions.
    public var revisions: [String: Int]
    public var events: [RunEvent]
    /// Role id → the role as it was at launch, for every role the recipe uses: editing or deleting a role later does
    /// not change the run. Nil for runs saved before roles were snapshotted (they read the library's roles).
    public var roles: [String: WorkflowRole]?
    /// Whether the run's worktree may be unwritable: set before the runner takes write permission away, cleared once
    /// it is given back. A relaunch reads it to know which worktrees to restore. Nil for runs saved before it existed
    /// (unknown).
    public var worktreeProtected: Bool?
    /// Whether the run's approval gates are reviewed in a draft pull/merge request (chosen at launch). Nil for runs
    /// saved before it existed (local).
    public var specReviewInPR: Bool?
    /// How review feedback on the run's request is fixed (chosen at launch; given to the anchor when the run enters
    /// review). Nil for runs saved before it existed (Prepare).
    public var fixMode: FixMode?
    /// The session review rounds go to when the run's coder session is gone (started by the first such round).
    public var fixSession: UUID?
    /// Every session review rounds started (the coder's replacement, the checks): deleted with the run.
    public var fixSessions: [UUID]?
    /// The project values captured at launch (`{{project.testCommand}}`), so a resumed run uses what it started with.
    /// Nil for runs saved before it existed (read as empty).
    public var project: [String: String]?
    /// The checks a completed run ended on without passing, as node ids: it can be finished, but the user is told.
    public var unresolved: [String]?

    public init(id: UUID = UUID(), title: String, slug: String, recipe: WorkflowRecipe, recipeText: String,
                recipeScope: WorkflowScope, inputs: [String: String], agents: [String: ResolvedAgent],
                baseCommit: String, branch: String? = nil, worktree: String? = nil, anchorSession: UUID? = nil,
                taskOrigin: TaskOrigin? = nil, createdAt: Date, updatedAt: Date, status: RunStatus,
                executions: [String: NodeExecution] = [:], latest: [String: String] = [:],
                artifacts: [String: String] = [:], approvals: [ApprovalRecord] = [],
                stepSessions: [String: UUID] = [:], revisions: [String: Int] = [:], events: [RunEvent] = [],
                roles: [String: WorkflowRole]? = nil, worktreeProtected: Bool? = nil, specReviewInPR: Bool? = nil) {
        self.id = id; self.title = title; self.slug = slug; self.recipe = recipe; self.recipeText = recipeText
        self.recipeScope = recipeScope; self.inputs = inputs; self.agents = agents; self.baseCommit = baseCommit
        self.branch = branch; self.worktree = worktree; self.anchorSession = anchorSession
        self.taskOrigin = taskOrigin; self.createdAt = createdAt; self.updatedAt = updatedAt; self.status = status
        self.executions = executions; self.latest = latest; self.artifacts = artifacts; self.approvals = approvals
        self.stepSessions = stepSessions; self.revisions = revisions; self.events = events
        self.roles = roles; self.worktreeProtected = worktreeProtected; self.specReviewInPR = specReviewInPR
    }

    /// The run's identity, recipe and status are required; collections and fields added later may be missing (a run
    /// saved before they existed), so a schema addition never hides an older run. Encoding is synthesized.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        slug = try c.decode(String.self, forKey: .slug)
        recipe = try c.decode(WorkflowRecipe.self, forKey: .recipe)
        recipeText = try c.decodeIfPresent(String.self, forKey: .recipeText) ?? ""
        recipeScope = try c.decode(WorkflowScope.self, forKey: .recipeScope)
        inputs = try c.decodeIfPresent([String: String].self, forKey: .inputs) ?? [:]
        agents = try c.decodeIfPresent([String: ResolvedAgent].self, forKey: .agents) ?? [:]
        baseCommit = try c.decode(String.self, forKey: .baseCommit)
        branch = try c.decodeIfPresent(String.self, forKey: .branch)
        worktree = try c.decodeIfPresent(String.self, forKey: .worktree)
        anchorSession = try c.decodeIfPresent(UUID.self, forKey: .anchorSession)
        taskOrigin = try c.decodeIfPresent(TaskOrigin.self, forKey: .taskOrigin)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
        status = try c.decode(RunStatus.self, forKey: .status)
        executions = try c.decodeIfPresent([String: NodeExecution].self, forKey: .executions) ?? [:]
        latest = try c.decodeIfPresent([String: String].self, forKey: .latest) ?? [:]
        artifacts = try c.decodeIfPresent([String: String].self, forKey: .artifacts) ?? [:]
        approvals = try c.decodeIfPresent([ApprovalRecord].self, forKey: .approvals) ?? []
        stepSessions = try c.decodeIfPresent([String: UUID].self, forKey: .stepSessions) ?? [:]
        revisions = try c.decodeIfPresent([String: Int].self, forKey: .revisions) ?? [:]
        events = try c.decodeIfPresent([RunEvent].self, forKey: .events) ?? []
        roles = try c.decodeIfPresent([String: WorkflowRole].self, forKey: .roles)
        worktreeProtected = try c.decodeIfPresent(Bool.self, forKey: .worktreeProtected)
        specReviewInPR = try c.decodeIfPresent(Bool.self, forKey: .specReviewInPR)
        fixMode = try c.decodeIfPresent(FixMode.self, forKey: .fixMode)
        fixSession = try c.decodeIfPresent(UUID.self, forKey: .fixSession)
        fixSessions = try c.decodeIfPresent([UUID].self, forKey: .fixSessions)
        project = try c.decodeIfPresent([String: String].self, forKey: .project)
    }
}

public struct LaunchRequest: Sendable {
    public var recipe: WorkflowRecipe
    public var recipeText: String
    public var scope: WorkflowScope
    public var title: String
    public var inputs: [String: String]
    public var agents: [String: ResolvedAgent]
    public var taskOrigin: TaskOrigin?
    /// Review the run's approval gates in a draft pull/merge request.
    public var specReviewInPR: Bool
    /// How review feedback on the run's request will be fixed.
    public var fixMode: FixMode

    public init(recipe: WorkflowRecipe, recipeText: String, scope: WorkflowScope, title: String,
                inputs: [String: String], agents: [String: ResolvedAgent], taskOrigin: TaskOrigin? = nil,
                specReviewInPR: Bool = false, fixMode: FixMode = .prepare) {
        self.recipe = recipe; self.recipeText = recipeText; self.scope = scope; self.title = title
        self.inputs = inputs; self.agents = agents; self.taskOrigin = taskOrigin; self.specReviewInPR = specReviewInPR
        self.fixMode = fixMode
    }
}
