import AppKit
import Foundation

/// Severity of one finding. `unknown` covers anything the agent sends that Moka does not recognise.
public enum FindingSeverity: String, Codable, Sendable, CaseIterable {
    case critical, high, medium, low, info, unknown

    public init(rawAIValue: String?) {
        let normalized = rawAIValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self = normalized.flatMap { FindingSeverity(rawValue: $0) ?? Self.otherNames[$0] } ?? .unknown
    }

    /// What agents call the severities when they use another scale's words.
    private static let otherNames: [String: FindingSeverity] = [
        "blocker": .critical, "major": .high, "severe": .high, "error": .high, "moderate": .medium, "warning": .medium,
        "minor": .low, "trivial": .low, "nit": .info, "note": .info, "suggestion": .info, "informational": .info,
    ]

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        self.init(rawAIValue: try? c.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }

    public var displayName: String {
        switch self {
        case .critical: return "Critical"
        case .high: return "High"
        case .medium: return "Medium"
        case .low: return "Low"
        case .info: return "Info"
        case .unknown: return "Unscored"
        }
    }

    public var isHigh: Bool { self == .critical || self == .high }

    /// Higher is more serious. A severity nobody understood counts like a low one.
    var rank: Int {
        switch self {
        case .critical: return 4
        case .high: return 3
        case .medium: return 2
        case .low, .unknown: return 1
        case .info: return 0
        }
    }
}

public enum FindingCategory: String, Codable, Sendable, CaseIterable {
    case correctness, security, performance, maintainability, testing, documentation, usability
    /// The change does not cover something its goal (description, ticket) asks for.
    case goal
    case unknown

    public init(rawAIValue: String?) {
        let normalized = rawAIValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self = normalized.flatMap { FindingCategory(rawValue: $0) ?? Self.otherNames[$0] } ?? .unknown
    }

    private static let otherNames: [String: FindingCategory] = [
        "bug": .correctness, "logic": .correctness, "regression": .correctness, "concurrency": .correctness, "reliability": .correctness,
        "vulnerability": .security, "style": .maintainability, "readability": .maintainability, "design": .maintainability,
        "test": .testing, "tests": .testing, "docs": .documentation, "ux": .usability, "accessibility": .usability,
    ]

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        self.init(rawAIValue: try? c.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }

    public var displayName: String {
        switch self {
        case .correctness: return "Correctness"
        case .security: return "Security"
        case .performance: return "Performance"
        case .maintainability: return "Maintainability"
        case .testing: return "Testing"
        case .documentation: return "Docs"
        case .usability: return "Usability"
        case .goal: return "Goal"
        case .unknown: return "General"
        }
    }
}

public enum ReviewVerdict: String, Codable, Sendable {
    case clear, needsAttention = "needs_attention", needsChanges = "needs_changes", incomplete, unknown

    public init(rawAIValue: String?) {
        let normalized = rawAIValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: #"[-\s]+"#, with: "_", options: .regularExpression)
        self = normalized.flatMap { ReviewVerdict(rawValue: $0) } ?? .unknown
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        self.init(rawAIValue: try? c.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }

    public var displayName: String {
        switch self {
        case .clear: return "Clear"
        case .needsAttention: return "Needs attention"
        case .needsChanges: return "Needs changes"
        case .incomplete: return "Incomplete"
        case .unknown: return "Reviewed"
        }
    }

    /// Higher wins when several batches are merged.
    var rank: Int {
        switch self {
        case .needsChanges: return 4
        case .needsAttention: return 3
        case .incomplete: return 2
        case .clear: return 1
        case .unknown: return 0
        }
    }
}

public enum FindingStatus: String, Codable, Sendable {
    case pending, accepted, edited, rejected, posted, failed

