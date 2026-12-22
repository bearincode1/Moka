import XCTest
@testable import MokaCodeReview

final class ModelTests: XCTestCase {
    func testOldReviewsAreNotDiffOnly() throws {
        let json = #"{"runID":"r","profileID":"p","profileName":"P","startedAt":0,"completedAt":0,"batchCount":1,"contextMode":"worktree_agent","inputCharacters":10}"#
        let run = try JSONDecoder().decode(ReviewRunMetadata.self, from: Data(json.utf8))
        XCTAssertNil(run.repositoryAccess)
        XCTAssertNil(run.toolCalls)
        var stored = review(risk: 0)
        stored.run = run
        XCTAssertFalse(stored.isDiffOnly, "a review stored before reads were recorded is not called blind")
    }

    func testLenientEnumParsing() {
        XCTAssertEqual(FindingSeverity(rawAIValue: "HIGH"), .high)
        XCTAssertEqual(FindingSeverity(rawAIValue: " high "), .high)
        XCTAssertEqual(FindingSeverity(rawAIValue: "whatever"), .unknown)
        XCTAssertEqual(FindingSeverity(rawAIValue: nil), .unknown)
        XCTAssertEqual(FindingCategory(rawAIValue: "Security"), .security)
        XCTAssertEqual(ReviewVerdict(rawAIValue: "needs-changes"), .needsChanges)
        XCTAssertEqual(ReviewVerdict(rawAIValue: "needs_attention"), .needsAttention)
        XCTAssertEqual(ReviewVerdict(rawAIValue: "weird"), .unknown)
    }

    func testEnumsRoundTripThroughJSON() throws {
        XCTAssertEqual(String(decoding: try JSONEncoder().encode([FindingSeverity.high]), as: UTF8.self), "[\"high\"]")
        XCTAssertEqual(String(decoding: try JSONEncoder().encode([ReviewVerdict.needsChanges]), as: UTF8.self), "[\"needs_changes\"]")
        XCTAssertEqual(try JSONDecoder().decode([FindingSeverity].self, from: Data("[\"nonsense\"]".utf8)), [.unknown])
    }

    func testRiskLabels() {
        func label(_ risk: Int) -> String { review(risk: risk).riskLabel }
        XCTAssertEqual(label(0), "None")
        XCTAssertEqual(label(25), "Low")
        XCTAssertEqual(label(50), "Moderate")
        XCTAssertEqual(label(75), "High")
        XCTAssertEqual(label(100), "Critical")
    }

    func testStalenessAndKey() {
        let r = review(risk: 0)
        XCTAssertEqual(r.key, "gitlab|7")
        XCTAssertFalse(r.isStale(currentHead: "abc"))
        XCTAssertTrue(r.isStale(currentHead: "def"))
        XCTAssertFalse(r.isStale(currentHead: ""))
    }

    func testPostableRequiresAnchorAndDecision() {
        var f = finding(anchored: true, status: .pending)
        XCTAssertFalse(f.isPostable)
        f.status = .accepted
        XCTAssertTrue(f.isPostable)
        f.anchored = false
        XCTAssertFalse(f.isPostable)
        f.anchored = true
        f.status = .rejected
        XCTAssertFalse(f.isPostable)
    }

    private func review(risk: Int) -> StoredReview {
        StoredReview(key: StoredReview.key(provider: "gitlab", number: 7), provider: "gitlab", number: 7,
                     headSHA: "abc", baseSHA: "base", summary: ReviewSummary(), risk: risk, riskRationale: "",
                     findings: [], coverage: ReviewCoverage(totalFiles: 0, reviewedFiles: 0),
                     stats: ReviewDiffStats(files: 0, additions: 0, deletions: 0, testFiles: 0),
                     run: ReviewRunMetadata(runID: "r", profileID: "p", profileName: "P", startedAt: Date(),
                                            completedAt: Date(), batchCount: 1, contextMode: "worktree_agent",
                                            inputCharacters: 0),
                     ciStatus: nil)
    }

    private func finding(anchored: Bool, status: FindingStatus) -> ReviewFinding {
        ReviewFinding(id: "id", file: "a.php", line: 1, title: "T", comment: "C", rationale: "", nextAction: "",
                      severity: .medium, category: .correctness, anchored: anchored, status: status)
    }
}
