import Foundation

public enum MonitorLevel: String, Sendable, CaseIterable {
    case low, medium, high, waiting, unavailable

    public var displayName: String {
        switch self {
        case .low: return "Low"
        case .medium: return "Med"
        case .high: return "High"
        case .waiting: return "Waiting"
        case .unavailable: return "N/A"
        }
    }
}

public enum MonitorKind: String, Sendable, CaseIterable {
    case risk, security, tests, ci, coverage, size

    public var displayName: String {
        switch self {
        case .risk: return "Risk"
        case .security: return "Security"
        case .tests: return "Tests"
        case .ci: return "CI"
        case .coverage: return "Coverage"
        case .size: return "Size"
        }
    }

    /// Fixed weights; they sum to 100.
    public var weight: Int {
        switch self {
        case .risk: return 30
        case .security: return 20
        case .tests: return 15
        case .ci: return 15
        case .coverage: return 10
        case .size: return 10
        }
    }
}

public struct ScorecardMonitor: Hashable, Sendable, Identifiable {
    public var kind: MonitorKind
    public var level: MonitorLevel
    public var reasons: [String]
    public var relatedFindingIDs: [String]
    public var id: MonitorKind { kind }

    public init(kind: MonitorKind, level: MonitorLevel, reasons: [String], relatedFindingIDs: [String] = []) {
        self.kind = kind; self.level = level; self.reasons = reasons; self.relatedFindingIDs = relatedFindingIDs
    }
}

public enum ScorecardReadiness: String, Sendable {
    case ready, waiting, warnings, needsAttention, needsChanges, unavailable

    public var displayName: String {
        switch self {
        case .ready: return "No flagged signals in available data"
        case .waiting: return "Waiting"
        case .warnings: return "Review warnings"
        case .needsAttention: return "Needs attention"
        case .needsChanges: return "Needs changes"
        case .unavailable: return "Not scored"
        }
    }
}

/// A deterministic overview of a merge/pull request. The same inputs always produce the same scorecard.
public struct ReviewScorecard: Hashable, Sendable {
    public var monitors: [ScorecardMonitor]
    public var readiness: ScorecardReadiness
    public var score: Int?

    public init(monitors: [ScorecardMonitor], readiness: ScorecardReadiness, score: Int?) {
        self.monitors = monitors; self.readiness = readiness; self.score = score
    }

    public func monitor(_ kind: MonitorKind) -> ScorecardMonitor? { monitors.first { $0.kind == kind } }
}

public enum ReviewScorecardBuilder {
    public static func build(findings: [ReviewFinding], summary: ReviewSummary?, coverage: ReviewCoverage?,
                             stats: ReviewDiffStats?, ciStatus: String?) -> ReviewScorecard {
        let hasReview = summary != nil
        let monitors = [
            riskMonitor(findings, hasReview: hasReview),
            securityMonitor(findings, hasReview: hasReview),
            testsMonitor(summary: summary, stats: stats),
            ciMonitor(ciStatus),
            coverageMonitor(coverage),
            sizeMonitor(stats),
        ]
        return ReviewScorecard(monitors: monitors, readiness: readiness(for: monitors), score: score(for: monitors))
    }

    /// Findings the reviewer has not dismissed.
    public static func active(_ findings: [ReviewFinding]) -> [ReviewFinding] {
        findings.filter { $0.status != .rejected }
    }

    // MARK: Monitors

    static func riskMonitor(_ findings: [ReviewFinding], hasReview: Bool = true) -> ScorecardMonitor {
        guard hasReview else {
            return ScorecardMonitor(kind: .risk, level: .unavailable, reasons: ["No AI review yet"])
        }
        return severityMonitor(.risk, findings: findings, noun: "finding") { $0 }
    }

    static func securityMonitor(_ findings: [ReviewFinding], hasReview: Bool = true) -> ScorecardMonitor {
        guard hasReview else {
            return ScorecardMonitor(kind: .security, level: .unavailable, reasons: ["No AI review yet"])
        }
        return severityMonitor(.security, findings: findings, noun: "security finding") { $0.filter { $0.category == .security } }
    }

