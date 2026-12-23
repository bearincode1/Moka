import XCTest
import MokaAgents
import MokaCodeReview
import MokaTasks
import MokaCore
@testable import MokaWorkflows

@MainActor
final class CommandReviewTests: XCTestCase {
    private func command(_ id: String, run: String = "make test", timeoutSec: Int = 600) -> WorkflowNode {
        .command(CommandNode(id: id, run: run, timeoutSec: timeoutSec))
    }

    private func review(_ id: String = "rev", blocking: [String] = ReviewNode.defaultBlocking, checks: [String] = [],
                        level: ReviewLevel? = nil) -> WorkflowNode {
        .review(ReviewNode(id: id, role: "reviewer", blocking: blocking, checks: checks, level: level))
    }

    private func finding(_ file: String, _ line: Int, _ severity: FindingSeverity, _ title: String,
                         status: FindingStatus = .pending) -> ReviewFinding {
        ReviewFinding(id: "\(file):\(line)", file: file, line: line, title: title, comment: "\(title) comment",
                      rationale: "why", nextAction: "fix \(title)", severity: severity, category: .correctness,
                      anchored: true, status: status)
    }

    /// Polls until `condition` holds: commands run off the main actor.
    private func waitFor(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            await settle()
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("timed out waiting for \(what)")
    }

    // MARK: - Command

    func testCommandPassedAndFailedVerdicts() async throws {
        let (runner, host, _, _, commands, store) = makeRunner()
        commands.enqueue(CommandResult(exitCode: 0, output: "all green", timedOut: false))
        commands.enqueue(CommandResult(exitCode: 2, output: "1 failure", timedOut: false))
        let id = try await runner.launch(request(recipe(
            command("first", run: "swift test --filter {{target}}"), command("second", run: "make lint"),
            step("after", prompt: "{{first.verdict}} {{second.verdict}}\n{{second.output}}")), inputs: ["target": "Core"]))
        try await waitFor("after to start") { host.starts.count == 1 }

        let run = try XCTUnwrap(runner.run(id))
        let worktree = try XCTUnwrap(run.worktree)
        XCTAssertEqual(commands.calls.map(\.command), ["swift test --filter Core", "make lint"])
        XCTAssertEqual(commands.calls.map(\.cwd), [worktree, worktree])
        XCTAssertEqual(commands.calls.map(\.timeoutSec), [600, 600])
        XCTAssertEqual(run.executions["first"]?.state, .done)
        XCTAssertEqual(run.executions["first"]?.verdict, .passed)
        XCTAssertEqual(run.executions["first"]?.exitCode, 0)
        XCTAssertEqual(store.output(run: id, key: "first"), "all green")
        XCTAssertEqual(run.executions["second"]?.state, .done, "a failed command does not fail the run")
        XCTAssertEqual(run.executions["second"]?.verdict, .failed)
        XCTAssertEqual(run.executions["second"]?.exitCode, 2)
        XCTAssertEqual(run.executions["second"]?.hasOutput, true)
        XCTAssertEqual(run.latest["second"], "second")
        XCTAssertEqual(runner.prompt(id, key: "first"), "swift test --filter Core", "the command as run")
        XCTAssertEqual(host.starts[0].prompt.contains("passed failed\n<<<output of second\n1 failure\n>>>"), true,
                       host.starts[0].prompt)
        XCTAssertEqual(run.status, .running)
    }

    func testCommandTimeoutOutput() async throws {
        let (runner, _, _, _, commands, store) = makeRunner()
        commands.enqueue(CommandResult(exitCode: -1, output: "compiling…", timedOut: true))
        let id = try await runner.launch(request(recipe(command("slow", timeoutSec: 30))))
        try await waitFor("the run to complete") { runner.run(id)?.status == .completed }
        XCTAssertEqual(commands.calls.first?.timeoutSec, 30)
        XCTAssertEqual(store.output(run: id, key: "slow"), "(timed out after 30 s)\ncompiling…")
        XCTAssertEqual(runner.run(id)?.executions["slow"]?.verdict, .failed)
        XCTAssertEqual(runner.run(id)?.executions["slow"]?.exitCode, -1)
        XCTAssertEqual(runner.run(id)?.executions["slow"]?.timedOut, true)
        XCTAssertEqual(runner.run(id)?.executions["slow"]?.state, .done)
    }

    func testExecutionSavedBeforeTimedOutDecodesAsNotTimedOut() throws {
        let json = #"{"key":"c","nodeID":"c","state":"done","exitCode":1,"hasOutput":true,"extraPasses":0,"#
            + #""answered":false,"answersSent":false,"continuedByUser":false,"asked":false}"#
        let e = try JSONDecoder().decode(NodeExecution.self, from: Data(json.utf8))
        XCTAssertFalse(e.timedOut)
        XCTAssertEqual(e.exitCode, 1)
        var timedOut = e
        timedOut.timedOut = true
        let again = try JSONDecoder().decode(NodeExecution.self, from: try JSONEncoder().encode(timedOut))
        XCTAssertEqual(again, timedOut)
    }

