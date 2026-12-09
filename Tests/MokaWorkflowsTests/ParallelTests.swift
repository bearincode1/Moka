import XCTest
import MokaAgents
@testable import MokaWorkflows

@MainActor
final class ParallelTests: XCTestCase {
    private func parallel(_ branches: [WorkflowNode], join: JoinPolicy = .all) -> WorkflowNode {
        .parallel(ParallelNode(id: "p", branches: branches, joinPolicy: join))
    }

    private func review(_ id: String) -> WorkflowNode { step(id, role: "reviewer") }

    /// The session started for the step titled `title` (the latest one when it started more than once).
    private func session(_ host: FakeSessionHost, _ title: String, run: String = "My run") throws -> UUID {
        try XCTUnwrap(host.starts.last { $0.title == "\(run) · \(title)" }?.id, "no session for \(title)")
    }

    private func fail(_ host: FakeSessionHost, _ sid: UUID, _ message: String) {
        host.errors[sid] = message
        host.set(sid, .failed)
    }

    func testBranchesStartTogether() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(parallel([review("a"), review("b")]), step("after"))))
        await settle()

        XCTAssertEqual(Set(host.starts.map(\.title)), ["My run · a", "My run · b"], "both start before either completes")
        var run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.executions["p"]?.state, .running)
        XCTAssertEqual(run.executions["p/a"]?.state, .running)
        XCTAssertEqual(run.executions["p/b"]?.state, .running)
        XCTAssertFalse(host.starts[0].prompt.contains("<<<output"), "a branch's first node has no previous node")

        host.complete(try session(host, "b"), "B"); await settle()
        XCTAssertEqual(runner.run(id)?.executions["p"]?.state, .running, "waits for every branch")
        XCTAssertEqual(host.starts.count, 2)
        host.complete(try session(host, "a"), "A"); await settle()
        run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.executions["p"]?.state, .done)
        XCTAssertNotNil(run.executions["p"]?.endedAt)
        XCTAssertEqual(run.latest["a"], "p/a")
        XCTAssertEqual(host.starts.last?.title, "My run · after")
        host.complete(try session(host, "after"), "done"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
    }

    func testAllFailsFastAndCancelsSiblings() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(
            parallel([review("a"), .sequence(SequenceNode(id: "b", steps: [review("b1"), review("b2")]))]),
            step("after"))))
        await settle()
        let b1 = try session(host, "b1")
        fail(host, try session(host, "a"), "boom"); await settle()

        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .failed("p: a: boom"))
        XCTAssertEqual(run.executions["p"]?.state, .failed)
        XCTAssertEqual(run.executions["p"]?.error, "a: boom")
        XCTAssertEqual(run.executions["p/a"]?.state, .failed)
        XCTAssertEqual(run.executions["p/b/b1"]?.state, .cancelled, "the running sibling is settled, not left running")
        XCTAssertNotNil(run.executions["p/b/b1"]?.endedAt)
        XCTAssertEqual(run.executions["p/b"]?.state, .cancelled)
        XCTAssertEqual(host.cancelled, [b1])
        XCTAssertTrue(runner.waiters.isEmpty)
        XCTAssertNil(runner.walkers[id])
        XCTAssertEqual(host.starts.count, 2, "neither b2 nor after start")

        host.complete(b1, "late"); await settle()
        XCTAssertEqual(runner.run(id), run, "the cancelled sibling's late turn changes nothing")

        runner.retry(id, key: "p/a"); await settle()
        XCTAssertEqual(Set(host.starts.suffix(2).map(\.title)), ["My run · a", "My run · b1"], "the cancelled sibling restarts")
    }

    func testAllSettledWaitsForEveryBranch() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(
            parallel([review("a"), review("b"), review("c")], join: .allSettled), step("after"))))
        await settle()
        fail(host, try session(host, "a"), "boom"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .running)
        XCTAssertEqual(runner.run(id)?.executions["p"]?.state, .running)
        XCTAssertEqual(runner.run(id)?.executions["p/b"]?.state, .running)
        XCTAssertTrue(host.cancelled.isEmpty, "a failure cancels nothing")

        host.complete(try session(host, "b"), "B"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .running)
        fail(host, try session(host, "c"), "bad"); await settle()

        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .failed("p: a: boom; c: bad"))
        XCTAssertEqual(run.executions["p"]?.state, .failed)
        XCTAssertEqual(run.executions["p/b"]?.state, .done, "every branch's result is kept")
        XCTAssertEqual(runner.output(id, key: "p/b"), "B")
        XCTAssertEqual(run.executions["p/c"]?.state, .failed)
        XCTAssertTrue(host.cancelled.isEmpty)
        XCTAssertEqual(host.starts.count, 3, "after does not start")
    }

    func testAnyCompletesOnFirstSuccess() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(
            parallel([review("a"), review("b"), review("c")], join: .any), step("after"))))
        await settle()
        let c = try session(host, "c")
        fail(host, try session(host, "a"), "boom"); await settle()
        XCTAssertEqual(runner.run(id)?.executions["p"]?.state, .running, "one failure is not the end")
        XCTAssertTrue(host.cancelled.isEmpty)
        host.set(c, .needsInput); await settle()
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.sessionWaiting))

        host.complete(try session(host, "b"), "B"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .running, "the cancelled branch's session no longer waits for the user")
        var run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.executions["p"]?.state, .done)
        XCTAssertEqual(run.executions["p/a"]?.state, .failed)
        XCTAssertEqual(run.executions["p/b"]?.state, .done)
        XCTAssertEqual(run.executions["p/c"]?.state, .cancelled)
        XCTAssertEqual(host.cancelled, [c])
        XCTAssertEqual(host.starts.last?.title, "My run · after")
        host.complete(try session(host, "after"), "done"); await settle()
        run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .completed)
        XCTAssertEqual(run.executions["p/c"]?.state, .cancelled)

        let failing = try await runner.launch(request(recipe(
            parallel([review("a"), review("b")], join: .any), step("after")), title: "Other"))
        await settle()
        fail(host, try session(host, "b", run: "Other"), "bad"); await settle()
        XCTAssertEqual(runner.run(failing)?.status, .running)
        fail(host, try session(host, "a", run: "Other"), "boom"); await settle()
        XCTAssertEqual(runner.run(failing)?.status, .failed("p: a: boom; b: bad"), "fails only when every branch failed")
        XCTAssertEqual(runner.run(failing)?.executions["p"]?.error, "a: boom; b: bad")
    }

    // MARK: - Verdict

    func testParallelVerdictCombinations() {
        let v = WorkflowRunner.parallelVerdict
        XCTAssertEqual(v([.approved, .approved]), .approved)
        XCTAssertEqual(v([.approved, .changesRequested]), .changesRequested)
        XCTAssertEqual(v([.failed, .changesRequested]), .changesRequested, "changes requested wins over failed")
        XCTAssertEqual(v([.approved, .failed]), .failed)
        XCTAssertEqual(v([.passed, .failed]), .failed)
        XCTAssertEqual(v([.passed, .approved]), .approved)
        XCTAssertEqual(v([.passed, nil]), .passed)
        XCTAssertEqual(v([.approved, nil]), .approved, "a branch with no verdict does not count")
        XCTAssertNil(v([nil, nil]))
        XCTAssertNil(v([]))
    }

    func testACompletedParallelGetsItsBranchesVerdictAndBecomesLatest() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(parallel([review("a"), review("b")]), step("after"))))
        await settle()
        host.complete(try session(host, "a"), "VERDICT: APPROVED"); await settle()
        host.complete(try session(host, "b"), "VERDICT: CHANGES_REQUESTED"); await settle()
        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.executions["p"]?.verdict, .changesRequested)
        XCTAssertEqual(run.latest["p"], "p")
    }

    func testAnyTakesTheWinningBranchsVerdict() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(parallel([review("a"), review("b")], join: .any))))
        await settle()
        host.complete(try session(host, "b"), "VERDICT: APPROVED"); await settle()
        XCTAssertEqual(runner.run(id)?.executions["p"]?.verdict, .approved)
        XCTAssertEqual(runner.run(id)?.executions["p/a"]?.state, .cancelled)
    }

    func testAParallelOfContainersHasNoVerdict() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(parallel([
            .sequence(SequenceNode(id: "s1", steps: [review("a")])), .sequence(SequenceNode(id: "s2", steps: [review("b")])),
        ]))))
        await settle()
        host.complete(try session(host, "a"), "VERDICT: APPROVED"); await settle()
        host.complete(try session(host, "b"), "VERDICT: APPROVED"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
        XCTAssertNil(runner.run(id)?.executions["p"]?.verdict)
    }

    func testResumeDoesNotRerunCompletedBranch() async throws {
        let (runner, host, _, _, _, store) = makeRunner()
        let id = try await runner.launch(request(recipe(parallel([review("a"), review("b")]))))
        await settle()
        host.complete(try session(host, "a"), "A"); await settle()
        let b = try session(host, "b")

        let relaunched = makeRunner(store: store, host: host)
        XCTAssertEqual(relaunched.run(id)?.status, .paused("Interrupted by quit"))
        XCTAssertEqual(relaunched.run(id)?.executions["p/a"]?.state, .done)
        XCTAssertEqual(relaunched.run(id)?.executions["p/b"]?.state, .interrupted)
        host.statuses[b] = nil // the session did not survive the quit
        relaunched.resume(id); await settle()

        XCTAssertEqual(host.starts.map(\.title).filter { $0 == "My run · a" }.count, 1, "the completed branch is not re-run")
        XCTAssertEqual(host.starts.count, 3)
        XCTAssertEqual(host.starts.last?.title, "My run · b")
        host.complete(try session(host, "b"), "B"); await settle()
        XCTAssertEqual(relaunched.run(id)?.status, .completed)
        XCTAssertEqual(relaunched.output(id, key: "p/a"), "A")
    }

    func testBranchAtCapWaitsForSiblingsWithoutCancellingThem() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let loop = WorkflowNode.loop(RepeatNode(id: "l", steps: [review("r")], maxIterations: 1,
                                                stopCondition: .verdict(.approved, of: "r"), onMaxIterations: .pause))
        let id = try await runner.launch(request(recipe(parallel([loop, review("b")]), step("after"))))
        await settle()
        host.complete(try session(host, "r"), "VERDICT: CHANGES_REQUESTED"); await settle()

        var run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.executions["p/l"]?.state, .needsUser)
        XCTAssertEqual(run.executions["p/l"]?.needs, .loopCap)
        XCTAssertEqual(run.status, .running, "the sibling still runs")
        XCTAssertEqual(run.executions["p/b"]?.state, .running)
        XCTAssertTrue(host.cancelled.isEmpty, "a branch waiting for the user does not cancel its sibling")
        XCTAssertNotNil(runner.walkers[id])

        runner.runAnotherPass(id, key: "p/l") // no-op while the sibling runs
        runner.continueAnyway(id, key: "p/l")
        XCTAssertEqual(runner.run(id)?.executions["p/l"]?.extraPasses, 0)
        XCTAssertEqual(runner.run(id)?.executions["p/l"]?.state, .needsUser)
        XCTAssertEqual(runner.run(id)?.status, .running)
        XCTAssertEqual(host.starts.count, 2)

        host.set(try session(host, "b"), .needsInput); await settle()
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.sessionWaiting))
        host.set(try session(host, "b"), .working); await settle()
        XCTAssertEqual(runner.run(id)?.status, .running, "the repeat at its cap does not hold the run while b works")

        host.complete(try session(host, "b"), "B"); await settle()
        run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .needsUser(.loopCap), "the run waits for the user once every branch settled")
        XCTAssertEqual(run.executions["p/b"]?.state, .done)
        XCTAssertNil(runner.walkers[id])
        XCTAssertEqual(host.starts.count, 2, "after does not start")

        runner.runAnotherPass(id, key: "p/l"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .running)
        XCTAssertEqual(host.starts.count, 3)
        XCTAssertEqual(host.starts.last?.title, "My run · r", "only the waiting branch goes on")
        XCTAssertEqual(runner.run(id)?.executions["p/l[2]/r"]?.state, .running)
        host.complete(try session(host, "r"), "VERDICT: APPROVED"); await settle()
        XCTAssertEqual(runner.run(id)?.executions["p"]?.state, .done)
        host.complete(try session(host, "after"), "done"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
        XCTAssertEqual(host.starts.filter { $0.title == "My run · b" }.count, 1, "the finished sibling is not re-run")
    }

    func testFailureCancelsABranchWaitingAtItsCap() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let loop = WorkflowNode.loop(RepeatNode(id: "l", steps: [review("r")], maxIterations: 1,
                                                stopCondition: .verdict(.approved, of: "r"), onMaxIterations: .pause))
        let id = try await runner.launch(request(recipe(parallel([loop, review("b")]))))
        await settle()
        host.complete(try session(host, "r"), "VERDICT: CHANGES_REQUESTED"); await settle()
        XCTAssertEqual(runner.run(id)?.executions["p/l"]?.state, .needsUser)
        fail(host, try session(host, "b"), "boom"); await settle()

        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .failed("p: b: boom"))
        XCTAssertEqual(run.executions["p/l"]?.state, .cancelled)
        XCTAssertEqual(run.executions["p/l"]?.needs, .loopCap, "a re-walk returns to the cap, as after stop")
        XCTAssertNil(runner.walkers[id])
    }

    func testAnyCancelsABranchStillStarting() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        host.holdStarts = true
        let id = try await runner.launch(request(recipe(parallel([review("a"), review("b")], join: .any), step("after"))))
        await settle()
        XCTAssertEqual(host.pendingStarts.count, 2)
        host.releaseStart(); await settle()
        let started = try XCTUnwrap(runner.run(id)?.executions.values.first { $0.sessionID != nil })
        let other = started.key == "p/a" ? "p/b" : "p/a"
        host.complete(try XCTUnwrap(started.sessionID), "done"); await settle()
        XCTAssertEqual(runner.run(id)?.executions[other]?.state, .cancelled)
        XCTAssertEqual(runner.run(id)?.executions["p"]?.state, .running, "the cancelled branch has not unwound yet")

        host.holdStarts = false
        host.releaseStart(); await settle()
        let late = try XCTUnwrap(host.starts.first { $0.title == "My run · \(other.dropFirst(2))" }?.id)
        XCTAssertEqual(host.cancelled, [late], "the session that started late is cancelled")
        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.executions[other]?.state, .cancelled)
        XCTAssertNil(run.executions[other]?.sessionID)
        XCTAssertEqual(run.executions["p"]?.state, .done)
        XCTAssertEqual(host.starts.last?.title, "My run · after")
    }

    private func sequence(_ id: String, _ steps: WorkflowNode...) -> WorkflowNode {
        .sequence(SequenceNode(id: id, steps: steps))
    }

    func testPauseHoldsABranchWhileItsSiblingFinishes() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(parallel([sequence("a", review("a1"), review("a2")), review("b")]))))
        await settle()
        runner.pause(id)
        host.complete(try session(host, "a1"), "A1"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .paused(nil), "a holds at its next node boundary")
        let b = try session(host, "b")
        host.set(b, .needsInput); await settle()
        XCTAssertEqual(runner.run(id)?.status, .paused(nil), "a waiting session does not overwrite the pause")
        XCTAssertEqual(runner.run(id)?.executions["p/b"]?.needs, .sessionWaiting)
        host.set(b, .working); await settle()
        XCTAssertEqual(runner.run(id)?.status, .paused(nil))
        host.complete(b, "B"); await settle()

        XCTAssertEqual(runner.run(id)?.status, .paused(nil))
        XCTAssertEqual(runner.run(id)?.executions["p/b"]?.state, .done)
        XCTAssertEqual(host.starts.count, 2, "a2 waits for resume")
        runner.resume(id); await settle()
        XCTAssertEqual(runner.run(id)?.status, .running)
        XCTAssertEqual(host.starts.last?.title, "My run · a2")
        host.complete(try session(host, "a2"), "A2"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
        XCTAssertTrue(runner.pauseGates.isEmpty)
    }

    func testOneResumeReleasesEveryHeldBranch() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(
            parallel([sequence("a", review("a1"), review("a2")), sequence("b", review("b1"), review("b2"))]))))
        await settle()
        runner.pause(id)
        host.complete(try session(host, "a1"), "A1"); await settle()
        host.complete(try session(host, "b1"), "B1"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .paused(nil))
        XCTAssertEqual(host.starts.count, 2, "both branches hold")
        XCTAssertEqual(runner.pauseGates[id]?.count, 2)
        XCTAssertEqual(runner.run(id)?.events.filter { $0.text == "❚❚ Paused" }.count, 1)

        runner.resume(id); await settle()
        XCTAssertEqual(Set(host.starts.suffix(2).map(\.title)), ["My run · a2", "My run · b2"])
        XCTAssertEqual(runner.run(id)?.status, .running)
        host.complete(try session(host, "a2"), "A2"); await settle()
        host.complete(try session(host, "b2"), "B2"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
        XCTAssertTrue(runner.pauseGates.isEmpty)
    }

    func testFailureCancelsABranchHeldAtThePause() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(parallel([sequence("a", review("a1"), review("a2")), review("b")]))))
        await settle()
        runner.pause(id)
        host.complete(try session(host, "a1"), "A1"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .paused(nil))
        fail(host, try session(host, "b"), "boom"); await settle()

        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .failed("p: b: boom"), "no resume needed")
        XCTAssertEqual(run.executions["p/a"]?.state, .cancelled)
        XCTAssertNil(run.executions["p/a/a2"])
        XCTAssertNil(runner.walkers[id])
        XCTAssertTrue(runner.pauseGates.isEmpty)
        XCTAssertEqual(host.starts.count, 2)
    }

    func testResumeShowsASessionStillWaiting() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(parallel([sequence("a", review("a1"), review("a2")), review("b")]))))
        await settle()
        runner.pause(id)
        host.complete(try session(host, "a1"), "A1"); await settle()
        let b = try session(host, "b")
        host.set(b, .needsInput); await settle()
        XCTAssertEqual(runner.run(id)?.status, .paused(nil))
        runner.resume(id); await settle()
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.sessionWaiting))
        XCTAssertEqual(host.starts.last?.title, "My run · a2")
        host.set(b, .working); await settle()
        XCTAssertEqual(runner.run(id)?.status, .running)
    }

    func testStopCancelsEveryBranch() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(parallel([review("a"), review("b")], join: .any))))
        await settle()
        let a = try session(host, "a"), b = try session(host, "b")
        runner.stop(id); await settle()

        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .stopped, "the cancelled branches are not taken for failures")
        XCTAssertEqual(Set(host.cancelled), [a, b])
        XCTAssertEqual(host.cancelled.count, 2, "each session is cancelled once")
        XCTAssertEqual(run.executions["p"]?.state, .cancelled)
        XCTAssertEqual(run.executions["p/a"]?.state, .cancelled)
        XCTAssertEqual(run.executions["p/b"]?.state, .cancelled)
        XCTAssertTrue(runner.waiters.isEmpty)
        XCTAssertNil(runner.walkers[id])
    }
}
