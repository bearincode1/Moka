import XCTest
import MokaAgents
import MokaReview
import MokaCodeReview
@testable import MokaWorkflows

/// A run in review answers its anchor's review fix rounds: which session, the reviewer, the checks, the log.
@MainActor
final class RunFixRoundsTests: XCTestCase {
    private func loopRecipe(command: Bool = false) -> WorkflowRecipe {
        var inner: [WorkflowNode] = [step("apply"), step("run-tests", role: "validator", prompt: "run the tests")]
        if command { inner.append(.command(CommandNode(id: "lint", run: "make lint"))) }
        inner.append(.review(ReviewNode(id: "review", role: "reviewer")))
        return recipe(.loop(RepeatNode(id: "apply-loop", steps: inner, maxIterations: 3,
                                       stopCondition: .verdict(.approved, of: "review"))),
                      step("archive"))
    }

    /// Launches `r`, walks it to the end (each step's reply as given, by step order) and puts it in review.
    private func inReview(_ r: WorkflowRecipe, replies: [String] = ["applied", "verdict: passed", "archived"])
        async throws -> (WorkflowRunner, FakeSessionHost, FakeGit, FakeReviewer, FakeCommands, WorkflowStore, UUID) {
        let (runner, host, git, reviewer, commands, store) = makeRunner()
        let id = try await runner.launch(request(r))
        await settle()
        for reply in replies {
            guard let next = host.starts.last(where: { host.statuses[$0.id] == .working }) else { break }
            host.complete(next.id, reply)
            await settle(); await settle()
        }
        runner.markInReview(id, url: "https://github.com/o/r/pull/4")
        await settle()
        return (runner, host, git, reviewer, commands, store, id)
    }

    private func session(_ host: FakeSessionHost, titled part: String) -> UUID? {
        host.starts.first { $0.title.contains(part) }?.id
    }

    func testInReviewOnlyForAnchorInReview() async throws {
        let (runner, _, _, _, _, _, id) = try await inReview(loopRecipe())
        let anchor = try XCTUnwrap(runner.run(id)?.anchorSession)
        XCTAssertTrue(runner.isRunInReview(anchor: anchor))
        XCTAssertFalse(runner.isRunInReview(anchor: UUID()))
        runner.markFinished(id, outcome: "Merged")
        XCTAssertFalse(runner.isRunInReview(anchor: anchor))
    }

    func testRoundSessionIsTheLoopWriterNotArchive() async throws {
        let (runner, host, _, _, _, _, id) = try await inReview(loopRecipe())
        let anchor = try XCTUnwrap(runner.run(id)?.anchorSession)
        XCTAssertEqual(runner.codeLoop(try XCTUnwrap(runner.run(id)))?.writer.id, "apply")
        XCTAssertEqual(runner.roundSession(anchor: anchor), session(host, titled: "apply"))
    }

    func testMissingWriterGetsNewSeededSession() async throws {
        let (runner, host, _, _, _, store, id) = try await inReview(loopRecipe())
        let anchor = try XCTUnwrap(runner.run(id)?.anchorSession)
        host.delete(try XCTUnwrap(session(host, titled: "apply")))
        XCTAssertNil(runner.roundSession(anchor: anchor))
        let before = host.starts.count
        let s = try await runner.prepareRound(anchor: anchor, number: 1)
        XCTAssertEqual(host.starts.count, before + 1)
        let start = try XCTUnwrap(host.starts.last)
        XCTAssertEqual(start.id, s)
        XCTAssertFalse(start.readOnly)
        XCTAssertEqual(start.title, "My run · apply · review fixes")
        let output = store.output(run: id, key: try XCTUnwrap(runner.run(id)?.latest["apply"])) ?? ""
        XCTAssertEqual(start.prompt, """
        You are taking over the code of the run "My run" to fix review feedback on its pull request. The work is in this worktree.

        The last step that wrote the code (apply) reported:

        \(output.isEmpty ? "(nothing)" : output)

        Reply "Ready." and wait: the review round follows.
        """)
        let again = try await runner.prepareRound(anchor: anchor, number: 2)
        XCTAssertEqual(again, s)
        XCTAssertEqual(host.starts.count, before + 1)
        XCTAssertEqual(runner.run(id)?.fixSessions, [s])
        XCTAssertTrue(runner.ownedSessions(try XCTUnwrap(runner.run(id))).contains(s))
    }

