import XCTest
import IDEmCore
import IDEmReview
@testable import IDEmCodeReview

/// Runs a real agent profile through the engine against a temporary repository with a deliberate defect.
/// Opt in with `IDEM_LIVE_REVIEW=1` (and optionally `IDEM_LIVE_REVIEW_PROFILE=codex`): it spends agent quota and
/// needs the agent to be installed and logged in. Nothing is posted anywhere. `IDEM_LIVE_REVIEW_TOOLS=<path to a built
/// IDEm executable>` attaches IDEm's review tools, and the test then checks the agent read the repository through them.
final class LiveReviewTests: XCTestCase {
    func testRealAgentProducesAnAnchoredReview() async throws {
        guard ProcessInfo.processInfo.environment["IDEM_LIVE_REVIEW"] == "1" else {
            throw XCTSkip("Set IDEM_LIVE_REVIEW=1 to run a review with a real agent.")
        }
        let profileID = ProcessInfo.processInfo.environment["IDEM_LIVE_REVIEW_PROFILE"] ?? "claude"
        let tools = ProcessInfo.processInfo.environment["IDEM_LIVE_REVIEW_TOOLS"]
        guard let profile = AgentProfile.builtIns.first(where: { $0.id == profileID }) else {
            return XCTFail("unknown agent profile \(profileID)")
        }

        let root = NSTemporaryDirectory() + "live-review-\(UUID().uuidString)"
        let origin = root + "/origin.git"
        let repo = root + "/proj"
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        _ = try await Shell.run("git", ["init", "--bare", "-b", "main", origin], cwd: root)
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        for args in [["init", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@example.com"],
                     ["config", "commit.gpgsign", "false"], ["remote", "add", "origin", origin]] {
            _ = try await Shell.run("git", args, cwd: repo)
        }
        try "<?php\n".write(toFile: repo + "/index.php", atomically: true, encoding: .utf8)
        try "<?php\n$pdo = new PDO(getenv('DSN'));\n".write(toFile: repo + "/db.php", atomically: true, encoding: .utf8)
        _ = try await Shell.run("git", ["add", "-A"], cwd: repo)
        _ = try await Shell.run("git", ["commit", "-m", "init"], cwd: repo)
        _ = try await Shell.run("git", ["push", "-u", "origin", "main"], cwd: repo)
        _ = try await Shell.run("git", ["checkout", "-b", "feature"], cwd: repo)
        // An obvious defect: a request parameter concatenated into a query.
        try """
        <?php
        require __DIR__ . '/db.php';
        $id = $_GET['id'];
        $rows = $pdo->query("SELECT * FROM invoices WHERE id = " . $id)->fetchAll();
        echo json_encode($rows);

        """.write(toFile: repo + "/invoices.php", atomically: true, encoding: .utf8)
        _ = try await Shell.run("git", ["add", "-A"], cwd: repo)
        _ = try await Shell.run("git", ["commit", "-m", "add invoice lookup"], cwd: repo)
        _ = try await Shell.run("git", ["push", "-u", "origin", "feature"], cwd: repo)
        let head = try await Shell.run("git", ["rev-parse", "HEAD"], cwd: repo).stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let engine = ReviewEngine(backend: StubBackend(head: head), projectRoot: repo, projectID: "live",
                                  profile: profile,
                                  store: ReviewStore(directory: URL(fileURLWithPath: root + "/store")),
                                  guidelines: "", worktreeRoot: URL(fileURLWithPath: root + "/worktrees"),
                                  toolsExecutable: tools)
        let request = PullRequestSummary(number: 1, title: "Invoice lookup", author: "dev", sourceBranch: "feature",
                                         targetBranch: "main", state: "open", isDraft: false, url: "",
                                         checksStatus: "success")
        let stored = try await engine.run(number: 1, summary: request) { progress in
            print("[live:\(profileID)] \(progress.displayMessage)")
        }
        print("[live:\(profileID)] risk=\(stored.risk) verdict=\(stored.summary.verdict.rawValue) "
              + "findings=\(stored.findings.count) batches=\(stored.run.batchCount)")
        for f in stored.findings {
            print("[live:\(profileID)]   \(f.severity.rawValue) \(f.category.rawValue) \(f.file):\(f.line) "
                  + "anchored=\(f.anchored) — \(f.title)")
        }
        for limitation in stored.summary.limitations { print("[live:\(profileID)]   limitation: \(limitation)") }
        print("[live:\(profileID)] repositoryAccess=\(stored.run.repositoryAccess.map(String.init) ?? "nil") "
              + "toolCalls=\(stored.run.toolCalls ?? [:])")
        if tools != nil {
            XCTAssertEqual(stored.run.repositoryAccess, true, "the reviewer read nothing beyond the diff")
            XCTAssertFalse((stored.run.toolCalls ?? [:]).filter { $0.key != ReviewRunMetadata.agentReadKey }.isEmpty,
                           "the reviewer never used IDEm's review tools")
        }

        XCTAssertEqual(stored.headSHA, head)
        XCTAssertTrue(stored.coverage.failedBatches.isEmpty,
                      "agent failed: " + stored.coverage.failedBatches.joined(separator: "; "))
        XCTAssertFalse(stored.findings.isEmpty, "the agent found nothing in an obvious SQL injection")
        let security = stored.findings.filter { $0.category == .security || $0.severity.isHigh }
        XCTAssertFalse(security.isEmpty, "expected a security finding, got \(stored.findings.map(\.title))")
        XCTAssertTrue(security.contains { $0.anchored }, "the security finding is not anchored to a changed line")
        let worktrees = try await Shell.run("git", ["worktree", "list", "--porcelain"], cwd: repo).stdout
        XCTAssertFalse(worktrees.contains("worktrees/live"), worktrees)
    }
}
