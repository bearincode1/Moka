import XCTest
@testable import MokaCodeReview

final class ScorecardTests: XCTestCase {
    private func finding(_ severity: FindingSeverity, _ category: FindingCategory = .correctness,
                         status: FindingStatus = .pending, file: String = "src/a.php", line: Int = 1) -> ReviewFinding {
        ReviewFinding(id: "\(file)|\(line)|\(severity)|\(category)|\(status)", file: file, line: line, title: "T",
                      comment: "C", rationale: "", nextAction: "", severity: severity, category: category,
                      anchored: true, status: status)
    }

    private func stats(files: Int = 1, additions: Int = 10, deletions: Int = 0, testFiles: Int = 0) -> ReviewDiffStats {
        ReviewDiffStats(files: files, additions: additions, deletions: deletions, testFiles: testFiles)
    }

    private func coverage(total: Int = 1, reviewed: Int = 1, failed: [String] = []) -> ReviewCoverage {
        ReviewCoverage(totalFiles: total, reviewedFiles: reviewed, failedBatches: failed)
    }

    func testCleanInputsScoreOneHundred() {
        let card = ReviewScorecardBuilder.build(findings: [], summary: ReviewSummary(), coverage: coverage(),
                                               stats: stats(), ciStatus: "success")
        XCTAssertEqual(card.score, 100)
        XCTAssertEqual(card.readiness, .ready)
        XCTAssertEqual(card.monitors.count, 6)
        XCTAssertEqual(card.monitors.map(\.kind), [.risk, .security, .tests, .ci, .coverage, .size])
        XCTAssertTrue(card.monitors.allSatisfy { $0.level == .low })
    }

    func testWeightsSumToOneHundred() {
        XCTAssertEqual(MonitorKind.allCases.reduce(0) { $0 + $1.weight }, 100)
    }

    func testLargeDiffWithATestGapShowsReviewWarnings() {
        let card = ReviewScorecardBuilder.build(
            findings: [], summary: ReviewSummary(verdict: .incomplete, testGaps: ["Tests were not run"]),
            coverage: coverage(total: 40, reviewed: 40),
            stats: stats(files: 40, additions: 1510, deletions: 154, testFiles: 1), ciStatus: nil)

        XCTAssertEqual(card.monitor(.risk)?.level, .low)
        XCTAssertEqual(card.monitor(.size)?.level, .high)
        XCTAssertEqual(card.monitor(.tests)?.level, .medium)
        XCTAssertEqual(card.score, 79)
        XCTAssertEqual(card.readiness.displayName, "Review warnings")
    }

    func testHighFindingCostsItsWeight() {
        let card = ReviewScorecardBuilder.build(findings: [finding(.high)], summary: ReviewSummary(),
                                               coverage: coverage(), stats: stats(), ciStatus: "success")
        XCTAssertEqual(card.monitor(.risk)?.level, .high)
        XCTAssertEqual(card.score, 70)          // 100 − 30
        XCTAssertEqual(card.readiness, .needsChanges)
        XCTAssertEqual(card.monitor(.risk)?.relatedFindingIDs.count, 1)
        XCTAssertTrue(card.monitor(.risk)?.reasons.first?.contains("1 high-severity finding") == true)
        XCTAssertTrue(card.monitor(.risk)?.reasons.first?.contains("a.php") == true)
    }

    func testMediumFindingHalvesItsWeight() {
        let card = ReviewScorecardBuilder.build(findings: [finding(.medium)], summary: ReviewSummary(),
                                               coverage: coverage(), stats: stats(), ciStatus: "success")
        XCTAssertEqual(card.monitor(.risk)?.level, .medium)
        XCTAssertEqual(card.score, 85)          // 100 − 15
        XCTAssertEqual(card.readiness, .needsAttention)
    }

    func testRejectedFindingsDoNotCount() {
        let card = ReviewScorecardBuilder.build(findings: [finding(.critical, status: .rejected)],
                                               summary: ReviewSummary(), coverage: coverage(), stats: stats(),
                                               ciStatus: "success")
        XCTAssertEqual(card.monitor(.risk)?.level, .low)
        XCTAssertEqual(card.score, 100)
    }

    func testSecurityMonitorOnlyCountsSecurityFindings() {
        let card = ReviewScorecardBuilder.build(findings: [finding(.high), finding(.high, .security)],
                                               summary: ReviewSummary(), coverage: coverage(), stats: stats(),
                                               ciStatus: "success")
        XCTAssertEqual(card.monitor(.risk)?.level, .high)
        XCTAssertEqual(card.monitor(.security)?.level, .high)
        XCTAssertEqual(card.score, 50)          // 100 − 30 − 20
        XCTAssertEqual(card.monitor(.security)?.reasons.first, "1 high-severity security finding (a.php)")
    }

