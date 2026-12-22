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
    /// The prompts (counted from 0, over every session) the agent does not answer in time. Like a stopped agent, the
    /// session answers nothing after one.
    var timeouts: Set<Int> = []
    /// Answers the second check of the findings, given its prompt. By default every finding stands, without evidence.
    var check: ((String) throws -> String)?
    private var _checks: [String] = []
    /// The prompts of the second check; `prompts` has the others.
    var checks: [String] { lock.lock(); defer { lock.unlock() }; return _checks }
    private var asked = 0

    init(replies: [String]) { self.replies = replies }

    var prompts: [String] { lock.lock(); defer { lock.unlock() }; return _prompts }
    var cwds: [String] { lock.lock(); defer { lock.unlock() }; return _cwds }
    /// The tools each opened session was given.
    var tools: [ReviewToolsSpec?] { lock.lock(); defer { lock.unlock() }; return _tools }

    /// The files each opened session was told to leave out.
    var excluded: [CopiedFileSet] { lock.lock(); defer { lock.unlock() }; return _excluded }
    private var _excluded: [CopiedFileSet] = []

    func open(cwd: String, tools: ReviewToolsSpec?, excluding: CopiedFileSet,
              onProgress: @escaping @Sendable (String) -> Void) async throws -> any ReviewAgentSession {
        lock.withLock { _cwds.append(cwd); _tools.append(tools); _excluded.append(excluding) }
        if let openError { throw openError }
        if let tools, !toolLog.isEmpty {
            try Data(toolLog.map { $0 + "\n" }.joined().utf8).write(to: tools.logURL)
        }
        return StubSession(runner: self, model: model)
    }

    private var checking = false

    /// The same answer for every finding in `prompt`.
    static func answers(_ prompt: String, _ answer: String) -> String {
        let ids = prompt.split(separator: "\n").compactMap { line -> Int? in
            line.hasPrefix("[") ? line.dropFirst().firstIndex(of: "]").flatMap { Int(line[line.index(after: line.startIndex)..<$0]) } : nil
        }
        return #"{"schema_version":1,"checks":[\#(ids.map { #"{"id":\#($0),\#(answer)}"# }.joined(separator: ","))]}"#
    }

    func next(for prompt: String) throws -> String {
        if let askError { throw askError }
        return try lock.withLock {
            defer { asked += 1 }
            if timeouts.contains(asked) { throw ReviewAgentError.timedOut(600) }
            if prompt.hasPrefix("CHECK THESE FINDINGS") || prompt.hasPrefix("MORE FINDINGS TO CHECK") || checking {
                checking = true
                _checks.append(prompt)
                return try check?(prompt) ?? Self.answers(prompt, #""verdict":"confirmed""#)
            }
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
    private var stopped = false
    init(runner: StubRunner, model: String? = nil) { self.runner = runner; self.reportedModel = model }
    /// The prompt is spent on before the reply arrives, so a failed prompt counts too.
    func ask(_ prompt: String) async throws -> String {
        guard !lock.withLock({ stopped }) else { throw ReviewAgentError.emptyResponse("The agent exited.") }
        if let usage = runner.usagePerPrompt { lock.withLock { total = total + usage } }
        do { return try runner.next(for: prompt) } catch {
            if case ReviewAgentError.timedOut = error { lock.withLock { stopped = true } }
            throw error
        }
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

    /// Room for one of the two changed files per prompt.
    private let twoBatches = 80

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
        _ = try await engine(runner: runner, budget: twoBatches).run(number: 1, summary: request) { _ in }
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
        let runner = StubRunner(replies: [batch, cleanReply, final])
        let stored = try await engine(runner: runner, budget: twoBatches).run(number: 1, summary: request) { _ in }
        XCTAssertEqual(runner.prompts.count, 3)
        XCTAssertTrue(runner.prompts[2].contains("FINAL PASS"))
        XCTAssertTrue(runner.prompts[2].contains("correctness issue"), "the final pass sees the findings so far")
        XCTAssertEqual(stored.summary.headline, "Overall")
        XCTAssertEqual(Set(stored.findings.map(\.category)), [.correctness, .goal])
        XCTAssertFalse(stored.summary.limitations.contains("Cross-batch interactions were not assessed together."))
    }

    func testFailedFinalPassKeepsTheMergedSummary() async throws {
        let batch = reply(headline: "Batch headline", findings: [])
        let runner = StubRunner(replies: [batch, batch, "not json", "still not json"])
        let stored = try await engine(runner: runner, budget: twoBatches).run(number: 1, summary: request) { _ in }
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
        XCTAssertEqual(runner.prompts.count, 1, "one batch is the whole change")
        XCTAssertTrue(runner.prompts[0].contains("REVIEW POLICY v3"))
        XCTAssertTrue(runner.prompts[0].contains("FILE: app.php"))
        XCTAssertTrue(runner.prompts[0].contains("2 + $a = 1;"), "the lines are numbered")
        XCTAssertTrue(runner.prompts[0].contains("* app2.php: added, +2 −0"), "and the changed files listed")
        XCTAssertEqual(runner.checks.count, 1, "its finding is checked")
        XCTAssertEqual(runner.cwds.count, 2, "in a session of its own")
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
        XCTAssertEqual(Set(runner.cwds), [repo])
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

    // MARK: Sessions, incomplete runs and runs again

    /// A timeout stops the agent, so the batches after it need a session of their own.
    func testABatchThatTimesOutDoesNotTakeTheOthersWithIt() async throws {
        let runner = StubRunner(replies: [reply(headline: "Second", findings: [("app2.php", 2, "correctness", "high")]), cleanReply])
        runner.timeouts = [0]
        runner.usagePerPrompt = TokenUsage(input: 100, output: 10)
        var reported: [TokenUsage] = []
        let stored = try await engine(runner: runner, budget: twoBatches).run(number: 1, summary: request) { _ in } onUsage: { reported.append($0) }
        XCTAssertEqual(runner.cwds.count, 3, "a new session for the rest of the review, and one for the check")
        XCTAssertEqual(stored.coverage.failedBatches.count, 1, "\(stored.coverage.failedBatches)")
        XCTAssertEqual(stored.findings.map(\.file), ["app2.php"])
        XCTAssertTrue(runner.prompts[0].contains("UNTRUSTED REVIEW BRIEF"), "the new session has not read the brief")
        XCTAssertTrue(runner.prompts.last?.contains("FINAL PASS") == true)
        XCTAssertEqual(reported.last, TokenUsage(input: 400, output: 40), "every session's tokens")
    }

    /// Nothing was reviewed: that is a failure to report, not a review without findings.
    func testAReviewWhoseEveryBatchFailedThrowsAndKeepsTheStoredOne() async throws {
        let store = ReviewStore(directory: URL(fileURLWithPath: root + "/store"))
        let good = try await engine(runner: StubRunner(replies: [findingReply])).run(number: 1, summary: request) { _ in }
        let runner = StubRunner(replies: [])
        runner.askError = ReviewAgentError.emptyResponse("agent said nothing")
        do {
            _ = try await engine(runner: runner).run(number: 1, summary: request) { _ in }
            XCTFail("expected a failure")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("agent said nothing"), error.localizedDescription)
        }
        XCTAssertEqual(store.review(key: "github|1")?.run.runID, good.run.runID)
    }

    /// Running the review again keeps what the user decided, also when lines moved and the agent worded it differently.
    func testRunningAgainKeepsTheUsersDecisions() async throws {
        let store = ReviewStore(directory: URL(fileURLWithPath: root + "/store"))
        func finding(_ file: String, _ line: Int, _ title: String, _ excerpt: String) -> String {
            #"{"file":"\#(file)","line":\#(line),"title":"\#(title)","comment":"c","rationale":"r","next_action":"n","severity":"high","category":"correctness","confidence":0.9,"excerpt":"\#(excerpt)"}"#
        }
        func review(_ findings: [String]) -> String {
            #"{"schema_version":1,"summary":{"verdict":"needs_changes","headline":"h","change_overview":[],"risks":[],"test_gaps":[],"limitations":[]},"risk":50,"risk_rationale":"r","findings":[\#(findings.joined(separator: ","))]}"#
        }
        let first = try await engine(runner: StubRunner(replies: [review([
            finding("app.php", 2, "Hardcoded value for a", "$a = 1;"), finding("app.php", 3, "Unused variable b", "$b = 2;"),
            finding("app2.php", 2, "Magic number in c", "$c = 3;"),
        ])])).run(number: 1, summary: request) { _ in }
        XCTAssertEqual(first.findings.count, 3)
        try store.update(key: first.key) { r in
            r.findings[0].status = .posted
            r.findings[1].status = .rejected
            r.findings[2].status = .edited
            r.findings[2].comment = "My own words"
            r.findings.append(ReviewFinding(id: "manual-1", file: "app.php", line: 3, title: "", comment: "Mine", rationale: "",
                                            nextAction: "", severity: .info, category: .unknown, excerpt: "$b = 2;", anchored: true,
                                            status: .accepted))
        }

        // Two lines go in above: every finding of app.php moves.
        try "<?php\n// one\n// two\n$a = 1;\n$b = 2;\n".write(toFile: repo + "/app.php", atomically: true, encoding: .utf8)
        try await git(["commit", "-am", "comments"])
        try await git(["push", "origin", "feature"])
        head = try await git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let again = try await engine(runner: StubRunner(replies: [review([
            finding("app.php", 4, "The value of a is hardcoded", "$a = 1;"), finding("app.php", 5, "Variable b is unused", "$b = 2;"),
            finding("app2.php", 2, "Magic number in c", "$c = 3;"), finding("app.php", 1, "Missing strict types", "<?php"),
        ])])).run(number: 1, summary: request) { _ in }

        func status(_ line: Int, _ file: String = "app.php") -> FindingStatus? {
            again.findings.first { $0.file == file && $0.line == line && !$0.id.hasPrefix("manual-") }?.status
        }
        XCTAssertEqual(status(4), .posted, "posted findings are not offered for posting again")
        XCTAssertEqual(status(5), .rejected)
        XCTAssertEqual(status(2, "app2.php"), .edited)
        XCTAssertEqual(again.findings.first { $0.file == "app2.php" }?.comment, "My own words")
        XCTAssertEqual(status(1), .pending, "a new finding needs a decision")
        let mine = again.findings.first { $0.id == "manual-1" }
        XCTAssertEqual(mine?.comment, "Mine", "the user's own comments stay")
        XCTAssertEqual(mine?.line, 5, "on the line they are about")
        XCTAssertEqual(store.review(key: "github|1")?.findings.map(\.status), again.findings.map(\.status))
    }

    /// A dismissed finding the agent does not mention once stays dismissed when it comes back.
    func testADismissedFindingIsRememberedWhileTheAgentDoesNotReportIt() async throws {
        let store = ReviewStore(directory: URL(fileURLWithPath: root + "/store"))
        let first = try await engine(runner: StubRunner(replies: [findingReply])).run(number: 1, summary: request) { _ in }
        try store.update(key: first.key) { $0.findings[0].status = .rejected }
        let clean = try await engine(runner: StubRunner(replies: [cleanReply])).run(number: 1, summary: request) { _ in }
        XCTAssertTrue(clean.findings.isEmpty)
        let third = try await engine(runner: StubRunner(replies: [findingReply])).run(number: 1, summary: request) { _ in }
        XCTAssertEqual(third.findings.map(\.status), [.rejected])
    }

    // MARK: The second check

    private func check(_ answer: String) -> (String) throws -> String { { StubRunner.answers($0, answer) } }

    /// The check has its own session and drops what the code disproves; the review then says so and weighs less.
    func testARefutedFindingIsLeftOut() async throws {
        let runner = StubRunner(replies: [findingReply])
        runner.check = check(#""verdict":"refuted","evidence":"$b = 2;","evidence_file":"app.php","evidence_line":3"#)
        let stored = try await engine(runner: runner).run(number: 1, summary: request) { _ in }
        XCTAssertTrue(stored.findings.isEmpty)
        XCTAssertEqual(stored.verdict, .clear, "the agent's own verdict was about a finding that is gone")
        XCTAssertEqual(stored.risk, 25)
        XCTAssertTrue(stored.summary.limitations.contains { $0.contains("1 finding did not hold up") }, "\(stored.summary.limitations)")
    }

    func testACheckWithoutEvidenceOnlyLowersTheFinding() async throws {
        let runner = StubRunner(replies: [findingReply])
        runner.check = check(#""verdict":"refuted","evidence":"if ($safe) return;","evidence_file":"app.php","evidence_line":3"#)
        let stored = try await engine(runner: runner).run(number: 1, summary: request) { _ in }
        XCTAssertEqual(stored.findings.map(\.severity), [.low])
        XCTAssertEqual(stored.findings.map(\.check), [.unproven])
        XCTAssertEqual(stored.verdict, .needsAttention)
    }

    func testAConfirmedFindingKeepsItsEvidence() async throws {
        let runner = StubRunner(replies: [findingReply])
        runner.check = check(#""verdict":"confirmed","evidence":"$a = 1;","evidence_file":"app.php","evidence_line":2"#)
        let stored = try await engine(runner: runner).run(number: 1, summary: request) { _ in }
        XCTAssertEqual(stored.findings.first?.check, .confirmed)
        XCTAssertEqual(stored.findings.first?.evidence, "app.php:2  $a = 1;")
        XCTAssertEqual(ReviewStore(directory: URL(fileURLWithPath: root + "/store")).review(key: "github|1")?.findings.first?.check, .confirmed)
    }

    /// Nothing to check costs nothing, and a check that fails does not take the review with it.
    func testTheCheckIsSkippedOrFailsQuietly() async throws {
        let clean = StubRunner(replies: [cleanReply])
        _ = try await engine(runner: clean).run(number: 1, summary: request) { _ in }
        XCTAssertEqual(clean.cwds.count, 1)
        XCTAssertTrue(clean.checks.isEmpty)

        let failing = StubRunner(replies: [findingReply])
        failing.check = { _ in throw ReviewAgentError.emptyResponse("gone") }
        let stored = try await engine(runner: failing).run(number: 1, summary: request) { _ in }
        XCTAssertEqual(stored.findings.map(\.severity), [.medium])
        XCTAssertNil(stored.findings.first?.check)
        XCTAssertTrue(stored.summary.limitations.contains { $0.contains("second check") }, "\(stored.summary.limitations)")
    }

    // MARK: Reviews after the first

    /// A new push: only what changed since is read, and the open findings are checked for whether they were fixed.
    func testAReviewAfterAPushBuildsOnTheLastOne() async throws {
        let first = reply(headline: "First", findings: [("app.php", 2, "correctness", "high"), ("app.php", 3, "security", "high"), ("app2.php", 2, "usability", "high")])
        _ = try await engine(runner: StubRunner(replies: [first])).run(number: 1, summary: request) { _ in }
        let before = head
        try "<?php\n$a = 1;\n$b = safe();\n$d = 4;\n".write(toFile: repo + "/app.php", atomically: true, encoding: .utf8)
        try await git(["commit", "-am", "fix"])
        try await git(["push", "origin", "feature"])
        head = try await git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)

        let runner = StubRunner(replies: [reply(headline: "Second", findings: [("app.php", 4, "performance", "medium")])])
        runner.check = { prompt in
            let ids = prompt.split(separator: "\n").filter { $0.hasPrefix("[") }.enumerated().map { i, line -> String in
                line.contains("security issue") ? #"{"id":\#(i + 1),"verdict":"refuted","evidence":"$b = safe();","evidence_file":"app.php","evidence_line":3}"#
                    : line.contains("usability") ? #"{"id":\#(i + 1),"verdict":"unproven"}"#
                    : line.contains("correctness") ? #"{"id":\#(i + 1),"verdict":"confirmed","evidence":"$a = 1;","evidence_file":"app.php","evidence_line":2}"#
                    : #"{"id":\#(i + 1),"verdict":"confirmed","evidence":"$d = 4;","evidence_file":"app.php","evidence_line":4}"#
            }
            return #"{"checks":[\#(ids.joined(separator: ","))]}"#
        }
        let second = try await engine(runner: runner).run(number: 1, summary: request) { _ in }
        XCTAssertEqual(second.run.since, before)
        let prompt = try XCTUnwrap(runner.prompts.first)
        XCTAssertFalse(prompt.contains("FILE: app2.php"), "not changed since")
        XCTAssertTrue(prompt.contains("app2.php: added, +2 −0 (not changed since the last review)"), prompt)
        XCTAssertTrue(prompt.contains("app.php:3 [high] security issue"), "what was reported already")
        XCTAssertEqual(second.fixed?.map(\.title), ["security issue"])
        func history(_ title: String) -> FindingHistory?? { second.findings.first { $0.title == title }.map(\.history) }
        XCTAssertEqual(history("correctness issue"), .stillPresent)
        XCTAssertEqual(history("performance issue"), .new)
        XCTAssertEqual(history("usability issue"), .some(nil), "no answer: it stays open")
        XCTAssertEqual(second.findings.count, 3)
        XCTAssertEqual(second.coverage.reviewedFiles, 2)
        XCTAssertTrue(second.coverage.isComplete)

        // The same revision again is a review from nothing.
        let third = StubRunner(replies: [cleanReply])
        let again = try await engine(runner: third).run(number: 1, summary: request) { _ in }
        XCTAssertNil(again.run.since)
        XCTAssertTrue(third.prompts[0].contains("FILE: app2.php"))
        XCTAssertFalse(third.prompts[0].contains("PREVIOUS REVIEW"))
        XCTAssertTrue(again.findings.isEmpty)
    }

    /// What the last review could not read, or read at another level, is read now.
    func testAnIncompleteReviewIsNotBuiltOn() async throws {
        let store = ReviewStore(directory: URL(fileURLWithPath: root + "/store"))
        for change in [{ $0.coverage.failedBatches = ["Batch 1: no answer"] }, { $0.run.level = "essential" }, { $0.run.level = nil }] as [(inout StoredReview) -> Void] {
            _ = try await engine(runner: StubRunner(replies: [cleanReply])).run(number: 1, summary: request) { _ in }
            try store.update(key: "github|1", change)
            try "<?php\n$a = 1;\n$b = \(UUID().hashValue);\n".write(toFile: repo + "/app.php", atomically: true, encoding: .utf8)
            try await git(["commit", "-am", "more"])
            try await git(["push", "origin", "feature"])
            head = try await git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let runner = StubRunner(replies: [cleanReply])
            let next = try await engine(runner: runner).run(number: 1, summary: request) { _ in }
            XCTAssertNil(next.run.since)
            XCTAssertTrue(runner.prompts[0].contains("FILE: app2.php"))
        }
    }

    /// The reviewer is told what the user dismissed, and it is not checked again.
    func testDismissedFindingsAreNamedToTheReviewer() async throws {
        let store = ReviewStore(directory: URL(fileURLWithPath: root + "/store"))
        _ = try await engine(runner: StubRunner(replies: [findingReply])).run(number: 1, summary: request) { _ in }
        try store.update(key: "github|1") { $0.findings[0].status = .rejected }
        let runner = StubRunner(replies: [findingReply])
        let again = try await engine(runner: runner).run(number: 1, summary: request) { _ in }
        XCTAssertTrue(runner.prompts[0].contains("Dismissed by the user. Do not bring them up again:\n- app.php:2 [medium] Hardcoded value"))
        XCTAssertTrue(runner.checks.isEmpty)
        XCTAssertEqual(again.findings.map(\.status), [.rejected])
        XCTAssertEqual(again.verdict, .clear)
    }

    /// The next round of a local review: a fixed finding goes, one that is still there keeps blocking.
    func testALocalReviewChecksWhatItFoundBefore() async throws {
        let first = reply(headline: "h", findings: [("app.php", 2, "correctness", "high"), ("app2.php", 2, "security", "high")])
        _ = try await engine(runner: StubRunner(replies: [first])).runLocal(key: "flow|abc", title: "T", base: mainSHA, worktree: repo) { _ in }
        try "<?php\n$a = config();\n$b = 2;\n".write(toFile: repo + "/app.php", atomically: true, encoding: .utf8)
        let runner = StubRunner(replies: [cleanReply])
        runner.check = { prompt in
            XCTAssertEqual(prompt.components(separatedBy: "EARLIER ").count - 1, 2)
            return #"{"checks":[{"id":1,"verdict":"refuted","evidence":"$a = config();","evidence_file":"app.php","evidence_line":2},{"id":2,"verdict":"unproven"}]}"#
        }
        let second = try await engine(runner: runner).runLocal(key: "flow|abc", title: "T", base: mainSHA, worktree: repo) { _ in }
        XCTAssertEqual(second.fixed?.map(\.file), ["app.php"])
        XCTAssertEqual(second.findings.map(\.file), ["app2.php"])
        XCTAssertTrue(runner.prompts[0].contains("FILE: app2.php"), "everything is read again")
        XCTAssertEqual(second.verdict, .needsChanges)
    }

    /// A loop stores each pass under a key of its own; the next pass goes on from the last one.
    func testAPassOfALoopGoesOnFromTheLastOne() async throws {
        let first = reply(headline: "h", findings: [("app.php", 2, "correctness", "high"), ("app.php", 3, "security", "high")])
        _ = try await engine(runner: StubRunner(replies: [first])).runLocal(key: "flow|1", title: "T", base: mainSHA, worktree: repo) { _ in }
        let store = ReviewStore(directory: URL(fileURLWithPath: root + "/store"))
        try store.update(key: "flow|1") { $0.findings[1].status = .rejected }
        var brief = ReviewBrief(goal: "T")
        brief.previousReview = "flow|1"
        let runner = StubRunner(replies: [first])
        let second = try await engine(runner: runner).runLocal(key: "flow|2", title: "T", base: mainSHA, worktree: repo, brief: brief) { _ in }
        XCTAssertEqual(second.key, "flow|2")
        XCTAssertEqual(second.findings.first { $0.category == .correctness }?.history, .stillPresent)
        XCTAssertEqual(second.findings.first { $0.category == .security }?.status, .rejected, "a dismissal lasts")
        XCTAssertTrue(runner.prompts[0].contains("PREVIOUS REVIEW"))
        XCTAssertNil(store.review(key: "flow|1")?.findings.first?.history, "the last pass stays as it was")
    }

    func testRiskFollowsTheFindingsThatAreLeft() {
        func finding(_ severity: FindingSeverity) -> ReviewFinding {
            ReviewFinding(id: "x", file: "a", line: 1, title: "t", comment: "c", rationale: "", nextAction: "", severity: severity,
                          category: .correctness, anchored: true)
        }
        XCTAssertEqual(ReviewEngine.risk(0, findings: [finding(.high)], lowered: false), 50, "never below its most serious finding")
        XCTAssertEqual(ReviewEngine.risk(75, findings: [finding(.low)], lowered: false), 75, "a risk of its own reasons stands")
        XCTAssertEqual(ReviewEngine.risk(75, findings: [finding(.low)], lowered: true), 25)
        XCTAssertEqual(ReviewEngine.risk(100, findings: [], lowered: true), 25)
    }

    /// Git pairs a file with where it was moved to, also when the user has not staged either, and the index stays as it was.
    func testALocalReviewSeesMovedFiles() async throws {
        let body = (1...30).map { "$line\($0) = \($0);" }.joined(separator: "\n") + "\n"
        try body.write(toFile: repo + "/long.php", atomically: true, encoding: .utf8)
        try await git(["add", "-A"]); try await git(["commit", "-m", "long"])
        let base = try await git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        try FileManager.default.moveItem(atPath: repo + "/long.php", toPath: repo + "/moved here.php")
        try (body + "$more = 1;\n").write(toFile: repo + "/moved here.php", atomically: true, encoding: .utf8)
        let index = try Data(contentsOf: URL(fileURLWithPath: repo + "/.git/index"))
        let runner = StubRunner(replies: [cleanReply])
        let stored = try await engine(runner: runner).runLocal(key: "flow|abc", title: "T", base: base, worktree: repo) { _ in }
        XCTAssertEqual(stored.stats.files, 1)
        XCTAssertEqual(stored.stats.additions, 1)
        XCTAssertTrue(runner.prompts[0].contains("moved here.php: renamed from long.php, +1 −0"), runner.prompts[0])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: repo + "/.git/index")), index)
    }

    /// The text around a change comes from the file on disk; what a link leads to is not part of the change.
    func testALinkIsNotFollowedForContext() async throws {
        try "SECRET=hunter2\n".write(toFile: repo + "/.env", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: repo + "/settings", withDestinationPath: ".env")
        let runner = StubRunner(replies: [cleanReply])
        _ = try await engine(runner: runner).runLocal(key: "flow|abc", title: "T", base: head, worktree: repo,
                                                      excluding: CopiedFileSet(paths: [".env"], patterns: [])) { _ in }
        XCTAssertTrue(runner.prompts[0].contains("FILE: settings"))
        XCTAssertFalse(runner.prompts[0].contains("hunter2"))
    }

    // MARK: What the reviewer may read

    /// A review checks out the request's own files: the project's credential files are not copied next to them.
    func testTheReviewToolsLearnWhichFilesToKeepBack() async throws {
        try "SECRET=hunter2\n".write(toFile: repo + "/.env", atomically: true, encoding: .utf8)
        try "<?php\n$n = 1;\n".write(toFile: repo + "/new.php", atomically: true, encoding: .utf8)
        let runner = StubRunner(replies: [cleanReply])
        _ = try await engine(runner: runner).runLocal(key: "flow|abc", title: "T", base: head, worktree: repo,
                                                      excluding: CopiedFileSet(paths: [".env"], patterns: [])) { _ in }
        let spec = try XCTUnwrap(runner.tools.first ?? nil)
        let server = try XCTUnwrap(ReviewTools.excluded(in: [spec.command] + spec.args))
        for set in [server, try XCTUnwrap(runner.excluded.first)] {
            XCTAssertTrue(set.contains(".env"))
            XCTAssertFalse(set.contains("new.php"))
        }
    }

    // MARK: Files that cannot be reviewed

    /// The only change is too big to send: the user is told so, not that there is nothing to review.
    func testAChangeTooBigToReviewSaysSo() async throws {
        let line = String(repeating: "x", count: 400)
        try line.write(toFile: repo + "/app.php", atomically: true, encoding: .utf8)
        try await git(["checkout", "app2.php"])
        do {
            _ = try await engine(runner: StubRunner(replies: [cleanReply]), budget: 200)
                .runLocal(key: "flow|abc", title: "T", base: head, worktree: repo) { _ in }
            XCTFail("expected a failure")
        } catch ReviewEngineError.nothingReviewed(let skipped) {
            XCTAssertEqual(skipped.map(\.path), ["app.php"])
            XCTAssertTrue(ReviewEngineError.nothingReviewed(skipped).localizedDescription.contains("app.php"))
            XCTAssertTrue(ReviewEngineError.nothingReviewed(skipped).localizedDescription.contains("too large"))
        }
    }

    func testCoverageKnowsWhetherEverythingWasRead() {
        var coverage = ReviewCoverage(totalFiles: 3, reviewedFiles: 3)
        XCTAssertTrue(coverage.isComplete)
        coverage.skipped = [.init(path: "run.sh", reason: ReviewCoverage.noTextualChanges)]
        XCTAssertTrue(coverage.isComplete, "a changed file mode has nothing to read")
        coverage.skipped.append(.init(path: "big.swift", reason: ReviewCoverage.tooLarge))
        XCTAssertFalse(coverage.isComplete)
        XCTAssertEqual(coverage.unread.map(\.path), ["big.swift"])
        coverage.skipped = []
        coverage.failedBatches = ["Batch 1: no answer"]
        XCTAssertFalse(coverage.isComplete)
    }

    /// Windows line endings, spaces and accents in names, and the user's own git settings do not change what is reviewed.
    func testLocalReviewReadsPatchesWhateverTheGitSettings() async throws {
        for (key, value) in [("color.ui", "always"), ("color.diff", "always"), ("diff.noprefix", "true"), ("diff.mnemonicPrefix", "true"),
                             ("core.quotePath", "true"), ("diff.suppressBlankEmpty", "true")] {
            try await git(["config", key, value])
        }
        try "uno\r\n\r\ndos\r\n".write(toFile: repo + "/dise\u{f1}o uno.txt", atomically: true, encoding: .utf8)
        try await git(["add", "-A"]); try await git(["commit", "-m", "windows"])
        let base = try await git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        try "uno\r\n\r\ntres\r\n".write(toFile: repo + "/dise\u{f1}o uno.txt", atomically: true, encoding: .utf8)
        try "<?php\n$a = 1;\n$b = 3;\n".write(toFile: repo + "/app.php", atomically: true, encoding: .utf8)
        try "nuevo\n".write(toFile: repo + "/a\u{f1}adido.txt", atomically: true, encoding: .utf8)
        let reply = """
        {"schema_version":1,"summary":{"verdict":"needs_attention","headline":"h","change_overview":[],
         "risks":[],"test_gaps":[],"limitations":[]},"risk":25,"risk_rationale":"r",
         "findings":[{"file":"dise\u{f1}o uno.txt","line":3,"title":"t","comment":"c","rationale":"r","next_action":"n",
          "severity":"high","category":"correctness","confidence":0.8,"excerpt":"tres"}]}
        """
        let runner = StubRunner(replies: [reply])
        let stored = try await engine(runner: runner).runLocal(key: "flow|abc", title: "T", base: base, worktree: repo) { _ in }
        XCTAssertEqual(stored.stats.files, 3)
        XCTAssertEqual(stored.stats.additions, 3)
        for name in ["dise\u{f1}o uno.txt", "a\u{f1}adido.txt", "app.php"] {
            XCTAssertTrue(runner.prompts[0].contains("FILE: \(name)\n"), name)
        }
        XCTAssertEqual(stored.findings.map(\.anchored), [true])
        XCTAssertEqual(stored.findings.map(\.line), [3])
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
        let runner = StubRunner(replies: ["prose", "more prose", cleanReply])
        let stored = try await engine(runner: runner, budget: twoBatches).run(number: 1, summary: request) { _ in }
        XCTAssertTrue(stored.findings.isEmpty)
        XCTAssertEqual(stored.coverage.failedBatches.count, 1)
        XCTAssertTrue(stored.coverage.failedBatches[0].contains("more prose"))
        XCTAssertEqual(stored.coverage.reviewedFiles, 1, "a file nobody read does not count as reviewed")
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
        do {
            _ = try await engine(runner: runner).run(number: 1, summary: request) { _ in }
            XCTFail("expected a failure")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Still not JSON"), error.localizedDescription)
        }
        XCTAssertEqual(runner.prompts.count, 2)
        XCTAssertTrue(runner.prompts[1].contains("Return only the JSON object"))
    }

    func testRetrySucceedsInTheSameSession() async throws {
        let runner = StubRunner(replies: ["prose first", cleanReply])
        let stored = try await engine(runner: runner).run(number: 1, summary: request) { _ in }
        XCTAssertEqual(runner.prompts.count, 2, "the prompt and its correction")
        XCTAssertTrue(runner.prompts[1].contains("did not return a JSON object"), "it says what was wrong")
        XCTAssertTrue(stored.coverage.failedBatches.isEmpty)
        XCTAssertEqual(stored.summary.verdict, .clear)
    }

    func testUsageOfEveryBatchAndCorrectivePromptIsReported() async throws {
        // Two batches (budget 260), the first answered with prose that needs the corrective prompt.
        let runner = StubRunner(replies: ["prose first", cleanReply, cleanReply])
        let perPrompt = TokenUsage(input: 100, output: 10, cachedInput: 40)
        runner.usagePerPrompt = perPrompt
        var reported: [TokenUsage] = []
        let stored = try await engine(runner: runner, budget: twoBatches).run(number: 1, summary: request) { _ in } onUsage: { reported.append($0) }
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
        _ = try? await engine(runner: runner).run(number: 1, summary: request) { _ in } onUsage: { reported.append($0) }
        XCTAssertEqual(reported, [TokenUsage(input: 50, output: 5)])
    }

    func testAgentThatReportsNoUsageReportsNone() async throws {
        var reported: [TokenUsage] = []
        _ = try await engine(runner: StubRunner(replies: [cleanReply])).run(number: 1, summary: request) { _ in } onUsage: { reported.append($0) }
        XCTAssertTrue(reported.isEmpty)
    }

    func testLargeDiffIsSplitIntoBatchesWithALimitation() async throws {
        let runner = StubRunner(replies: [cleanReply])
        let stored = try await engine(runner: runner, budget: twoBatches).run(number: 1, summary: request) { _ in }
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