    private static func severityMonitor(_ kind: MonitorKind, findings: [ReviewFinding], noun: String,
                                        select: ([ReviewFinding]) -> [ReviewFinding]) -> ScorecardMonitor {
        let active = select(active(findings))
        var high: [ReviewFinding] = []
        var medium: [ReviewFinding] = []
        var lower: [ReviewFinding] = []
        for finding in active {
            switch finding.severity {
            case .critical, .high: high.append(finding)
            case .medium: medium.append(finding)
            default: lower.append(finding)
            }
        }
        var reasons: [String] = []
        if !high.isEmpty { reasons.append(describe(high, label: "high-severity \(noun)")) }
        if !medium.isEmpty { reasons.append(describe(medium, label: "medium-severity \(noun)")) }
        if !lower.isEmpty { reasons.append(describe(lower, label: "lower-severity \(noun)")) }
        if !high.isEmpty {
            return ScorecardMonitor(kind: kind, level: .high, reasons: reasons, relatedFindingIDs: high.map(\.id))
        }
        if !medium.isEmpty {
            return ScorecardMonitor(kind: kind, level: .medium, reasons: reasons, relatedFindingIDs: medium.map(\.id))
        }
        if reasons.isEmpty { reasons.append("No \(noun)s") }
        return ScorecardMonitor(kind: kind, level: .low, reasons: reasons)
    }

    static func testsMonitor(summary: ReviewSummary?, stats: ReviewDiffStats?) -> ScorecardMonitor {
        guard let summary else {
            return ScorecardMonitor(kind: .tests, level: .unavailable, reasons: ["No structured review summary"])
        }
        let changedTests = stats?.testFiles ?? 0
        let testChange = changedTests == 0 ? "no test files changed" : "\(counted(changedTests, "test file")) changed"
        if summary.testGaps.isEmpty {
            return ScorecardMonitor(kind: .tests, level: .low,
                                    reasons: ["No test gaps reported", testChange.prefix(1).uppercased() + testChange.dropFirst()])
        }
        let reasons = ["\(counted(summary.testGaps.count, "test gap")), \(testChange)"] + summary.testGaps
        return ScorecardMonitor(kind: .tests, level: changedTests == 0 ? .high : .medium, reasons: reasons)
    }

    static func ciMonitor(_ status: String?) -> ScorecardMonitor {
        switch status {
        case "failure":
            return ScorecardMonitor(kind: .ci, level: .high, reasons: ["Checks failed"])
        case "pending":
            return ScorecardMonitor(kind: .ci, level: .waiting, reasons: ["Checks are still running"])
        case "success":
            return ScorecardMonitor(kind: .ci, level: .low, reasons: ["Checks passed"])
        default:
            return ScorecardMonitor(kind: .ci, level: .unavailable, reasons: ["Checks status unavailable"])
        }
    }

    static func coverageMonitor(_ coverage: ReviewCoverage?) -> ScorecardMonitor {
        guard let coverage else {
            return ScorecardMonitor(kind: .coverage, level: .unavailable, reasons: ["No coverage report"])
        }
        let reviewed = "\(coverage.reviewedFiles) of \(counted(coverage.totalFiles, "file")) reviewed"
        let skipped = coverage.skipped.prefix(3).map { "Skipped \($0.path) (\($0.reason))" }
        if !coverage.failedBatches.isEmpty {
            let failed = "\(counted(coverage.failedBatches.count, "review batch", plural: "review batches")) failed"
            return ScorecardMonitor(kind: .coverage, level: .high, reasons: [failed, reviewed] + skipped)
        }
        if coverage.totalFiles > 0, Double(coverage.reviewedFiles) / Double(coverage.totalFiles) < 0.8 {
            return ScorecardMonitor(kind: .coverage, level: .medium, reasons: [reviewed] + skipped)
        }
        return ScorecardMonitor(kind: .coverage, level: .low, reasons: [reviewed] + skipped)
    }