    func testPrepareRoundMakesWorktreeWritable() async throws {
        let (runner, _, git, _, _, _, id) = try await inReview(loopRecipe())
        let anchor = try XCTUnwrap(runner.run(id)?.anchorSession)
        let worktree = try XCTUnwrap(runner.run(id)?.worktree)
        git.setWritableCalls = []
        _ = try await runner.prepareRound(anchor: anchor, number: 1)
        XCTAssertEqual(git.setWritableCalls.map(\.path), [worktree])
        XCTAssertEqual(git.setWritableCalls.map(\.writable), [true])
    }

    func testNoWriteStepStops() async throws {
        let (runner, _, _, _, _, _, id) = try await inReview(recipe(step("look", role: "researcher")), replies: ["found it"])
        let anchor = try XCTUnwrap(runner.run(id)?.anchorSession)
        do {
            _ = try await runner.prepareRound(anchor: anchor, number: 1)
            XCTFail("a run with no writing step has no session for the round")
        } catch {
            XCTAssertEqual(error.localizedDescription, "This run has no step that writes code to send review round 1 to.")
        }
    }

    func testReviewRoundReturnsBlockingFindings() async throws {
        let (runner, _, _, reviewer, _, _, id) = try await inReview(loopRecipe())
        let anchor = try XCTUnwrap(runner.run(id)?.anchorSession)
        let high = ReviewFinding.sample(severity: .high, title: "Wrong name")
        let low = ReviewFinding.sample(severity: .low, title: "Nit")
        reviewer.results = [.success([high, low]), .success([])]
        let round = await runner.reviewRound(anchor: anchor, number: 1, base: "tip1")
        XCTAssertEqual(round, RoundReview(findings: WorkflowRunner.reviewOutput([high])))
        XCTAssertEqual(reviewer.calls.last?.base, "tip1")
        XCTAssertEqual(reviewer.calls.last?.key, "workflow|\(id.uuidString)|fix-1|review")
        let none = await runner.reviewRound(anchor: anchor, number: 2, base: "tip2")
        XCTAssertEqual(none, RoundReview())
    }

    func testAReviewRoundThatDidNotReadEverythingStopsTheRound() async throws {
        let (runner, _, _, reviewer, _, _, id) = try await inReview(loopRecipe())
        let anchor = try XCTUnwrap(runner.run(id)?.anchorSession)
        func round(_ n: Int) async -> RoundReview { await runner.reviewRound(anchor: anchor, number: n, base: "tip") }

        reviewer.results = [.failure(ReviewAgentError.timedOut(600))]
        let failed = await round(1)
        XCTAssertNil(failed.findings)
        XCTAssertTrue(try XCTUnwrap(failed.stop).hasPrefix("review could not review round 1: "), failed.stop ?? "")

        reviewer.coverages = [ReviewCoverage(totalFiles: 2, reviewedFiles: 1, skipped: [], failedBatches: ["Batch 2: no answer"])]
        let lost = await round(2)
        XCTAssertEqual(lost.stop, "review did not finish reviewing round 2. Batch 2: no answer")

        let high = ReviewFinding.sample(severity: .high, title: "Wrong name")
        reviewer.results = [.success([high])]
        reviewer.coverages = [ReviewCoverage(totalFiles: 2, reviewedFiles: 1, skipped: [.init(path: "big.swift", reason: "diff too large")])]
        let partial = await round(3)
        XCTAssertEqual(partial.findings, WorkflowRunner.reviewOutput([high]), "what it found is still sent back")
        XCTAssertEqual(partial.stop, "review did not review all of round 3: big.swift (diff too large).")

        reviewer.results = [.failure(ReviewEngineError.nothingReviewed([.init(path: "big.swift", reason: "diff too large")]))]
        let unread = await round(4)
        XCTAssertEqual(unread.stop, "review did not review all of round 4: big.swift (diff too large).")

        reviewer.results = [.failure(ReviewEngineError.noReviewableFiles)]
        let nothing = await round(5)
        XCTAssertEqual(nothing, RoundReview(), "nothing to review is no reason to stop")

        runner.update(id) { $0.agents = [:] }
        let noAgent = await round(6)
        XCTAssertEqual(noAgent.stop, "No agent resolved for role reviewer, so round 6 was not reviewed.")
    }