    func testTestsMonitor() {
        let gaps = ReviewSummary(testGaps: ["no coverage for the new branch"])
        XCTAssertEqual(ReviewScorecardBuilder.build(findings: [], summary: gaps, coverage: coverage(),
                                                    stats: stats(testFiles: 0), ciStatus: "success").monitor(.tests)?.level, .high)
        XCTAssertEqual(ReviewScorecardBuilder.build(findings: [], summary: gaps, coverage: coverage(),
                                                    stats: stats(testFiles: 1), ciStatus: "success").monitor(.tests)?.level, .medium)
        let clean = ReviewScorecardBuilder.build(findings: [], summary: ReviewSummary(), coverage: coverage(),
                                                 stats: stats(testFiles: 2), ciStatus: "success").monitor(.tests)
        XCTAssertEqual(clean?.level, .low)
        XCTAssertEqual(clean?.reasons, ["No test gaps reported", "2 test files changed"])
        XCTAssertEqual(ReviewScorecardBuilder.build(findings: [], summary: nil, coverage: coverage(),
                                                    stats: stats(), ciStatus: "success").monitor(.tests)?.level, .unavailable)
    }

    func testCIMonitor() {
        func level(_ status: String?) -> MonitorLevel? {
            ReviewScorecardBuilder.build(findings: [], summary: ReviewSummary(), coverage: coverage(),
                                         stats: stats(), ciStatus: status).monitor(.ci)?.level
        }
        XCTAssertEqual(level("failure"), .high)
        XCTAssertEqual(level("pending"), .waiting)
        XCTAssertEqual(level("success"), .low)
        XCTAssertEqual(level(nil), .unavailable)
    }

    func testCoverageMonitor() {
        func level(_ c: ReviewCoverage?) -> MonitorLevel? {
            ReviewScorecardBuilder.build(findings: [], summary: ReviewSummary(), coverage: c, stats: stats(),
                                         ciStatus: "success").monitor(.coverage)?.level
        }
        XCTAssertEqual(level(coverage(total: 10, reviewed: 10)), .low)
        XCTAssertEqual(level(coverage(total: 10, reviewed: 7)), .medium)
        XCTAssertEqual(level(coverage(total: 10, reviewed: 10, failed: ["Batch 1: boom"])), .high)
        XCTAssertEqual(level(nil), .unavailable)
    }

    func testSizeMonitor() {
        func level(additions: Int, files: Int) -> MonitorLevel? {
            ReviewScorecardBuilder.build(findings: [], summary: ReviewSummary(), coverage: coverage(),
                                         stats: stats(files: files, additions: additions), ciStatus: "success")
                .monitor(.size)?.level
        }
        XCTAssertEqual(level(additions: 10, files: 1), .low)
        XCTAssertEqual(level(additions: 401, files: 1), .medium)
        XCTAssertEqual(level(additions: 10, files: 21), .medium)
        XCTAssertEqual(level(additions: 1001, files: 1), .high)
        XCTAssertEqual(level(additions: 10, files: 51), .high)
    }

    func testUnscorableMonitorsAreExcludedFromTheScore() {
        // Without a review only CI is scorable, and it failed: the whole scorable weight is penalised.
        let card = ReviewScorecardBuilder.build(findings: [], summary: nil, coverage: nil, stats: nil,
                                               ciStatus: "failure")
        XCTAssertEqual(card.monitor(.risk)?.level, .unavailable)
        XCTAssertEqual(card.monitor(.risk)?.reasons, ["No AI review yet"])
        XCTAssertEqual(card.monitor(.security)?.level, .unavailable)
        XCTAssertEqual(card.score, 0)
        XCTAssertEqual(card.readiness, .needsChanges)
        let nothing = ReviewScorecardBuilder.build(findings: [], summary: nil, coverage: nil, stats: nil, ciStatus: nil)
        XCTAssertNil(nothing.score)
        XCTAssertEqual(nothing.readiness, .unavailable)
    }

    func testWaitingBeatsReady() {
        let card = ReviewScorecardBuilder.build(findings: [], summary: ReviewSummary(), coverage: coverage(),
                                               stats: stats(), ciStatus: "pending")
        XCTAssertEqual(card.readiness, .waiting)
        XCTAssertEqual(card.score, 100)         // CI is not scorable while it runs, so it costs nothing
    }

    func testTestFileDetection() {
        for path in ["tests/InvoiceTest.php", "src/InvoiceTest.php", "src/invoice.test.ts", "spec/a_spec.rb",
                     "tests/test_invoice.py", "src/__tests__/a.js"] {
            XCTAssertTrue(ReviewScorecardBuilder.isTestFile(path), path)
        }
        for path in ["src/Invoice.php", "src/Testing.php", "src/contest.php"] {
            XCTAssertFalse(ReviewScorecardBuilder.isTestFile(path), path)
        }
    }
}
