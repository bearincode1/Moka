import Foundation
import IDEmAgents
import IDEmCore
import IDEmTasks

public enum FlowStageKind: String, Codable, Sendable { case plan, code, review }
public enum FlowStageState: String, Codable, Sendable { case pending, running, needsUser, done, failed, interrupted }
public enum FlowNeedsUser: String, Codable, Sendable { case questions, specApproval, roundLimit, nothingToReview, agentWaiting }

public enum FlowStatus: Codable, Equatable, Sendable {
    case planning
    case needsUser(FlowNeedsUser)
    case paused
    case coding
    case reviewing
    case passed
    case finished(String)
    case stopped
    case failed(String)

    private enum CodingKeys: String, CodingKey { case kind, value }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "planning": self = .planning
        case "needsUser": self = .needsUser(try c.decode(FlowNeedsUser.self, forKey: .value))
        case "paused": self = .paused
        case "coding": self = .coding
        case "reviewing": self = .reviewing
        case "passed": self = .passed
        case "finished": self = .finished(try c.decode(String.self, forKey: .value))
        case "stopped": self = .stopped
        case "failed": self = .failed(try c.decode(String.self, forKey: .value))
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "Unknown flow status \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .planning: try c.encode("planning", forKey: .kind)
        case .needsUser(let n): try c.encode("needsUser", forKey: .kind); try c.encode(n, forKey: .value)
        case .paused: try c.encode("paused", forKey: .kind)
        case .coding: try c.encode("coding", forKey: .kind)
        case .reviewing: try c.encode("reviewing", forKey: .kind)
        case .passed: try c.encode("passed", forKey: .kind)
        case .finished(let s): try c.encode("finished", forKey: .kind); try c.encode(s, forKey: .value)
        case .stopped: try c.encode("stopped", forKey: .kind)
        case .failed(let s): try c.encode("failed", forKey: .kind); try c.encode(s, forKey: .value)
        }
    }
}

public struct FlowQuestion: Codable, Equatable, Sendable {
    public var text: String
    public var guess: String
    public var answer: String?
    public init(text: String, guess: String, answer: String? = nil) {
        self.text = text; self.guess = guess; self.answer = answer
    }
}

public struct FlowReviewRound: Codable, Equatable, Sendable {
    public var key: String
    public var blocking: Int
    public var advisory: Int
    public var sentBack: Bool
    public init(key: String, blocking: Int, advisory: Int, sentBack: Bool) {
        self.key = key; self.blocking = blocking; self.advisory = advisory; self.sentBack = sentBack
    }
}

public struct FlowStage: Codable, Equatable, Sendable {
    public var kind: FlowStageKind
    public var choice: FlowStageChoice
    public var sessionID: UUID?
    public var state: FlowStageState
    public var startedAt: Date?
    public var endedAt: Date?
    public var rounds: [FlowReviewRound]
    /// Every turn (Plan, Code) or review attempt (Review) the stage has run and the tokens its agent reported.
    public var usage: [FlowUsageEntry]
    public init(kind: FlowStageKind, choice: FlowStageChoice, sessionID: UUID? = nil, state: FlowStageState = .pending,
                startedAt: Date? = nil, endedAt: Date? = nil, rounds: [FlowReviewRound] = [], usage: [FlowUsageEntry] = []) {
        self.kind = kind; self.choice = choice; self.sessionID = sessionID; self.state = state
        self.startedAt = startedAt; self.endedAt = endedAt; self.rounds = rounds; self.usage = usage
    }

    private enum CodingKeys: String, CodingKey { case kind, choice, sessionID, state, startedAt, endedAt, rounds, usage }

    /// `usage` is absent from records saved before token counts were kept, which then read as no entries.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(FlowStageKind.self, forKey: .kind)
        choice = try c.decode(FlowStageChoice.self, forKey: .choice)
        sessionID = try c.decodeIfPresent(UUID.self, forKey: .sessionID)
        state = try c.decode(FlowStageState.self, forKey: .state)
        startedAt = try c.decodeIfPresent(Date.self, forKey: .startedAt)
        endedAt = try c.decodeIfPresent(Date.self, forKey: .endedAt)
        rounds = try c.decodeIfPresent([FlowReviewRound].self, forKey: .rounds) ?? []
        usage = try c.decodeIfPresent([FlowUsageEntry].self, forKey: .usage) ?? []
    }
}