    func testVerifyRunsLoopCommandsAndValidators() async throws {
        let (runner, host, _, _, commands, store, id) = try await inReview(loopRecipe(command: true))
        let anchor = try XCTUnwrap(runner.run(id)?.anchorSession)
        host.startStatus = .idle
        host.startReply = "verdict: passed"
        commands.enqueue(CommandResult(exitCode: 2, output: "lint: 1 error", timedOut: false))
        let lint = await runner.verifyRound(anchor: anchor, number: 1)
        XCTAssertEqual(lint, "lint failed after review round 1 (exit 2).")

        host.startReply = "verdict: failed"
        let failed = await runner.verifyRound(anchor: anchor, number: 1)
        XCTAssertEqual(failed, "run-tests failed after review round 1.")
        let check = try XCTUnwrap(host.starts.last)
        XCTAssertFalse(check.readOnly, "validators run with their role's access: they run the tests")
        XCTAssertEqual(check.title, "My run · run-tests · review round 1")
        XCTAssertEqual(check.prompt, store.prompt(run: id, key: try XCTUnwrap(runner.run(id)?.latest["run-tests"])))
        XCTAssertTrue(runner.run(id)?.fixSessions?.contains(check.id) == true)

        host.startReply = "verdict: passed"
        let passed = await runner.verifyRound(anchor: anchor, number: 2)
        XCTAssertNil(passed)
    }

    func testVerifyRunsACheckStepsCommand() async throws {
        guard case .loop(var loop) = loopRecipe().steps[0], case .step(var check) = loop.steps[1] else {
            return XCTFail("recipe shape")
        }
        check.command = "make test"
        loop.steps[1] = .step(check)
        let r = recipe(.loop(loop), step("archive"))
        let (runner, host, _, _, commands, _, id) = try await inReview(r, replies: ["applied", "archived"])
        let anchor = try XCTUnwrap(runner.run(id)?.anchorSession)
        let before = host.starts.count
        commands.enqueue(CommandResult(exitCode: 1, output: "1 failing", timedOut: false))
        let failed = await runner.verifyRound(anchor: anchor, number: 1)
        XCTAssertEqual(failed, "run-tests failed after review round 1 (exit 1).")
        XCTAssertEqual(commands.calls.last?.command, "make test")
        XCTAssertEqual(host.starts.count, before, "the command runs instead of an agent")
        let passed = await runner.verifyRound(anchor: anchor, number: 2)
        XCTAssertNil(passed)
    }

    func testVerifyStopsWhenItCannotCheck() async throws {
        let (runner, _, _, _, _, _, id) = try await inReview(loopRecipe())
        let anchor = try XCTUnwrap(runner.run(id)?.anchorSession)
        runner.update(id) { $0.agents = [:] }   // the check can't be re-run: no agent for it
        let missing = await runner.verifyRound(anchor: anchor, number: 1)
        XCTAssertEqual(missing, "run-tests could not run after review round 1.")
        runner.markFinished(id, outcome: "Merged")
        let left = await runner.verifyRound(anchor: anchor, number: 1)
        XCTAssertEqual(left, "The run is no longer in review.")
    }

    func testRoundEndedLogsOutcome() async throws {
        let (runner, _, _, _, _, _, id) = try await inReview(loopRecipe())
        let anchor = try XCTUnwrap(runner.run(id)?.anchorSession)
        let c1 = FixItem(id: "c1", kind: .comment, text: "x")
        var round = FixRound(number: 1, items: [c1], phase: .pushed, automatic: true, startedAt: Date(), pushedSHA: "a1b2c3d4e5")
        runner.roundEnded(anchor: anchor, round: round, reason: nil)
        XCTAssertEqual(runner.run(id)?.events.last?.text, "Review round 1: 1 comment → pushed a1b2c3d")
        round.phase = .stopped
        runner.roundEnded(anchor: anchor, round: round, reason: "lint failed")
        XCTAssertEqual(runner.run(id)?.events.last?.text, "Review round 1: 1 comment → stopped: lint failed")
    }

    func testLaunchStoresFixModeAndOldRunsDecode() async throws {
        let (runner, _, _, _, _, _) = makeRunner()
        var r = request(recipe(step("a")))
        r.fixMode = .auto
        let id = try await runner.launch(r)
        XCTAssertEqual(runner.run(id)?.fixMode, .auto)
        var run = try XCTUnwrap(runner.run(id))
        run.fixMode = nil; run.fixSession = nil; run.fixSessions = nil
        let data = try JSONEncoder().encode(run)
        let decoded = try JSONDecoder().decode(WorkflowRun.self, from: data)
        XCTAssertNil(decoded.fixMode)
        XCTAssertNil(decoded.fixSessions)
    }
}

extension ReviewFinding {
    static func sample(severity: FindingSeverity, title: String) -> ReviewFinding {
        ReviewFinding(id: title, file: "a.php", line: 1, title: title, comment: "c", rationale: "r", nextAction: "n",
                      severity: severity, category: .correctness, anchored: true)
    }
}
