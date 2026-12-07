import XCTest
import MokaCore
import MokaGit
import MokaReview
import MokaAgents
@testable import MokaCodeReview

/// Answers prompts from a canned list; one reply is reused for every prompt.
final class StubRunner: ReviewAgentRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [String]
    private var _prompts: [String] = []
    private var _cwds: [String] = []
    private var _tools: [ReviewToolsSpec?] = []
    var openError: Error?
    var askError: Error?
    /// What the opened session reports as the model it runs with.
    var model: String?
    /// Token counts the session reports for every prompt it is asked (the review agent's running total).
    var usagePerPrompt: TokenUsage?
    /// Lines the "tool server" logs when a session is opened with tools (what Moka's review tools would write).
    var toolLog: [String] = []
    /// Reads the agent made with its own tools, as the session reports them.
    var observedReads = 0

    init(replies: [String]) { self.replies = replies }

    var prompts: [String] { lock.lock(); defer { lock.unlock() }; return _prompts }
    var cwds: [String] { lock.lock(); defer { lock.unlock() }; return _cwds }
    /// The tools each opened session was given.
    var tools: [ReviewToolsSpec?] { lock.lock(); defer { lock.unlock() }; return _tools }

    func open(cwd: String, tools: ReviewToolsSpec?,
              onProgress: @escaping @Sendable (String) -> Void) async throws -> any ReviewAgentSession {
        lock.lock(); _cwds.append(cwd); _tools.append(tools); lock.unlock()
        if let openError { throw openError }
        if let tools, !toolLog.isEmpty {
            try Data(toolLog.map { $0 + "\n" }.joined().utf8).write(to: tools.logURL)
        }
        return StubSession(runner: self, model: model)
    }

    func next(for prompt: String) throws -> String {
        if let askError { throw askError }
        return try lock.withLock {
            _prompts.append(prompt)
            if replies.count == 1 { return replies[0] }
            guard !replies.isEmpty else { throw ReviewAgentError.emptyResponse("") }
            return replies.removeFirst()
        }
    }
}

final class StubSession: ReviewAgentSession, @unchecked Sendable {
    private let runner: StubRunner
    private let reportedModel: String?
    private let lock = NSLock()
    private var total = TokenUsage()
    init(runner: StubRunner, model: String? = nil) { self.runner = runner; self.reportedModel = model }
    /// The prompt is spent on before the reply arrives, so a failed prompt counts too.
    func ask(_ prompt: String) async throws -> String {
        if let usage = runner.usagePerPrompt { lock.lock(); total = total + usage; lock.unlock() }
        return try runner.next(for: prompt)
    }
    var model: String? { get async { reportedModel } }
    var observedReads: Int { get async { runner.observedReads } }
    var usage: TokenUsage? {
        get async { lock.lock(); defer { lock.unlock() }; return total.isEmpty ? nil : total }
    }
    func close() {}
}

final class EngineTests: XCTestCase {
    private var root = "", repo = "", head = "", mainSHA = ""