/// One executed turn or review attempt of a stage and the tokens its agent reported.
public struct FlowUsageEntry: Codable, Equatable, Sendable {
    /// Stable identifier of the turn or review attempt: what is reported for it replaces what was there, so the
    /// same work is never counted twice.
    public var id: String
    /// What the agent reported for it; nil when it reported none.
    public var tokens: TokenUsage?
    public init(id: String, tokens: TokenUsage? = nil) { self.id = id; self.tokens = tokens }
}

/// What a stage's, or the whole flow's, reported usage adds up to — and whether it covers all executed work.
public struct FlowUsageTotal: Equatable, Sendable {
    public var input = 0
    public var output = 0
    public var cachedInput = 0
    /// Turns or review attempts that reported counts, and executed ones that reported none.
    public var reported = 0
    public var unreported = 0

    public init() {}

    public var total: Int { TokenCount.adding(input, output) }
    public var executed: Int { reported + unreported }
    /// Nothing has run yet.
    public var isEmpty: Bool { executed == 0 }
    /// Work ran but no agent reported any counts for it.
    public var isUnavailable: Bool { executed > 0 && reported == 0 }
    /// Counts exist but cover only some of the executed work.
    public var isPartial: Bool { reported > 0 && unreported > 0 }

    /// Counts come from agent reports, so they saturate rather than trap on overflow.
    mutating func add(_ tokens: TokenUsage) {
        input = TokenCount.adding(input, tokens.input); output = TokenCount.adding(output, tokens.output)
        cachedInput = TokenCount.adding(cachedInput, tokens.cachedInput)
    }
    mutating func merge(_ other: FlowUsageTotal) {
        input = TokenCount.adding(input, other.input); output = TokenCount.adding(output, other.output)
        cachedInput = TokenCount.adding(cachedInput, other.cachedInput)
        reported += other.reported; unreported += other.unreported
    }
}

public struct FlowEvent: Codable, Equatable, Sendable {
    public var at: Date
    public var text: String
    /// "info" | "ok" | "warn" | "error"
    public var level: String
    public init(at: Date, text: String, level: String) { self.at = at; self.text = text; self.level = level }
}

public struct Flow: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var title: String
    public var task: String
    public var taskOrigin: TaskOrigin?
    public var baseCommit: String
    public var createdAt: Date
    public var updatedAt: Date
    public var status: FlowStatus
    public var maxRounds: Int
    public var pauseBetweenStages: Bool
    public var stages: [FlowStage]
    public var questions: [FlowQuestion]
    public var specVersions: Int
    public var plannerWorktree: String?
    public var events: [FlowEvent]

    public init(id: UUID = UUID(), title: String, task: String, taskOrigin: TaskOrigin? = nil, baseCommit: String,
                createdAt: Date = Date(), updatedAt: Date = Date(), status: FlowStatus = .planning,
                maxRounds: Int, pauseBetweenStages: Bool, stages: [FlowStage] = [], questions: [FlowQuestion] = [],
                specVersions: Int = 0, plannerWorktree: String? = nil, events: [FlowEvent] = []) {
        self.id = id; self.title = title; self.task = task; self.taskOrigin = taskOrigin; self.baseCommit = baseCommit
        self.createdAt = createdAt; self.updatedAt = updatedAt; self.status = status; self.maxRounds = maxRounds
        self.pauseBetweenStages = pauseBetweenStages; self.stages = stages; self.questions = questions
        self.specVersions = specVersions; self.plannerWorktree = plannerWorktree; self.events = events
    }

    public func stage(_ kind: FlowStageKind) -> FlowStage? { stages.first { $0.kind == kind } }

    public mutating func update(_ kind: FlowStageKind, _ change: (inout FlowStage) -> Void) {
        guard let i = stages.firstIndex(where: { $0.kind == kind }) else { return }
        change(&stages[i])
    }

    /// What the stage's agents reported so far. A stage that ran before usage was recorded counts as one turn
    /// without counts, so an older flow reads as incomplete instead of as a complete zero.
    public func usage(_ kind: FlowStageKind) -> FlowUsageTotal {
        var out = FlowUsageTotal()
        guard let stage = stage(kind) else { return out }
        for entry in stage.usage {
            if let tokens = entry.tokens { out.add(tokens); out.reported += 1 } else { out.unreported += 1 }
        }
        if stage.usage.isEmpty, stage.state != .pending { out.unreported = 1 }
        return out
    }

    /// Plan, Code and Review together.
    public var totalUsage: FlowUsageTotal {
        var out = FlowUsageTotal()
        for kind in [FlowStageKind.plan, .code, .review] { out.merge(usage(kind)) }
        return out
    }
}