    public var displayName: String {
        switch self {
        case .pending: return "Needs decision"
        case .accepted: return "Accepted"
        case .edited: return "Edited"
        case .rejected: return "Rejected"
        case .posted: return "Posted"
        case .failed: return "Post failed"
        }
    }
}

/// What the second check of a finding came to. Refuted findings are dropped, so they need no word here.
public enum FindingCheck: String, Codable, Sendable {
    /// The check quoted the code that proves the finding.
    case confirmed
    /// The repository neither proves nor disproves it; its severity was lowered.
    case unproven
}

/// How a finding relates to the last review of the same request.
public enum FindingHistory: String, Codable, Sendable {
    case new, stillPresent = "still_present"
}

/// One finding from the agent, after validation. `anchored` findings point at a line of the diff: a head-side line, and
/// for removed code also the base-side one.
public struct ReviewFinding: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var file: String
    public var line: Int
    /// First line of the range the finding covers, when it covers more than one.
    public var startLine: Int?
    /// The base version's line, for a finding about removed code. `line` is then the head-side line next to the removal,
    /// where the finding is shown; a comment is posted on the removed line itself.
    public var oldLine: Int?
    public var title: String
    public var comment: String
    public var rationale: String
    public var nextAction: String
    public var severity: FindingSeverity
    public var category: FindingCategory
    public var confidence: Double?
    public var excerpt: String?
    public var anchored: Bool
    public var status: FindingStatus
    public var postError: String?
    /// The code on `line` when the finding was made. It recognises the finding after the lines move. Nil for findings
    /// stored before this was recorded and for unanchored ones.
    public var lineText: String?
    /// What a second look at the finding came to; nil when it had none or gave no answer.
    public var check: FindingCheck?
    /// The code the check quotes, as "path:line  code".
    public var evidence: String?
    /// Nil in a request's first review.
    public var history: FindingHistory?

    public init(id: String, file: String, line: Int, startLine: Int? = nil, title: String, comment: String,
                rationale: String, nextAction: String, severity: FindingSeverity, category: FindingCategory,
                confidence: Double? = nil, excerpt: String? = nil, anchored: Bool,
                status: FindingStatus = .pending, postError: String? = nil) {
        self.id = id; self.file = file; self.line = line; self.startLine = startLine; self.title = title
        self.comment = comment
        self.rationale = rationale; self.nextAction = nextAction; self.severity = severity; self.category = category
        self.confidence = confidence; self.excerpt = excerpt; self.anchored = anchored; self.status = status
        self.postError = postError
    }

    public var isPostable: Bool { anchored && (status == .accepted || status == .edited) }
    public var locationLabel: String {
        if let oldLine { return "\(file):\(oldLine) (removed)" }
        if let start = startLine, start < line { return "\(file):\(start)–\(line)" }
        return "\(file):\(line)"
    }
    public var heading: String { title.isEmpty ? comment : title }
}

public struct ReviewSummary: Codable, Hashable, Sendable {
    public var verdict: ReviewVerdict
    public var headline: String
    public var changeOverview: [String]
    public var risks: [String]
    public var testGaps: [String]
    public var limitations: [String]

    public init(verdict: ReviewVerdict = .unknown, headline: String = "", changeOverview: [String] = [],
                risks: [String] = [], testGaps: [String] = [], limitations: [String] = []) {
        self.verdict = verdict; self.headline = headline; self.changeOverview = changeOverview
        self.risks = risks; self.testGaps = testGaps; self.limitations = limitations
    }
}

public struct ReviewCoverage: Codable, Hashable, Sendable {
    public struct Skipped: Codable, Hashable, Sendable {
        public var path: String
        public var reason: String
        public init(path: String, reason: String) { self.path = path; self.reason = reason }
    }

    public var totalFiles: Int
    public var reviewedFiles: Int
    public var skipped: [Skipped]
    public var failedBatches: [String]
    public var additions: Int
    public var deletions: Int

    // Why a file was skipped.
    static let binary = "binary file"
    static let noTextualChanges = "no textual changes"
    static let tooLarge = "diff too large"
    static let lockFile = "lock file"
    static let generated = "generated file"
    static let vendored = "third-party code"
    /// Files with nothing to read, or that nobody wrote by hand: leaving them out is no gap in the review.
    private static let expected: Set<String> = [noTextualChanges, lockFile, generated, vendored]

    /// "big.swift (diff too large), logo.png (binary file) and 2 more": the files with why, for one sentence.
    public static func list(_ skipped: [Skipped], limit: Int = 3) -> String {
        let named = skipped.prefix(limit).map { "\($0.path) (\($0.reason))" }.joined(separator: ", ")
        return skipped.count > limit ? named + " and \(skipped.count - limit) more" : named
    }

    /// The skipped files that have changes somebody should have read. A changed file mode or a plain rename has none, and
    /// lock files, generated files and third-party code are left out on purpose.
    public var unread: [Skipped] { skipped.filter { !Self.expected.contains($0.reason) } }
    /// Whether the reviewer saw every change: no failed batch, no unread file. Only then does "no findings" mean that
    /// there was nothing to find.
    public var isComplete: Bool { failedBatches.isEmpty && unread.isEmpty }

    public init(totalFiles: Int, reviewedFiles: Int, skipped: [Skipped] = [], failedBatches: [String] = [],
                additions: Int = 0, deletions: Int = 0) {
        self.totalFiles = totalFiles; self.reviewedFiles = reviewedFiles; self.skipped = skipped
        self.failedBatches = failedBatches; self.additions = additions; self.deletions = deletions
    }
}