    override func setUp() async throws {
        try await super.setUp()
        root = NSTemporaryDirectory() + "review-engine-\(UUID().uuidString)"
        let origin = root + "/origin.git"
        repo = root + "/proj"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        _ = try await Shell.run("git", ["init", "--bare", "-b", "main", origin], cwd: root)
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        for args in [["init", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@example.com"],
                     ["config", "commit.gpgsign", "false"], ["remote", "add", "origin", origin]] {
            _ = try await Shell.run("git", args, cwd: repo)
        }
        try "<?php\n".write(toFile: repo + "/base.php", atomically: true, encoding: .utf8)
        try await git(["add", "-A"])
        try await git(["commit", "-m", "init"])
        try await git(["push", "-u", "origin", "main"])
        try await git(["checkout", "-b", "feature"])
        try "<?php\n$a = 1;\n$b = 2;\n".write(toFile: repo + "/app.php", atomically: true, encoding: .utf8)
        try "<?php\n$c = 3;\n".write(toFile: repo + "/app2.php", atomically: true, encoding: .utf8)
        try await git(["add", "-A"])
        try await git(["commit", "-m", "feature"])
        try await git(["push", "-u", "origin", "feature"])
        head = try await Shell.run("git", ["rev-parse", "HEAD"], cwd: repo).stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
        mainSHA = try await Shell.run("git", ["rev-parse", "main"], cwd: repo).stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(atPath: root)
        try await super.tearDown()
    }

    @discardableResult
    private func git(_ args: [String]) async throws -> String {
        let r = try await Shell.run("git", args, cwd: repo)
        XCTAssertTrue(r.succeeded, "git \(args.joined(separator: " ")): \(r.stderr)")
        return r.stdout
    }

    private func engine(runner: StubRunner, budget: Int = 80_000, level: ReviewLevel = .balanced) -> ReviewEngine {
        ReviewEngine(backend: StubBackend(head: head), projectRoot: repo, projectID: "project",
                     profile: AgentProfile(id: "stub", name: "Stub agent", icon: "x", command: "true"),
                     runner: runner, store: ReviewStore(directory: URL(fileURLWithPath: root + "/store")),
                     guidelines: "", batchBudget: budget,
                     worktreeRoot: URL(fileURLWithPath: root + "/worktrees"),
                     toolsExecutable: "/Applications/Moka.app/Contents/MacOS/Moka", level: level)
    }

    private func reply(headline: String, findings: [(file: String, line: Int, category: String, severity: String)]) -> String {
        let items = findings.map { f in
            #"{"file":"\#(f.file)","line":\#(f.line),"title":"\#(f.category) issue","comment":"c","rationale":"r","next_action":"n","severity":"\#(f.severity)","category":"\#(f.category)","confidence":0.9}"#
        }
        return #"{"schema_version":1,"summary":{"verdict":"needs_attention","headline":"\#(headline)","change_overview":[],"risks":[],"test_gaps":[],"limitations":["batch limitation"]},"risk":25,"risk_rationale":"r","findings":[\#(items.joined(separator: ","))]}"#
    }

    private func engine(runner: StubRunner, backend: StubBackend, tickets: (any ReviewTicketSource)? = nil) -> ReviewEngine {
        ReviewEngine(backend: backend, projectRoot: repo, projectID: "project",
                     profile: AgentProfile(id: "stub", name: "Stub agent", icon: "x", command: "true"),
                     runner: runner, store: ReviewStore(directory: URL(fileURLWithPath: root + "/store")),
                     guidelines: "", worktreeRoot: URL(fileURLWithPath: root + "/worktrees"),
                     toolsExecutable: "/Applications/Moka.app/Contents/MacOS/Moka", tickets: tickets)
    }

    func testPullRequestBriefCarriesDescriptionDiscussionChecksAndRules() async throws {
        let backend = StubBackend(head: head)
        backend.body = "Adds the two config files."
        backend.comments = [ReviewComment(id: "1", author: "bob", body: "Is $c used anywhere?")]
        backend.reviewChecks = [ReviewCheck(name: "phpunit", state: "fail", logTail: "1 test failed: AppTest")]
        let runner = StubRunner(replies: [cleanReply])
        _ = try await engine(runner: runner, backend: backend).run(number: 1, summary: request) { _ in }
        let first = runner.prompts[0]
        XCTAssertTrue(first.contains("Feature\n\nAdds the two config files."), first)
        XCTAssertTrue(first.contains("bob: Is $c used anywhere?"))
        XCTAssertTrue(first.contains("- phpunit: fail\n1 test failed: AppTest"))
    }

    func testUnavailableContextBecomesALimitation() async throws {
        let backend = StubBackend(head: head)
        backend.detailsError = ReviewError.failed("gh: timeout")
        backend.checksError = ReviewError.failed("gh: no access")
        let stored = try await engine(runner: StubRunner(replies: [cleanReply]), backend: backend)
            .run(number: 1, summary: request) { _ in }
        XCTAssertTrue(stored.summary.limitations.contains { $0.contains("description and discussion could not be fetched") },
                      "\(stored.summary.limitations)")
        XCTAssertTrue(stored.summary.limitations.contains { $0.contains("CI results could not be fetched") })
    }

    func testBriefOnlyInFirstBatch() async throws {
        let runner = StubRunner(replies: [cleanReply])
        _ = try await engine(runner: runner, budget: 260).run(number: 1, summary: request) { _ in }
        XCTAssertEqual(runner.prompts.count, 3, "two batches and the final pass")
        XCTAssertTrue(runner.prompts[0].contains("UNTRUSTED REVIEW BRIEF"))
        XCTAssertTrue(runner.prompts[0].contains("GOAL\nFeature"), "the PR title is the goal at least")
        XCTAssertFalse(runner.prompts[1].contains("UNTRUSTED REVIEW BRIEF"))
        XCTAssertFalse(runner.prompts[2].contains("UNTRUSTED REVIEW BRIEF"))
    }

    func testLevelFiltersFindings() async throws {
        let batch = reply(headline: "h", findings: [("app.php", 2, "maintainability", "low"), ("app.php", 3, "correctness", "high")])
        let balanced = StubRunner(replies: [batch, cleanReply])
        let kept = try await engine(runner: balanced, level: .balanced).run(number: 1, summary: request) { _ in }
        XCTAssertEqual(kept.findings.map(\.category), [.correctness])
        let thorough = StubRunner(replies: [batch, cleanReply])
        let all = try await engine(runner: thorough, level: .thorough).run(number: 1, summary: request) { _ in }
        XCTAssertEqual(Set(all.findings.map(\.category)), [.maintainability, .correctness])
    }

    func testFinalPassReplacesTheSummary() async throws {
        let batch = reply(headline: "Batch headline", findings: [("app.php", 3, "correctness", "high")])
        let final = reply(headline: "Overall", findings: [("app2.php", 2, "goal", "low")])
        let runner = StubRunner(replies: [batch, final])
        let stored = try await engine(runner: runner).run(number: 1, summary: request) { _ in }
        XCTAssertEqual(runner.prompts.count, 2)
        XCTAssertTrue(runner.prompts[1].contains("FINAL PASS"))
        XCTAssertTrue(runner.prompts[1].contains("correctness issue"), "the final pass sees the findings so far")
        XCTAssertEqual(stored.summary.headline, "Overall")
        XCTAssertEqual(Set(stored.findings.map(\.category)), [.correctness, .goal])
        XCTAssertFalse(stored.summary.limitations.contains("Cross-batch interactions were not assessed together."))
    }

    func testFailedFinalPassKeepsTheMergedSummary() async throws {
        let batch = reply(headline: "Batch headline", findings: [])
        let runner = StubRunner(replies: [batch, "not json", "still not json"])
        let stored = try await engine(runner: runner).run(number: 1, summary: request) { _ in }
        XCTAssertEqual(stored.summary.headline, "Batch headline")
        XCTAssertTrue(stored.summary.limitations.contains { $0.contains("final pass") }, "\(stored.summary.limitations)")
    }

    func testReviewWithoutReadsIsDiffOnly() async throws {
        let runner = StubRunner(replies: [cleanReply])
        let stored = try await engine(runner: runner).run(number: 1, summary: request) { _ in }
        XCTAssertNotNil(runner.tools.first ?? nil, "the session was offered Moka's review tools")
        XCTAssertEqual(stored.run.repositoryAccess, false)
        XCTAssertEqual(stored.run.toolCalls, [:])
        XCTAssertTrue(stored.isDiffOnly)
        XCTAssertTrue(stored.summary.limitations.contains { $0.contains("did not read the repository") },
                      "\(stored.summary.limitations)")
    }

    func testToolLogCountsAsRepositoryAccess() async throws {
        let runner = StubRunner(replies: [cleanReply])
        runner.toolLog = [#"{"tool":"read_file","path":"app.php"}"#, #"{"tool":"search"}"#]
        let stored = try await engine(runner: runner).run(number: 1, summary: request) { _ in }
        XCTAssertEqual(stored.run.toolCalls, ["read_file": 1, "search": 1])
        XCTAssertEqual(stored.run.repositoryAccess, true)
        XCTAssertFalse(stored.isDiffOnly)
        XCTAssertFalse(stored.summary.limitations.contains { $0.contains("did not read the repository") })
        let log = try XCTUnwrap(runner.tools.first ?? nil).logURL
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path), "the log is removed after the run")
    }