    static func sizeMonitor(_ stats: ReviewDiffStats?) -> ScorecardMonitor {
        guard let stats, stats.files > 0 else {
            return ScorecardMonitor(kind: .size, level: .unavailable, reasons: ["Diff not loaded"])
        }
        let lines = stats.additions + stats.deletions
        let reasons = ["\(counted(lines, "line")) across \(counted(stats.files, "file"))"]
        if lines > 1000 || stats.files > 50 { return ScorecardMonitor(kind: .size, level: .high, reasons: reasons) }
        if lines > 400 || stats.files > 20 { return ScorecardMonitor(kind: .size, level: .medium, reasons: reasons) }
        return ScorecardMonitor(kind: .size, level: .low, reasons: reasons)
    }

    // MARK: Score

    static func readiness(for monitors: [ScorecardMonitor]) -> ScorecardReadiness {
        let findingMonitors = monitors.filter { $0.kind == .risk || $0.kind == .security }
        if findingMonitors.contains(where: { $0.level == .high })
            || monitors.contains(where: { $0.kind == .ci && $0.level == .high }) {
            return .needsChanges
        }
        if findingMonitors.contains(where: { $0.level == .medium }) { return .needsAttention }
        let levels = monitors.map(\.level)
        if levels.contains(.high) || levels.contains(.medium) { return .warnings }
        if levels.contains(.waiting) { return .waiting }
        if levels.contains(.low) { return .ready }
        return .unavailable
    }

    /// 100 minus the weighted penalty of scorable monitors; nil when none are scorable.
    static func score(for monitors: [ScorecardMonitor]) -> Int? {
        var countedWeight = 0.0
        var penalty = 0.0
        for monitor in monitors {
            let factor: Double
            switch monitor.level {
            case .low: factor = 0
            case .medium: factor = 0.5
            case .high: factor = 1
            case .waiting, .unavailable: continue
            }
            let weight = Double(monitor.kind.weight)
            countedWeight += weight
            penalty += weight * factor
        }
        guard countedWeight > 0 else { return nil }
        return Int((100 * (1 - penalty / countedWeight)).rounded())
    }

    // MARK: Helpers

    private static let testDirectories: Set<String> = ["test", "tests", "spec", "__tests__"]
    private static let testNameSuffixes = ["Test", "Tests", "Spec"]
    private static let testStemSuffixes = [".test", ".spec", "_test", "_spec", "-test", "-spec"]

    public static func isTestFile(_ path: String) -> Bool {
        let components = path.split(separator: "/").map(String.init)
        guard let fileName = components.last else { return false }
        if components.dropLast().contains(where: { testDirectories.contains($0.lowercased()) }) { return true }
        let stem = (fileName as NSString).deletingPathExtension
        if testNameSuffixes.contains(where: { stem.hasSuffix($0) }) { return true }
        let lowercasedStem = stem.lowercased()
        if testStemSuffixes.contains(where: { lowercasedStem.hasSuffix($0) }) { return true }
        return lowercasedStem.hasPrefix("test_")
    }

    static func counted(_ count: Int, _ singular: String, plural: String? = nil) -> String {
        "\(count) \(count == 1 ? singular : (plural ?? singular + "s"))"
    }

    /// "2 high-severity findings (Billing.swift, Usage.swift +1 more)"
    private static func describe(_ findings: [ReviewFinding], label: String) -> String {
        var files: [String] = []
        for finding in findings {
            let name = (finding.file as NSString).lastPathComponent
            if !name.isEmpty, !files.contains(name) { files.append(name) }
        }
        let summary = counted(findings.count, label)
        guard !files.isEmpty else { return summary }
        let more = files.count > 3 ? " +\(files.count - 3) more" : ""
        return "\(summary) (\(files.prefix(3).joined(separator: ", "))\(more))"
    }
}
