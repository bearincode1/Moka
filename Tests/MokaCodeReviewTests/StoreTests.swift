import XCTest
@testable import MokaCodeReview

final class StoreTests: XCTestCase {
    private var dir = ""

    override func setUp() {
        super.setUp()
        dir = NSTemporaryDirectory() + "review-store-\(UUID().uuidString)"
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: dir)
        super.tearDown()
    }

    private func store() -> ReviewStore { ReviewStore(directory: URL(fileURLWithPath: dir)) }

    private func review(number: Int = 1, head: String = "head1", findings: [ReviewFinding] = []) -> StoredReview {
        StoredReview(key: StoredReview.key(provider: "github", number: number), provider: "github", number: number,
                     headSHA: head, baseSHA: "base", summary: ReviewSummary(verdict: .clear, headline: "ok"),
                     risk: 25, riskRationale: "r", findings: findings,
                     coverage: ReviewCoverage(totalFiles: 2, reviewedFiles: 2),
                     stats: ReviewDiffStats(files: 2, additions: 5, deletions: 1, testFiles: 0),
                     run: ReviewRunMetadata(runID: "run", profileID: "claude", profileName: "Claude Code",
                                            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
                                            completedAt: Date(timeIntervalSince1970: 1_700_000_060),
                                            batchCount: 1, contextMode: "worktree_agent", inputCharacters: 1234),
                     ciStatus: "success")
    }

    func testEmptyStore() {
        XCTAssertTrue(store().load().isEmpty)
        XCTAssertNil(store().review(key: "github|1"))
    }

    func testSaveAndLoadRoundTrip() throws {
        let s = store()
        try s.save(review(number: 1))
        try s.save(review(number: 2, head: "head2"))
        let again = store()
        XCTAssertEqual(again.load().count, 2)
        let r = try XCTUnwrap(again.review(key: "github|2"))
        XCTAssertEqual(r.headSHA, "head2")
        XCTAssertEqual(r.risk, 25)
        XCTAssertEqual(r.run.profileName, "Claude Code")
        XCTAssertEqual(r.run.startedAt, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(r.summary.verdict, .clear)
    }

    func testUpdateMutatesOneEntry() throws {
        let s = store()
        let f = ReviewFinding(id: "f1", file: "a.php", line: 3, title: "T", comment: "C", rationale: "",
                              nextAction: "", severity: .low, category: .correctness, anchored: true)
        try s.save(review(findings: [f]))
        try s.update(key: "github|1") { $0.findings[0].status = .accepted }
        XCTAssertEqual(store().review(key: "github|1")?.findings[0].status, .accepted)
        try s.update(key: "github|404") { $0.risk = 100 }   // unknown key: no-op, no file created twice
        XCTAssertNil(store().review(key: "github|404"))
    }

    func testCorruptFileIsBackedUpNotWiped() throws {
        let s = store()
        try s.save(review())
        let file = dir + "/reviews.json"
        try "{ not json".write(toFile: file, atomically: true, encoding: .utf8)
        XCTAssertTrue(s.load().isEmpty)
        let backups = try FileManager.default.contentsOfDirectory(atPath: dir).filter { $0.hasPrefix("reviews.json.bak-") }
        XCTAssertEqual(backups.count, 1)
        // A later save starts a fresh file instead of overwriting the backup.
        try s.save(review(number: 9))
        XCTAssertEqual(store().review(key: "github|9")?.number, 9)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir + "/" + backups[0]))
    }

    func testGuidelinesSeedAndReset() throws {
        let url = URL(fileURLWithPath: dir + "/guidelines.md")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let loaded = ReviewGuidelines.load(from: url)
        XCTAssertEqual(loaded, ReviewGuidelines.defaultContent)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        try "custom".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(ReviewGuidelines.load(from: url), "custom")
        try FileManager.default.removeItem(at: url)
        _ = ReviewGuidelines.load(from: url)
        XCTAssertTrue(ReviewGuidelines.defaultContent.contains("What to flag"))
    }
}