    func testCommandCancelledByStopLeavesNoLateWrite() async throws {
        let (runner, _, _, _, commands, store) = makeRunner()
        commands.holdRuns = true
        commands.enqueue(CommandResult(exitCode: 0, output: "late", timedOut: false))
        let id = try await runner.launch(request(recipe(command("c"))))
        try await waitFor("the command to run") { commands.pendingRuns == 1 }
        XCTAssertEqual(runner.run(id)?.executions["c"]?.state, .running)
        XCTAssertNotNil(runner.run(id)?.executions["c"]?.startedAt)

        runner.stop(id)
        XCTAssertEqual(runner.run(id)?.executions["c"]?.state, .cancelled)
        XCTAssertEqual(runner.run(id)?.status, .stopped)
        commands.release() // the command ends after the stop
        for _ in 0..<10 { await settle(); try await Task.sleep(nanoseconds: 5_000_000) }

        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.executions["c"]?.state, .cancelled, "a late result writes nothing")
        XCTAssertNil(run.executions["c"]?.verdict)
        XCTAssertNil(run.executions["c"]?.exitCode)
        XCTAssertNil(run.latest["c"])
        XCTAssertNil(store.output(run: id, key: "c"))
        XCTAssertEqual(run.status, .stopped)

        // Resumed, it runs again from scratch.
        commands.holdRuns = false
        commands.enqueue(CommandResult(exitCode: 0, output: "ok", timedOut: false))
        runner.resume(id)
        try await waitFor("the run to complete") { runner.run(id)?.status == .completed }
        XCTAssertEqual(commands.calls.count, 2)
        XCTAssertEqual(store.output(run: id, key: "c"), "ok")
    }

    func testWriteProtectionForReviewAndCommand() async throws {
        let (runner, _, git, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(review(), command("c"))))
        try await waitFor("the run to complete") { runner.run(id)?.status == .completed }
        let worktree = try XCTUnwrap(runner.run(id)?.worktree)
        XCTAssertEqual(git.setWritableCalls.map(\.path), [worktree, worktree])
        XCTAssertEqual(git.setWritableCalls.map(\.writable), [false, true], "a review reads, a command writes")
    }

    // MARK: - Review

    func testReviewGetsRunGoalTaskAndChecks() async throws {
        let (runner, _, _, reviewer, commands, _) = makeRunner()
        commands.enqueue(CommandResult(exitCode: 1, output: "2 passed, 1 failed: LoginTest", timedOut: false))
        var launch = request(recipe(command("run-tests"), review("rev", checks: ["run-tests"])),
                             inputs: ["task": "Redirect to the dashboard after login", "empty": " "], title: "Fix login")
        launch.taskOrigin = TaskOrigin(source: .jira, key: "PROJ-12", title: "Login redirect")
        let id = try await runner.launch(launch)
        try await waitFor("the review") { !reviewer.briefs.isEmpty }
        let brief = reviewer.briefs[0]
        XCTAssertEqual(brief.goal, "Fix login\n\ntask: Redirect to the dashboard after login")
        XCTAssertEqual(brief.ticket, "PROJ-12: Login redirect")
        XCTAssertEqual(brief.ticketKey, "PROJ-12", "a Jira task can be looked up")
        XCTAssertEqual(brief.checks, [ReviewBrief.Check(name: "run-tests", state: "failed",
                                                        detail: "2 passed, 1 failed: LoginTest")])
        XCTAssertEqual(reviewer.levels, [.balanced], "the project's level when the node sets none")
        _ = id
    }

    func testFailingCheckRequestsChangesWhenTheReviewerFindsNothing() async throws {
        let (runner, _, _, _, commands, store) = makeRunner()
        commands.enqueue(CommandResult(exitCode: 1, output: "1 failed: LoginTest", timedOut: false))
        let id = try await runner.launch(request(recipe(command("run-tests"), review("rev", checks: ["run-tests"]))))
        try await waitFor("the review") { runner.run(id)?.executions["rev"]?.state == .done }
        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.executions["rev"]?.verdict, .changesRequested, "a failing test is a blocking finding")
        XCTAssertTrue(store.output(run: id, key: "rev")?.contains("run-tests failed") == true)
        XCTAssertTrue(run.events.contains { $0.text.contains("run-tests failed → changes requested") })
    }

    func testPassingCheckLeavesTheReviewApproved() async throws {
        let (runner, _, _, _, commands, _) = makeRunner()
        commands.enqueue(CommandResult(exitCode: 0, output: "all green", timedOut: false))
        let id = try await runner.launch(request(recipe(command("run-tests"), review("rev", checks: ["run-tests"]))))
        try await waitFor("the review") { runner.run(id)?.executions["rev"]?.state == .done }
        XCTAssertEqual(runner.run(id)?.executions["rev"]?.verdict, .approved)
    }

    func testAgentCheckWithoutAResultRequestsChanges() async throws {
        let (runner, host, _, _, _, store) = makeRunner()
        let id = try await runner.launch(request(recipe(step("run-tests", role: "coder"), review("rev", checks: ["run-tests"]))))
        await settle()
        let tests = try XCTUnwrap(host.starts.last?.id)
        host.complete(tests, "STATUS: done\nI could not run anything."); await settle()
        host.complete(tests, "There is none.") // asked for its verdict
        try await waitFor("the review") { runner.run(id)?.executions["rev"]?.state == .done }
        XCTAssertEqual(runner.run(id)?.executions["rev"]?.verdict, .changesRequested,
                       "tests that gave no result have not passed")
        XCTAssertTrue(store.output(run: id, key: "rev")?.contains("run-tests gave no result") == true)
    }

    func testCheckThatHasNotRunIsSaidSo() async throws {
        let (runner, _, _, reviewer, _, _) = makeRunner()
        _ = try await runner.launch(request(recipe(review("rev", checks: ["later"]), command("later"))))
        try await waitFor("the review") { !reviewer.briefs.isEmpty }
        XCTAssertEqual(reviewer.briefs[0].checks, [ReviewBrief.Check(name: "later", state: "not run yet")])
    }

    func testReviewNodeLevelOverridesTheProjects() async throws {
        let (runner, _, _, reviewer, _, _) = makeRunner()
        runner.reviewLevel = { .essential }
        _ = try await runner.launch(request(recipe(review("r1"), review("r2", level: .thorough))))
        try await waitFor("both reviews") { reviewer.levels.count == 2 }
        XCTAssertEqual(reviewer.levels, [.essential, .thorough])
    }

    func testDiffOnlyReviewIsMarked() async throws {
        let (runner, _, _, reviewer, _, _) = makeRunner()
        reviewer.diffOnly = true
        let id = try await runner.launch(request(recipe(review("rev"))))
        try await waitFor("the run to complete") { runner.run(id)?.status == .completed }
        let events = runner.run(id)?.events.map(\.text) ?? []
        XCTAssertTrue(events.contains("└ rev: no blocking findings → approved (diff only)"), "\(events)")
        XCTAssertEqual(runner.run(id)?.executions["rev"]?.verdict, .approved, "a blind review still completes")
    }

    func testReviewApprovedWhenNoBlocking() async throws {
        let (runner, host, _, reviewer, _, store) = makeRunner()
        reviewer.results = [
            .success([]),
            .success([finding("a.swift", 3, .low, "Naming"), finding("b.swift", 9, .critical, "Crash", status: .rejected)]),
            .success([finding("c.swift", 1, .high, "Leak")]),
        ]
        let id = try await runner.launch(request(recipe(
            review("r1"), review("r2"), review("r3", blocking: ["critical"]), step("after", prompt: "{{r1.verdict}}"))))
        await settle()

        let run = try XCTUnwrap(runner.run(id))
        for key in ["r1", "r2", "r3"] {
            XCTAssertEqual(run.executions[key]?.state, .done, key)
            XCTAssertEqual(run.executions[key]?.verdict, .approved, key)
            XCTAssertEqual(run.executions[key]?.reviewKey, "workflow|\(id.uuidString)|\(key)")
            XCTAssertEqual(run.latest[key], key)
        }
        XCTAssertEqual(store.output(run: id, key: "r1"), "")
        XCTAssertEqual(host.starts.first?.prompt.contains("approved"), true)
        XCTAssertTrue(run.events.map(\.text).contains("└ r1: no blocking findings → approved"), "\(run.events.map(\.text))")
        XCTAssertNotNil(runner.storedReview("workflow|\(id.uuidString)|r1"))
    }

    /// A review runs in the review engine, not a session: the tokens its agent reports are kept on its execution.
    func testReviewRecordsTheTokensItsAgentReported() async throws {
        let (runner, _, _, reviewer, _, _) = makeRunner()
        let report = [TokenUsage(input: 300, output: 40), TokenUsage(input: 800, output: 120, cachedInput: 500)]
        reviewer.usage = [report, report]
        let id = try await runner.launch(request(recipe(review("r1"), review("r2"))))
        await settle()

        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.executions["r1"]?.tokens, TokenUsage(input: 800, output: 120, cachedInput: 500), "the last report")
        let usage = try XCTUnwrap(runner.usage(id))
        XCTAssertEqual(usage.steps.map(\.nodeID), ["r1", "r2"])
        XCTAssertEqual(usage.steps.first?.usage.tokens.total, 920)
        XCTAssertEqual(usage.total.tokens.total, 1840)
        XCTAssertFalse(usage.total.isPartial)

        // A review whose agent reports nothing: its step reads unavailable and the total partial.
        reviewer.usage = [[TokenUsage(input: 10, output: 1)]]
        let other = try await runner.launch(request(recipe(review("r1"), review("r2"))))
        await settle()
        let partial = try XCTUnwrap(runner.usage(other))
        XCTAssertEqual(partial.steps.last?.usage.isUnavailable, true)
        XCTAssertTrue(partial.total.isPartial)

        // Nothing reported at all: no usage to show.
        reviewer.usage = []
        let none = try await runner.launch(request(recipe(review("r1"))))
        await settle()
        XCTAssertNil(runner.usage(none))
    }

    func testReviewChangesRequestedListsFindings() async throws {
        let (runner, _, _, reviewer, _, store) = makeRunner()
        reviewer.results = [.success([finding("a.swift", 12, .high, "Null deref"), finding("b.swift", 3, .low, "Naming")])]
        let id = try await runner.launch(request(recipe(review())))
        await settle()

        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.executions["rev"]?.verdict, .changesRequested)
        XCTAssertEqual(run.executions["rev"]?.state, .done)
        XCTAssertEqual(store.output(run: id, key: "rev"), """
            Must fix:

            a.swift:12 [high] Null deref
              Null deref comment
              Suggested change: fix Null deref

            Optional (fix one only when it is right, small and safe; the change is not held back by them):

            b.swift:3 [low] Naming
              Naming comment
              Suggested change: fix Naming
            """)
        XCTAssertTrue(run.events.map(\.text).contains("└ rev: 1 blocking → changes requested"))
        XCTAssertEqual(run.status, .completed)
    }

    func testReviewExcludesRunDir() async throws {
        let (runner, _, _, reviewer, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(review())))
        await settle()
        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(reviewer.calls.count, 1)
        XCTAssertEqual(reviewer.calls[0].excludedPaths, [".moka/specs/my-run/"])
        XCTAssertEqual(reviewer.calls[0].key, "workflow|\(id.uuidString)|rev")
        XCTAssertEqual(reviewer.calls[0].base, "base123")
        XCTAssertEqual(reviewer.calls[0].worktree, run.worktree)
        XCTAssertEqual(reviewer.calls[0].agent, run.agents["reviewer"])
    }

    func testNothingToReviewNeedsUserThenSkip() async throws {
        let (runner, host, _, reviewer, _, _) = makeRunner()
        reviewer.results = [.failure(ReviewEngineError.noReviewableFiles)]
        let id = try await runner.launch(request(recipe(review(), step("after"))))
        await settle()

        var run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .needsUser(.nothingToReview))
        XCTAssertEqual(run.executions["rev"]?.state, .needsUser)
        XCTAssertEqual(run.executions["rev"]?.needs, .nothingToReview)
        XCTAssertEqual(WorkflowStyle.statusText(run), "Needs you · Nothing to review")
        XCTAssertTrue(runner.walkers.isEmpty)
        XCTAssertTrue(host.starts.isEmpty)
        XCTAssertTrue(runner.canResolveReview(id, key: "rev"))
        XCTAssertFalse(runner.skip(id, key: "after"))

        XCTAssertTrue(runner.skip(id, key: "rev"))
        XCTAssertFalse(runner.canResolveReview(id, key: "rev"))
        run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.executions["rev"]?.state, .done)
        XCTAssertNil(run.executions["rev"]?.verdict)
        XCTAssertNil(run.executions["rev"]?.needs)
        XCTAssertEqual(run.events.last?.text, "└ rev skipped")
        XCTAssertEqual(run.status, .running)
        await settle()
        XCTAssertEqual(host.starts.map(\.title), ["My run · after"])
        XCTAssertEqual(reviewer.calls.count, 1, "skipped, not reviewed again")
    }

    func testNothingToReviewSurvivesRelaunchAndStop() async throws {
        let (runner, host, git, reviewer, _, store) = makeRunner()
        reviewer.results = [.failure(ReviewEngineError.noReviewableFiles)]
        let id = try await runner.launch(request(recipe(review(), step("after"))))
        await settle()
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.nothingToReview))

        let relaunched = makeRunner(store: store, host: host, git: git, reviewer: reviewer)
        XCTAssertEqual(relaunched.run(id)?.executions["rev"]?.state, .interrupted)
        XCTAssertEqual(relaunched.run(id)?.executions["rev"]?.needs, .nothingToReview, "the marker survives")
        XCTAssertFalse(relaunched.canResolveReview(id, key: "rev"))
        relaunched.resume(id); await settle()
        XCTAssertEqual(relaunched.run(id)?.status, .needsUser(.nothingToReview))
        XCTAssertEqual(relaunched.run(id)?.executions["rev"]?.state, .needsUser)
        XCTAssertEqual(reviewer.calls.count, 1, "not reviewed again")

        relaunched.stop(id)
        XCTAssertEqual(relaunched.run(id)?.executions["rev"]?.state, .cancelled)
        XCTAssertEqual(relaunched.run(id)?.executions["rev"]?.needs, .nothingToReview)
        relaunched.resume(id); await settle()
        XCTAssertEqual(relaunched.run(id)?.status, .needsUser(.nothingToReview))
        XCTAssertEqual(reviewer.calls.count, 1)
        XCTAssertTrue(relaunched.canResolveReview(id, key: "rev"))
    }

    private let oneFileUnread = ReviewCoverage(totalFiles: 2, reviewedFiles: 1,
                                               skipped: [.init(path: "big.swift", reason: "diff too large")])
    private let lostBatch = ReviewCoverage(totalFiles: 2, reviewedFiles: 1, skipped: [],
                                           failedBatches: ["Batch 2: The agent did not answer in time."])

    func testAReviewThatLostABatchFailsInsteadOfApproving() async throws {
        let (runner, host, _, reviewer, _, _) = makeRunner()
        reviewer.coverages = [lostBatch]
        let id = try await runner.launch(request(recipe(review(), step("after"))))
        await settle()
        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.executions["rev"]?.state, .failed)
        XCTAssertNil(run.executions["rev"]?.verdict)
        XCTAssertEqual(run.executions["rev"]?.error,
                       "The review did not finish. Batch 2: The agent did not answer in time.")
        XCTAssertTrue(host.starts.isEmpty, "nothing goes on as if the change were approved")
    }

    func testBlockingFindingsOfAnIncompleteReviewStillRequestChanges() async throws {
        let (runner, _, _, reviewer, _, _) = makeRunner()
        reviewer.results = [.success([finding("a.swift", 1, .high, "Bug")])]
        reviewer.coverages = [lostBatch]
        let id = try await runner.launch(request(recipe(review())))
        await settle()
        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.executions["rev"]?.verdict, .changesRequested)
        XCTAssertTrue(run.events.map(\.text).contains("└ rev: 1 blocking → changes requested (incomplete)"), "\(run.events.map(\.text))")
    }

    func testAReviewThatSkippedAFileAsksBeforeGoingOn() async throws {
        let (runner, host, git, reviewer, _, store) = makeRunner()
        reviewer.coverages = [oneFileUnread]
        let id = try await runner.launch(request(recipe(review(), step("after", prompt: "{{rev.verdict}}"))))
        await settle()
        var run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .needsUser(.reviewIncomplete))
        XCTAssertEqual(run.executions["rev"]?.needs, .reviewIncomplete)
        XCTAssertNil(run.executions["rev"]?.verdict)
        XCTAssertEqual(run.executions["rev"]?.error, "1 changed file was not reviewed: big.swift (diff too large).")
        XCTAssertTrue(host.starts.isEmpty)

        // The question survives a relaunch, without reviewing again.
        let relaunched = makeRunner(store: store, host: host, git: git, reviewer: reviewer)
        XCTAssertEqual(relaunched.run(id)?.executions["rev"]?.needs, .reviewIncomplete)
        relaunched.resume(id); await settle()
        XCTAssertEqual(relaunched.run(id)?.status, .needsUser(.reviewIncomplete))
        XCTAssertEqual(relaunched.run(id)?.executions["rev"]?.error, "1 changed file was not reviewed: big.swift (diff too large).")
        XCTAssertEqual(reviewer.calls.count, 1)

        XCTAssertTrue(relaunched.canResolveReview(id, key: "rev"))
        XCTAssertTrue(relaunched.skip(id, key: "rev")); await settle()
        run = try XCTUnwrap(relaunched.run(id))
        XCTAssertEqual(run.executions["rev"]?.verdict, .approved, "the user accepted the review as it is")
        XCTAssertNil(run.executions["rev"]?.error)
        XCTAssertTrue(run.events.map(\.text).contains("└ rev approved by you without a complete review"), "\(run.events.map(\.text))")
        XCTAssertEqual(host.starts.map(\.title), ["My run · after"])
        XCTAssertTrue(host.starts[0].prompt.contains("approved"))
    }

    func testAChangeNothingOfWhichCouldBeReviewedAsksToo() async throws {
        let (runner, _, _, reviewer, _, _) = makeRunner()
        reviewer.results = [.failure(ReviewEngineError.nothingReviewed([.init(path: "big.swift", reason: "diff too large")])), .success([])]
        let id = try await runner.launch(request(recipe(review())))
        await settle()
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.reviewIncomplete))
        XCTAssertEqual(runner.run(id)?.executions["rev"]?.error, "1 changed file was not reviewed: big.swift (diff too large).")
        XCTAssertTrue(runner.reviewAgain(id, key: "rev")); await settle()
        XCTAssertEqual(runner.run(id)?.executions["rev"]?.verdict, .approved)
        XCTAssertNil(runner.run(id)?.executions["rev"]?.error)
    }

    func testFailingCheckIsLoggedAsAProblem() async throws {
        let (runner, _, _, _, commands, _) = makeRunner()
        commands.enqueue(CommandResult(exitCode: 1, output: "1 failed", timedOut: false))
        let id = try await runner.launch(request(recipe(command("run-tests"), review("rev", checks: ["run-tests"]))))
        try await waitFor("the review") { runner.run(id)?.executions["rev"]?.state == .done }
        let event = try XCTUnwrap(runner.run(id)?.events.last { $0.text.contains("changes requested") })
        XCTAssertEqual(event.level, "warn")
    }

    func testIncompleteReviewDetailNamesTheFilesAndShowsTheFindings() async throws {
        let (runner, _, _, reviewer, _, _) = makeRunner()
        reviewer.results = [.success([finding("a.swift", 1, .low, "Naming")])]
        reviewer.coverages = [oneFileUnread]
        let id = try await runner.launch(request(recipe(review())))
        await settle()
        let view = RunView(runner: runner, runID: id, git: FakeGit())
        view.select(node: "rev")
        let detail = try XCTUnwrap(view.detailView as? ReviewDetailView)
        XCTAssertTrue(detail.choiceShown)
        XCTAssertFalse(detail.nothingToReviewShown)
        XCTAssertTrue(detail.messageText.contains("big.swift (diff too large)"), detail.messageText)
        XCTAssertTrue(detail.showsReview, "what was reviewed is there to read")
        XCTAssertEqual(detail.skipTitle, "Approve Anyway")
        detail.tapSkip(); await settle()
        XCTAssertEqual(runner.run(id)?.executions["rev"]?.verdict, .approved)
        XCTAssertFalse(detail.choiceShown)
    }

    func testReviewAgainRerunsTheReviewer() async throws {
        let (runner, _, _, reviewer, _, _) = makeRunner()
        reviewer.results = [.failure(ReviewEngineError.noReviewableFiles), .success([])]
        let id = try await runner.launch(request(recipe(review())))
        await settle()
        XCTAssertFalse(runner.reviewAgain(id, key: "nope"))
        XCTAssertTrue(runner.reviewAgain(id, key: "rev"))
        XCTAssertEqual(runner.run(id)?.status, .running)
        await settle()
        XCTAssertEqual(reviewer.calls.count, 2)
        XCTAssertEqual(runner.run(id)?.executions["rev"]?.state, .done)
        XCTAssertEqual(runner.run(id)?.executions["rev"]?.verdict, .approved)
        XCTAssertNil(runner.run(id)?.executions["rev"]?.needs)
        XCTAssertEqual(runner.run(id)?.status, .completed)
    }

    /// What the user dismissed is not handed on for fixing; a finding about removed code says so.
    func testOnlyOpenFindingsAreHandedOn() async throws {
        let (runner, _, _, reviewer, _, store) = makeRunner()
        var removed = finding("a.swift", 1, .medium, "Guard removed")
        removed.oldLine = 4
        reviewer.results = [.success([removed, finding("b.swift", 2, .high, "Not a problem", status: .rejected)])]
        let id = try await runner.launch(request(recipe(review("rev"))))
        await settle()
        let output = try XCTUnwrap(store.output(run: id, key: "rev"))
        XCTAssertTrue(output.hasPrefix("a.swift:1 (about the code removed there) [medium] Guard removed"), output)
        XCTAssertFalse(output.contains("Not a problem"), output)
    }

    func testReviewsInAllSettledParallel() async throws {
        let (runner, _, _, reviewer, _, _) = makeRunner()
        reviewer.holdReviews = true
        reviewer.results = [.success([]), .success([finding("a.swift", 1, .medium, "Race")])]
        let id = try await runner.launch(request(recipe(
            .parallel(ParallelNode(id: "p", branches: [review("r1"), review("r2")], joinPolicy: .allSettled)))))
        await settle()
        XCTAssertEqual(reviewer.calls.map(\.key).sorted(), ["workflow|\(id.uuidString)|p/r1", "workflow|\(id.uuidString)|p/r2"])
        XCTAssertEqual(runner.run(id)?.executions["p/r1"]?.state, .running)
        XCTAssertEqual(runner.run(id)?.executions["p/r2"]?.state, .running)

        let first = reviewer.calls[0].key.components(separatedBy: "|").last!
        let second = reviewer.calls[1].key.components(separatedBy: "|").last!
        reviewer.releaseReview(); await settle()
        XCTAssertEqual(runner.run(id)?.executions[first]?.verdict, .approved)
        XCTAssertEqual(runner.run(id)?.executions[second]?.state, .running)
        XCTAssertEqual(runner.run(id)?.executions["p"]?.state, .running)
        reviewer.releaseReview(); await settle()

        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.executions[second]?.verdict, .changesRequested)
        XCTAssertEqual(run.executions["p"]?.state, .done)
        XCTAssertEqual(run.status, .completed)
    }

    func testNothingToReviewInParallelWaitsForSibling() async throws {
        let (runner, _, _, reviewer, _, _) = makeRunner()
        reviewer.holdReviews = true
        reviewer.results = [.failure(ReviewEngineError.noReviewableFiles), .success([])]
        let id = try await runner.launch(request(recipe(
            .parallel(ParallelNode(id: "p", branches: [review("r1"), review("r2")], joinPolicy: .allSettled)))))
        await settle()
        let first = reviewer.calls[0].key.components(separatedBy: "|").last!
        reviewer.releaseReview(); await settle()
        XCTAssertEqual(runner.run(id)?.executions[first]?.needs, .nothingToReview)
        XCTAssertEqual(runner.run(id)?.status, .running, "the run waits once the sibling settles")
        XCTAssertFalse(runner.canResolveReview(id, key: first))

        reviewer.releaseReview(); await settle()
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.nothingToReview))
        XCTAssertTrue(runner.skip(id, key: first)); await settle()
        XCTAssertEqual(runner.run(id)?.executions["p"]?.state, .done)
        XCTAssertEqual(runner.run(id)?.status, .completed)
    }

    func testStopCancelsARunningReviewAndIgnoresItsResult() async throws {
        let (runner, _, _, reviewer, _, store) = makeRunner()
        reviewer.holdReviews = true
        reviewer.results = [.success([finding("a.swift", 1, .high, "Bug")])]
        let id = try await runner.launch(request(recipe(review())))
        await settle()
        runner.stop(id)
        XCTAssertEqual(runner.run(id)?.executions["rev"]?.state, .cancelled)
        reviewer.releaseReview(); await settle()
        XCTAssertEqual(runner.run(id)?.executions["rev"]?.state, .cancelled)
        XCTAssertNil(runner.run(id)?.executions["rev"]?.verdict)
        XCTAssertNil(runner.run(id)?.latest["rev"])
        XCTAssertNil(store.output(run: id, key: "rev"))
    }

    // MARK: - Detail views

    func testNothingToReviewDetailButtons() async throws {
        let (runner, host, _, reviewer, _, _) = makeRunner()
        reviewer.results = [.failure(ReviewEngineError.noReviewableFiles), .success([])]
        let id = try await runner.launch(request(recipe(step("code"), step("check", role: "reviewer"), review())))
        await settle()
        let code = host.starts[0].id
        host.complete(code, "done"); await settle()
        host.complete(host.starts[1].id, "ok"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.nothingToReview))

        let view = RunView(runner: runner, runID: id, git: FakeGit())
        var opened: [UUID] = []
        view.onOpenSession = { opened.append($0) }
        view.select(node: "rev")
        let detail = try XCTUnwrap(view.detailView as? ReviewDetailView)
        XCTAssertTrue(detail.nothingToReviewShown)
        XCTAssertEqual(detail.messageText, "There are no reviewable changes yet. Ask the coder to make the change, then "
                       + "review again, or skip.")
        XCTAssertTrue(detail.askCoderEnabled)
        XCTAssertTrue(detail.reviewAgainEnabled)
        XCTAssertTrue(detail.skipEnabled)
        detail.tapAskCoder()
        XCTAssertEqual(opened, [code], "the latest write step's session, not the read-only one")

        detail.tapReviewAgain(); await settle()
        XCTAssertEqual(reviewer.calls.count, 2)
        XCTAssertTrue(view.detailView === detail)
        XCTAssertFalse(detail.nothingToReviewShown)
        XCTAssertFalse(detail.skipEnabled)
        XCTAssertTrue(detail.showsReview, "the stored review's brief")

        // With no write step, there is no coder to ask.
        reviewer.results = [.failure(ReviewEngineError.noReviewableFiles)]
        let other = try await runner.launch(request(recipe(review()), title: "Other"))
        await settle()
        let otherView = RunView(runner: runner, runID: other, git: FakeGit())
        otherView.select(node: "rev")
        let otherDetail = try XCTUnwrap(otherView.detailView as? ReviewDetailView)
        XCTAssertFalse(otherDetail.askCoderEnabled)
        XCTAssertTrue(otherDetail.skipEnabled)
        otherDetail.tapSkip()
        XCTAssertEqual(runner.run(other)?.executions["rev"]?.state, .done)
        XCTAssertFalse(otherDetail.skipEnabled)
        XCTAssertFalse(otherDetail.nothingToReviewShown)
    }

    func testReviewDetailBriefHasNoFindingDecisions() async throws {
        let (runner, _, _, reviewer, _, _) = makeRunner()
        reviewer.results = [.success([finding("a.swift", 12, .high, "Null deref")])]
        let id = try await runner.launch(request(recipe(review())))
        await settle()
        let view = RunView(runner: runner, runID: id, git: FakeGit())
        view.select(node: "rev")
        let detail = try XCTUnwrap(view.detailView as? ReviewDetailView)
        XCTAssertTrue(detail.showsReview)
        XCTAssertFalse(detail.nothingToReviewShown)
        let titles = detail.briefButtonTitles
        for decision in ["Accept", "Restore", "Edit…", "Dismiss"] {
            XCTAssertFalse(titles.contains(decision), "\(decision) in \(titles)")
        }
    }

    /// A finding of a recipe's review shows its code, as one in Reviews does.
    func testReviewDetailShowsTheCodeOfItsFindings() async throws {
        let (runner, _, git, reviewer, _, _) = makeRunner()
        git.versions["a.swift"] = ("let a = 1\n", "let a = 1\nlet b = a!\n")
        reviewer.results = [.success([finding("a.swift", 2, .high, "Null deref")])]
        let id = try await runner.launch(request(recipe(review())))
        await settle()
        let view = RunView(runner: runner, runID: id, git: git)
        view.select(node: "rev")
        let detail = try XCTUnwrap(view.detailView as? ReviewDetailView)
        try await waitFor("the code") { !detail.snippetsForTesting.isEmpty }
        XCTAssertEqual(detail.snippetsForTesting, ["let a = 1\nlet b = a!"])
    }

    func testCommandDetailShowsTheCommandAndItsResult() async throws {
        let (runner, _, _, _, commands, _) = makeRunner()
        commands.enqueue(CommandResult(exitCode: -1, output: "compiling…", timedOut: true))
        let id = try await runner.launch(request(recipe(command("tests", run: "make {{what}}", timeoutSec: 5)),
                                                 inputs: ["what": "test"]))
        try await waitFor("the run to complete") { runner.run(id)?.status == .completed }

        let view = RunView(runner: runner, runID: id, git: FakeGit())
        view.select(node: "tests")
        let detail = try XCTUnwrap(view.detailView as? CommandDetailView)
        XCTAssertEqual(detail.commandText, "make test")
        XCTAssertEqual(detail.exitText, "exit -1")
        XCTAssertTrue(detail.timedOutShown)
        XCTAssertEqual(detail.shownOutput, "(timed out after 5 s)\ncompiling…")
        XCTAssertEqual(detail.outputFont?.isFixedPitch, true)
    }

    func testRunningReviewAndCommandShowTheHeatingPot() async throws {
        let (runner, _, _, reviewer, commands, _) = makeRunner()
        reviewer.results = [.success([])]
        commands.enqueue(CommandResult(exitCode: 0, output: "ok", timedOut: false))
        let id = try await runner.launch(request(recipe(command("tests"), review())))
        try await waitFor("the run to complete") { runner.run(id)?.status == .completed }
        runner.update(id) { r in
            r.status = .running
            r.executions["tests"]?.state = .running
            r.executions["rev"]?.state = .running
        }
        let view = RunView(runner: runner, runID: id, git: FakeGit())
        view.select(node: "tests")
        let command = try XCTUnwrap(view.detailView as? CommandDetailView)
        XCTAssertEqual(command.placeholder.stringValue, "The command is running…")
        XCTAssertTrue(command.placeholder.working)
        XCTAssertTrue(command.placeholder.pot.isAnimating)
        view.select(node: "rev")
        let review = try XCTUnwrap(view.detailView as? ReviewDetailView)
        XCTAssertEqual(review.placeholder.stringValue, "The review is running.")
        XCTAssertTrue(review.placeholder.working)
        XCTAssertTrue(review.placeholder.pot.isAnimating)

        // Once they end, the pot goes.
        runner.update(id) { r in
            r.executions["tests"]?.state = .failed
            r.executions["rev"]?.state = .failed
        }
        XCTAssertFalse(review.placeholder.working)
        XCTAssertFalse(review.placeholder.pot.isAnimating)
        view.select(node: "tests")
        let ended = try XCTUnwrap(view.detailView as? CommandDetailView)
        XCTAssertFalse(ended.placeholder.working)
    }

    /// The note's pot is the 24 to under 48 pt drawing (the pot heating), and leaves no gap when it is not shown.
    func testDetailPlaceholderPotSizeAndLayout() {
        let note = DetailPlaceholder(font: WF.text(13.5))
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.addSubview(note)
        NSLayoutConstraint.activate([note.topAnchor.constraint(equalTo: host.topAnchor), note.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                                     note.trailingAnchor.constraint(equalTo: host.trailingAnchor)])
        note.stringValue = "Working"
        note.working = true
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(note.pot.frame.width, 40)
        XCTAssertEqual(MokaLoadingVariant.forSide(note.pot.frame.width), .pot)
        XCTAssertEqual(note.pot.variant, .pot)
        XCTAssertGreaterThan(note.label.frame.minX, note.pot.frame.maxX)
        XCTAssertEqual(note.label.frame.midY, note.pot.frame.midY, accuracy: 1, "the text is centred on the pot")

        note.working = false
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(note.pot.isAnimating)
        XCTAssertEqual(note.label.alignmentRect(forFrame: note.label.frame).minX, 0, "plain notes start at the leading edge")
        XCTAssertLessThan(note.frame.height, 40)
    }
}