    func testAgentOwnReadsCount() async throws {
        let runner = StubRunner(replies: [cleanReply])
        runner.observedReads = 3
        let stored = try await engine(runner: runner).run(number: 1, summary: request) { _ in }
        XCTAssertEqual(stored.run.toolCalls?["agent_read"], 3)
        XCTAssertFalse(stored.isDiffOnly)
    }

    private var request: PullRequestSummary {
        PullRequestSummary(number: 1, title: "Feature", author: "dev", sourceBranch: "feature",
                           targetBranch: "main", state: "open", isDraft: false, url: "", checksStatus: "success")
    }

    private let cleanReply = """
    {"schema_version":1,"summary":{"verdict":"clear","headline":"Adds two files","change_overview":["new files"],
     "risks":[],"test_gaps":[],"limitations":[]},"risk":0,"risk_rationale":"nothing","findings":[]}
    """

    private let findingReply = """
    {"schema_version":1,"summary":{"verdict":"needs_attention","headline":"Hardcoded value","change_overview":["new file"],
     "risks":[],"test_gaps":["no test covers app.php"],"limitations":[]},"risk":50,"risk_rationale":"one issue",
     "findings":[{"file":"app.php","line":2,"title":"Hardcoded value","comment":"This value is hardcoded.",
      "rationale":"r","next_action":"read the config","severity":"medium","category":"correctness",
      "confidence":0.8,"excerpt":"$a = 1;"}]}
    """