/// Diff facts the scorecard needs after the run, so a stored review can be scored without the diff.
public struct ReviewDiffStats: Codable, Hashable, Sendable {
    public var files: Int
    public var additions: Int
    public var deletions: Int
    public var testFiles: Int

    public init(files: Int, additions: Int, deletions: Int, testFiles: Int) {
        self.files = files; self.additions = additions; self.deletions = deletions; self.testFiles = testFiles
    }
}

public struct ReviewRunMetadata: Codable, Hashable, Sendable {
    public var runID: String
    public var profileID: String
    public var profileName: String
    /// The model the agent ran the review with, when it reports one.
    public var model: String?
    public var startedAt: Date
    public var completedAt: Date
    public var batchCount: Int
    public var contextMode: String
    public var inputCharacters: Int
    /// How often the reviewer used each of Moka's review tools; reads it made with its own tools are under
    /// `agent_read`. Nil for reviews stored before this was recorded.
    public var toolCalls: [String: Int]?
    /// Whether the reviewer read anything in the repository beyond the diff. Nil for reviews stored before this
    /// was recorded.
    public var repositoryAccess: Bool?
    /// How picky the review was (`ReviewLevel`). Nil for reviews stored before this was recorded.
    public var level: String?
    /// The revision the review before this one read, when this one read only what changed since.
    public var since: String?

    public init(runID: String, profileID: String, profileName: String, startedAt: Date, completedAt: Date,
                batchCount: Int, contextMode: String, inputCharacters: Int, model: String? = nil,
                toolCalls: [String: Int]? = nil, repositoryAccess: Bool? = nil) {
        self.runID = runID; self.profileID = profileID; self.profileName = profileName; self.startedAt = startedAt
        self.completedAt = completedAt; self.batchCount = batchCount; self.contextMode = contextMode
        self.inputCharacters = inputCharacters; self.model = model
        self.toolCalls = toolCalls; self.repositoryAccess = repositoryAccess
    }

    /// The tool-call key for reads an agent made with its own tools.
    public static let agentReadKey = "agent_read"
}

/// Everything one review run produced, as persisted.
public struct StoredReview: Codable, Hashable, Sendable {
    public var key: String
    public var provider: String
    public var number: Int
    public var headSHA: String
    public var baseSHA: String
    public var summary: ReviewSummary
    public var risk: Int
    public var riskRationale: String
    public var findings: [ReviewFinding]
    public var coverage: ReviewCoverage
    public var stats: ReviewDiffStats
    public var run: ReviewRunMetadata
    public var ciStatus: String?
    /// Findings of earlier reviews the user dismissed or posted and this one does not report: remembered so they keep
    /// their state if the agent brings them up again.
    public var settled: [ReviewFinding]?
    /// Findings of the last review that this one found fixed.
    public var fixed: [ReviewFinding]?

    /// The reviewer read nothing beyond the diff: its findings rest on the changed lines alone.
    public var isDiffOnly: Bool { run.repositoryAccess == false }

    public init(key: String, provider: String, number: Int, headSHA: String, baseSHA: String, summary: ReviewSummary,
                risk: Int, riskRationale: String, findings: [ReviewFinding], coverage: ReviewCoverage,
                stats: ReviewDiffStats, run: ReviewRunMetadata, ciStatus: String?) {
        self.key = key; self.provider = provider; self.number = number; self.headSHA = headSHA; self.baseSHA = baseSHA
        self.summary = summary; self.risk = risk; self.riskRationale = riskRationale; self.findings = findings
        self.coverage = coverage; self.stats = stats; self.run = run; self.ciStatus = ciStatus
    }

    public static func key(provider: String, number: Int) -> String { "\(provider)|\(number)" }

    /// The verdict the findings support now. The agent gave its own before findings were checked, filtered and dismissed,
    /// so it only counts when it says that the review could not be completed.
    public var verdict: ReviewVerdict {
        let open = findings.filter { $0.status != .rejected && !$0.isManual && $0.severity != .info }
        if open.contains(where: \.severity.isHigh) { return .needsChanges }
        if !open.isEmpty { return .needsAttention }
        return coverage.isComplete && summary.verdict != .incomplete ? .clear : .incomplete
    }

    /// The agent's risk band as a word.
    public var riskLabel: String {
        switch risk {
        case ..<13: return "None"
        case ..<38: return "Low"
        case ..<63: return "Moderate"
        case ..<88: return "High"
        default: return "Critical"
        }
    }

    public func isStale(currentHead: String) -> Bool {
        !currentHead.isEmpty && !headSHA.isEmpty && currentHead != headSHA
    }
}