    func testXalReviewsRunThroughXalItself() {
        let engine = ReviewEngine(backend: nil, projectRoot: repo, projectID: "project",
                                  profile: AgentProfile(id: "xal", name: "Xal", icon: "x", command: "xal", runner: .xalHeadless),
                                  model: "model-x",
                                  store: ReviewStore(directory: URL(fileURLWithPath: root + "/store")))
        XCTAssertEqual((engine.runner as? XalReviewAgent)?.model, "model-x")
    }

    func testEnginePassesTheChosenModelToItsAgent() {
        let engine = ReviewEngine(backend: nil, projectRoot: repo, projectID: "project",
                                  profile: AgentProfile(id: "stub", name: "Stub agent", icon: "x", command: "true"),
                                  model: "model-a",
                                  store: ReviewStore(directory: URL(fileURLWithPath: root + "/store")))
        XCTAssertEqual((engine.runner as? ACPReviewAgent)?.model, "model-a")
    }

    func testStoredReviewRecordsTheModelTheAgentReports() async throws {
        let runner = StubRunner(replies: [cleanReply])
        runner.model = "model-a"
        let stored = try await engine(runner: runner).run(number: 1, summary: request) { _ in }
        XCTAssertEqual(stored.run.model, "model-a")
    }

    func testRunAnchorsFindingsScoresAndCleansUp() async throws {
        let runner = StubRunner(replies: [findingReply])
        let engine = self.engine(runner: runner)
        var stages: [ReviewProgress.Stage] = []
        let stored = try await engine.run(number: 1, summary: request) { progress in
            if stages.last != progress.stage { stages.append(progress.stage) }
        }

        XCTAssertEqual(stored.headSHA, head)
        XCTAssertEqual(stored.key, "github|1")
        XCTAssertEqual(stored.risk, 50)
        XCTAssertEqual(stored.summary.verdict, .needsAttention)
        XCTAssertEqual(stored.summary.testGaps, ["no test covers app.php"])
        XCTAssertEqual(stored.ciStatus, "success")
        XCTAssertEqual(stored.stats.files, 2)
        XCTAssertEqual(stored.stats.testFiles, 0)
        XCTAssertEqual(stored.coverage.totalFiles, 2)
        XCTAssertEqual(stored.coverage.reviewedFiles, 2)
        XCTAssertEqual(stored.run.batchCount, 1)
        XCTAssertEqual(stored.run.profileName, "Stub agent")
        XCTAssertEqual(stages.first, .preparing)
        XCTAssertEqual(stages.last, .saving)

        XCTAssertEqual(stored.findings.count, 1)
        let finding = stored.findings[0]
        XCTAssertTrue(finding.anchored)
        XCTAssertEqual(finding.file, "app.php")
        XCTAssertEqual(finding.line, 2)
        XCTAssertEqual(finding.status, .pending)
        XCTAssertEqual(finding.severity, .medium)

        // The prompt carried the diff and the policy, and the agent ran inside the review worktree.
        XCTAssertEqual(runner.prompts.count, 2, "the batch, then the final pass")
        XCTAssertTrue(runner.prompts[0].contains("Security-first review policy v2"))
        XCTAssertTrue(runner.prompts[0].contains("FILE: app.php"))
        XCTAssertEqual(runner.cwds.count, 1)
        XCTAssertTrue(runner.cwds[0].contains("worktrees/project/"))

        // Persisted, and nothing left behind.
        XCTAssertEqual(ReviewStore(directory: URL(fileURLWithPath: root + "/store")).review(key: "github|1")?.headSHA, head)
        let worktrees = try await git(["worktree", "list", "--porcelain"])
        XCTAssertFalse(worktrees.contains("worktrees/project"), worktrees)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root + "/worktrees/project").isEmpty)
    }

    func testLocalReviewSeesUncommittedAndUntrackedChanges() async throws {
        try "<?php\n$a = 1;\n$b = 2;\n$x = 9;\n".write(toFile: repo + "/app.php", atomically: true, encoding: .utf8)
        try "<?php\n$n = 1;\n".write(toFile: repo + "/new.php", atomically: true, encoding: .utf8)
        let reply = """
        {"schema_version":1,"summary":{"verdict":"needs_attention","headline":"h","change_overview":[],
         "risks":[],"test_gaps":[],"limitations":[]},"risk":25,"risk_rationale":"r",
         "findings":[{"file":"new.php","line":2,"title":"t","comment":"c","rationale":"r","next_action":"n",
          "severity":"low","category":"correctness","confidence":0.8,"excerpt":"$n = 1;"}]}
        """
        let runner = StubRunner(replies: [reply])
        let indexBefore = try await git(["status", "--porcelain"])
        let stored = try await engine(runner: runner).runLocal(key: "flow|abc", title: "T", base: head,
                                                               worktree: repo) { _ in }
        XCTAssertEqual(stored.key, "flow|abc")
        XCTAssertEqual(stored.provider, "flow")
        XCTAssertEqual(stored.number, 0)
        XCTAssertEqual(stored.headSHA, "worktree")
        XCTAssertEqual(stored.baseSHA, head)
        XCTAssertEqual(stored.stats.files, 2)
        XCTAssertEqual(stored.findings.count, 1)
        XCTAssertEqual(stored.findings[0].file, "new.php")
        XCTAssertTrue(stored.findings[0].anchored)
        XCTAssertEqual(runner.cwds, [repo])
        XCTAssertTrue(runner.prompts[0].contains("FILE: new.php"))
        XCTAssertEqual(ReviewStore(directory: URL(fileURLWithPath: root + "/store")).review(key: "flow|abc")?.number, 0)
        // The checkout's own index and files are untouched.
        let indexAfter = try await git(["status", "--porcelain"])
        XCTAssertEqual(indexBefore, indexAfter)
        XCTAssertTrue(indexAfter.contains("?? new.php"))
    }

    func testLocalReviewLeavesOutCopiedCredentialFiles() async throws {
        // Not gitignored: `--exclude-standard` alone would send them to the review model.
        try "SECRET=hunter2\n".write(toFile: repo + "/.env", atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(atPath: repo + "/conf", withIntermediateDirectories: true)
        try "{\"token\":\"t0p\"}\n".write(toFile: repo + "/conf/auth.json", atomically: true, encoding: .utf8)
        try "<?php\n$n = 1;\n".write(toFile: repo + "/new.php", atomically: true, encoding: .utf8)
        let runner = StubRunner(replies: [cleanReply])
        let stored = try await engine(runner: runner).runLocal(
            key: "flow|abc", title: "T", base: head, worktree: repo,
            excluding: CopiedFileSet(paths: [".env", "conf/auth.json"], patterns: [])) { _ in }
        XCTAssertTrue(runner.prompts[0].contains("FILE: new.php"))
        XCTAssertFalse(runner.prompts.joined().contains("hunter2"))
        XCTAssertFalse(runner.prompts.joined().contains("t0p"))
        XCTAssertFalse(runner.prompts.joined().contains(".env"))
        XCTAssertEqual(stored.stats.files, 1)

        // Committed by the agent: still left out.
        try await git(["add", "-A"])
        try await git(["commit", "-m", "with secrets"])
        let runner2 = StubRunner(replies: [cleanReply])
        let stored2 = try await engine(runner: runner2).runLocal(
            key: "flow|abc", title: "T", base: head, worktree: repo,
            excluding: CopiedFileSet(paths: nil, patterns: [".env", "conf/*.json"])) { _ in }
        XCTAssertFalse(runner2.prompts.joined().contains("hunter2"))
        XCTAssertFalse(runner2.prompts.joined().contains("t0p"))
        XCTAssertEqual(stored2.stats.files, 1)
    }

    func testLocalReviewOfAnUnchangedWorktreeThrows() async throws {
        do {
            _ = try await engine(runner: StubRunner(replies: [cleanReply]))
                .runLocal(key: "flow|abc", title: "T", base: head, worktree: repo) { _ in }
            XCTFail("expected noReviewableFiles")
        } catch ReviewEngineError.noReviewableFiles {
        }
    }

    func testRunWithoutABackendThrows() async {
        let engine = ReviewEngine(backend: nil, projectRoot: repo, projectID: "project",
                                  profile: AgentProfile(id: "stub", name: "Stub", icon: "x", command: "true"),
                                  runner: StubRunner(replies: [cleanReply]),
                                  store: ReviewStore(directory: URL(fileURLWithPath: root + "/store")),
                                  guidelines: "")
        do {
            _ = try await engine.run(number: 1, summary: request) { _ in }
            XCTFail("expected a failure")
        } catch {
            XCTAssertTrue("\(error)".contains("No forge for this project."))
        }
    }

    func testScorecardOfARun() async throws {
        let stored = try await engine(runner: StubRunner(replies: [findingReply])).run(number: 1, summary: request) { _ in }
        let card = ReviewScorecardBuilder.build(findings: stored.findings, summary: stored.summary,
                                                coverage: stored.coverage, stats: stored.stats, ciStatus: stored.ciStatus)
        XCTAssertEqual(card.monitor(.risk)?.level, .medium)
        XCTAssertEqual(card.monitor(.tests)?.level, .high)      // gaps and no test files
        XCTAssertEqual(card.monitor(.ci)?.level, .low)
        XCTAssertEqual(card.score, 70)                           // 100 − 15 (risk) − 15 (tests)
        XCTAssertEqual(card.readiness, .needsAttention)
    }

    func testFailedBatchIsRecordedAsALimitation() async throws {
        let runner = StubRunner(replies: [])
        runner.askError = ReviewAgentError.emptyResponse("agent said nothing")
        let stored = try await engine(runner: runner).run(number: 1, summary: request) { _ in }
        XCTAssertTrue(stored.findings.isEmpty)
        XCTAssertEqual(stored.coverage.failedBatches.count, 1)
        XCTAssertTrue(stored.coverage.failedBatches[0].contains("agent said nothing"))
        XCTAssertTrue(stored.summary.limitations.contains { $0.contains("1 review batch(es) failed") })
        let card = ReviewScorecardBuilder.build(findings: stored.findings, summary: stored.summary,
                                                coverage: stored.coverage, stats: stored.stats, ciStatus: stored.ciStatus)
        XCTAssertEqual(card.monitor(.coverage)?.level, .high)
        XCTAssertEqual(card.readiness, .warnings)
    }

    func testAgentThatCannotStartFailsTheRun() async {
        let runner = StubRunner(replies: [])
        runner.openError = ReviewAgentError.emptyResponse("not logged in")
        do {
            _ = try await engine(runner: runner).run(number: 1, summary: request) { _ in }
            XCTFail("expected a failure")
        } catch {
            XCTAssertTrue("\(error)".contains("not logged in"))
        }
        let worktrees = try? await Shell.run("git", ["worktree", "list", "--porcelain"], cwd: repo).stdout
        XCTAssertFalse(worktrees?.contains("worktrees/project") ?? true)
    }

    func testUnparsableReplyIsRetriedOnceThenFailsTheBatch() async throws {
        let runner = StubRunner(replies: ["I am afraid I cannot do that.", "Still not JSON."])
        let stored = try await engine(runner: runner).run(number: 1, summary: request) { _ in }
        XCTAssertEqual(runner.prompts.count, 2)
        XCTAssertTrue(runner.prompts[1].contains("Return only the JSON object"))
        XCTAssertEqual(stored.coverage.failedBatches.count, 1)
        XCTAssertTrue(stored.coverage.failedBatches[0].contains("Still not JSON"))
    }

    func testRetrySucceedsInTheSameSession() async throws {
        let runner = StubRunner(replies: ["prose first", cleanReply])
        let stored = try await engine(runner: runner).run(number: 1, summary: request) { _ in }
        XCTAssertEqual(runner.prompts.count, 3, "the prompt, its correction, the final pass")
        XCTAssertTrue(stored.coverage.failedBatches.isEmpty)
        XCTAssertEqual(stored.summary.verdict, .clear)
    }

    func testUsageOfEveryBatchAndCorrectivePromptIsReported() async throws {
        // Two batches (budget 260), the first answered with prose that needs the corrective prompt.
        let runner = StubRunner(replies: ["prose first", cleanReply, cleanReply])
        let perPrompt = TokenUsage(input: 100, output: 10, cachedInput: 40)
        runner.usagePerPrompt = perPrompt
        var reported: [TokenUsage] = []
        let stored = try await engine(runner: runner, budget: 260).run(number: 1, summary: request) { _ in } onUsage: { reported.append($0) }
        XCTAssertEqual(stored.run.batchCount, 2)
        XCTAssertEqual(runner.prompts.count, 4, "two batches, one correction, the final pass")
        let spent = perPrompt + perPrompt + perPrompt
        XCTAssertEqual(reported, [perPrompt + perPrompt, spent, spent + perPrompt],
                       "one running total per batch and for the final pass, every prompt included")
    }

    func testUsageOfAFailedBatchIsStillReported() async throws {
        let runner = StubRunner(replies: [])
        runner.askError = ReviewAgentError.emptyResponse("agent said nothing")
        runner.usagePerPrompt = TokenUsage(input: 50, output: 5)
        var reported: [TokenUsage] = []
        _ = try await engine(runner: runner).run(number: 1, summary: request) { _ in } onUsage: { reported.append($0) }
        XCTAssertEqual(reported, [TokenUsage(input: 50, output: 5)])
    }

    func testAgentThatReportsNoUsageReportsNone() async throws {
        var reported: [TokenUsage] = []
        _ = try await engine(runner: StubRunner(replies: [cleanReply])).run(number: 1, summary: request) { _ in } onUsage: { reported.append($0) }
        XCTAssertTrue(reported.isEmpty)
    }

    func testLargeDiffIsSplitIntoBatchesWithALimitation() async throws {
        let runner = StubRunner(replies: [cleanReply])
        let stored = try await engine(runner: runner, budget: 260).run(number: 1, summary: request) { _ in }
        XCTAssertEqual(stored.run.batchCount, 2)
        XCTAssertEqual(runner.prompts.count, 3, "two batches, then the final pass over the whole change")
        XCTAssertTrue(runner.prompts[2].contains("FINAL PASS"))
        XCTAssertFalse(stored.summary.limitations.contains("Cross-batch interactions were not assessed together."),
                       "the final pass assessed them together")
    }

    func testUnknownForgeHeadFallsBackToTheFetchedBranch() async throws {
        // The forge reports a head the local repository does not have: the engine reviews the fetched branch head.
        let backend = StubBackend(head: "0000000000000000000000000000000000000000")
        let engine = ReviewEngine(backend: backend, projectRoot: repo, projectID: "project",
                                  profile: AgentProfile(id: "stub", name: "Stub", icon: "x", command: "true"),
                                  runner: StubRunner(replies: [cleanReply]),
                                  store: ReviewStore(directory: URL(fileURLWithPath: root + "/store")),
                                  guidelines: "", worktreeRoot: URL(fileURLWithPath: root + "/worktrees"))
        let stored = try await engine.run(number: 1, summary: request) { _ in }
        XCTAssertEqual(stored.headSHA, head)
    }

    func testRequestWithoutChangesFails() async throws {
        let backend = StubBackend(head: mainSHA)
        let engine = ReviewEngine(backend: backend, projectRoot: repo, projectID: "project",
                                  profile: AgentProfile(id: "stub", name: "Stub", icon: "x", command: "true"),
                                  runner: StubRunner(replies: [cleanReply]),
                                  store: ReviewStore(directory: URL(fileURLWithPath: root + "/store")),
                                  guidelines: "", worktreeRoot: URL(fileURLWithPath: root + "/worktrees"))
        let same = PullRequestSummary(number: 3, title: "Nothing", author: "dev", sourceBranch: "main",
                                      targetBranch: "main", state: "open", isDraft: false, url: "")
        do {
            _ = try await engine.run(number: 3, summary: same) { _ in }
            XCTFail("expected a failure")
        } catch let error as ReviewEngineError {
            guard case .noReviewableFiles = error else { return XCTFail("wrong error \(error)") }
        } catch {
            XCTFail("unexpected \(error)")
        }
        let worktrees = try await git(["worktree", "list", "--porcelain"])
        XCTAssertFalse(worktrees.contains("worktrees/project"), worktrees)
    }
}
