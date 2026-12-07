import XCTest
import MokaAgents
@testable import MokaWorkflows

@MainActor
final class RunnerControlTests: XCTestCase {
    func testPauseStopsAtNodeBoundary() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("a"), step("b"))))
        await settle(); runner.pause(id)
        XCTAssertEqual(runner.run(id)?.status, .running, "the running step finishes its turn first")
        host.complete(host.starts[0].id, "A"); await settle()
        XCTAssertEqual(host.starts.count, 1)
        XCTAssertEqual(runner.run(id)?.status, .paused(nil))
        XCTAssertEqual(runner.run(id)?.executions["a"]?.state, .done)
        XCTAssertEqual(runner.run(id)?.events.last?.text, "❚❚ Paused")
        runner.resume(id); await settle()
        XCTAssertEqual(runner.run(id)?.status, .running)
        XCTAssertEqual(host.starts.map(\.title).last, "My run · b")
        XCTAssertEqual(host.starts.count, 2)
        host.complete(host.starts[1].id, "B"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
        XCTAssertTrue(runner.run(id)?.events.map(\.text).contains("▶ Resumed") == true)
    }

    func testStopCancelsSession() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("a"), step("b"))))
        await settle()
        let a = host.starts[0].id
        runner.stop(id); await settle()
        XCTAssertEqual(host.cancelled, [a])
        XCTAssertEqual(runner.run(id)?.status, .stopped)
        XCTAssertEqual(runner.run(id)?.executions["a"]?.state, .cancelled)
        XCTAssertEqual(runner.run(id)?.events.last?.text, "■ Stopped")
        XCTAssertEqual(host.starts.count, 1)
    }

    func testStopReleasesTheWaiterAndIgnoresTheOldSession() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("a"), step("b"))))
        await settle()
        let old = host.starts[0].id
        runner.stop(id); await settle()
        XCTAssertTrue(runner.waiters.isEmpty, "the stopped walker's waiter was resumed and removed")
        XCTAssertNil(runner.walkers[id])
        let stopped = runner.run(id)
        host.complete(old, "late"); await settle()
        XCTAssertEqual(runner.run(id), stopped, "the old session's turn changes nothing")
        XCTAssertNil(runner.output(id, key: "a"))

        runner.resume(id); await settle()
        XCTAssertEqual(host.starts.count, 2, "a restarts in a fresh session")
        XCTAssertEqual(runner.run(id)?.executions["a"]?.sessionID, host.starts[1].id)
        host.complete(host.starts[1].id, "A"); await settle()
        host.complete(host.starts[2].id, "B"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
        XCTAssertEqual(runner.output(id, key: "a"), "A")
    }

    func testResumeRightAfterStopKeepsTheNewWalker() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("a"), step("b"))))
        await settle()
        runner.stop(id)
        runner.resume(id) // the stopped walker has not unwound yet
        await settle()
        XCTAssertNotNil(runner.walkers[id], "the stopped walker must not clear its replacement")
        runner.pause(id)
        host.complete(host.starts[1].id, "A"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .paused(nil))
        XCTAssertEqual(host.starts.count, 2)
    }

    func testResumeAfterRelaunchDoesNotReplayCompletedSteps() async throws {
        let (runner, host, _, _, _, store) = makeRunner()
        let id = try await runner.launch(request(recipe(step("a"), step("b", prompt: "{{previous.output}}"))))
        await settle(); host.complete(host.starts[0].id, "A"); await settle()
        XCTAssertEqual(runner.run(id)?.executions["b"]?.state, .running)

        let relaunched = makeRunner(store: store, host: host)
        XCTAssertEqual(relaunched.run(id)?.status, .paused("Interrupted by quit"))
        XCTAssertEqual(relaunched.run(id)?.executions["a"]?.state, .done)
        XCTAssertEqual(relaunched.run(id)?.executions["b"]?.state, .interrupted)
        XCTAssertEqual(store.loadAll().first?.status, .paused("Interrupted by quit"), "the relaunch state is saved")
        await settle()
        XCTAssertEqual(host.starts.count, 2, "not resumed automatically")

        let gone = host.starts[1].id
        host.statuses[gone] = nil // b's session did not survive the quit
        relaunched.resume(id); await settle()
        XCTAssertEqual(host.closed, [gone])
        XCTAssertEqual(host.starts.count, 3)
        XCTAssertEqual(host.starts.last?.title, "My run · b")
        XCTAssertTrue(host.starts[2].prompt.contains("<<<output of a\nA\n>>>"))
        host.complete(host.starts[2].id, "B"); await settle()
        XCTAssertEqual(relaunched.run(id)?.status, .completed)
    }

    func testSuspendInterruptsRunsWithoutCancellingSessions() async throws {
        let (runner, host, _, _, _, store) = makeRunner()
        let id = try await runner.launch(request(recipe(step("a"), step("b"))))
        await settle()
        runner.suspend(); await settle()
        XCTAssertEqual(host.cancelled, [])
        XCTAssertEqual(runner.run(id)?.status, .paused("Interrupted by quit"))
        XCTAssertEqual(runner.run(id)?.executions["a"]?.state, .interrupted)
        XCTAssertEqual(store.loadAll(), runner.runs)
        XCTAssertTrue(runner.waiters.isEmpty)
        XCTAssertTrue(runner.walkers.isEmpty)
        let suspended = runner.run(id)
        host.complete(host.starts[0].id, "A"); await settle()
        XCTAssertEqual(runner.run(id), suspended)
    }

    func testResumeReattachesRecordedActiveSession() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("a"), step("b"))))
        await settle()
        let s = host.starts[0].id
        runner.suspend(); await settle()
        host.statuses[s] = .needsApproval // still alive, waiting for the user
        runner.resume(id); await settle()
        XCTAssertEqual(host.starts.count, 1, "no second agent beside the live session")
        XCTAssertEqual(host.closed, [])
        XCTAssertEqual(runner.run(id)?.executions["a"]?.sessionID, s)
        XCTAssertEqual(runner.run(id)?.executions["a"]?.state, .needsUser)
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.sessionWaiting))
        host.set(s, .working); await settle()
        host.complete(s, "A"); await settle()
        XCTAssertEqual(runner.output(id, key: "a"), "A")
        XCTAssertEqual(host.starts.map(\.title), ["My run · a", "My run · b"])
    }

    func testResumeCapturesReplyOfRecordedIdleSession() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("a"))))
        await settle()
        let s = host.starts[0].id
        runner.suspend(); await settle()
        host.statuses[s] = .idle // finished its turn while the window was closed
        host.replies[s] = "done meanwhile\nVERDICT: PASSED"
        runner.resume(id); await settle()
        XCTAssertEqual(host.starts.count, 1)
        XCTAssertEqual(host.closed, [])
        XCTAssertEqual(runner.run(id)?.status, .completed)
        XCTAssertEqual(runner.output(id, key: "a"), "done meanwhile\nVERDICT: PASSED")
        XCTAssertEqual(runner.run(id)?.executions["a"]?.verdict, .passed)
    }

    func testResumeRestartsFailedOrSilentRecordedSession() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("a"))))
        await settle()
        let failed = host.starts[0].id
        runner.suspend(); await settle()
        host.statuses[failed] = .failed
        runner.resume(id); await settle()
        XCTAssertEqual(host.closed, [failed])
        XCTAssertEqual(host.starts.count, 2)
        let silent = host.starts[1].id
        XCTAssertEqual(runner.run(id)?.executions["a"]?.sessionID, silent)

        runner.suspend(); await settle()
        host.statuses[silent] = .idle // ended without a reply
        runner.resume(id); await settle()
        XCTAssertEqual(host.closed, [failed, silent])
        XCTAssertEqual(host.starts.count, 3)
        host.complete(host.starts[2].id, "A"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
    }

    func testResumeRestartsATurnAQuitCutShort() async throws {
        let (runner, host, _, _, _, store) = makeRunner()
        let id = try await runner.launch(request(recipe(step("a"))))
        await settle()
        let s = host.starts[0].id
        runner.suspend(); await settle()
        host.statuses[s] = .idle // Agents ends every turn active at quit and marks the session interrupted
        host.interrupted.insert(s)
        host.replies[s] = "half an answ"

        let relaunched = makeRunner(store: store, host: host)
        relaunched.resume(id); await settle()
        XCTAssertEqual(host.closed, [s], "a partial reply is not the step's")
        XCTAssertEqual(host.starts.count, 2)
        XCTAssertEqual(relaunched.run(id)?.executions["a"]?.sessionID, host.starts[1].id)
        host.complete(host.starts[1].id, "A"); await settle()
        XCTAssertEqual(relaunched.run(id)?.status, .completed)
        XCTAssertEqual(relaunched.output(id, key: "a"), "A")
    }

    func testSuspendDuringStartKeepsTheSessionForResume() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        host.holdStarts = true
        let id = try await runner.launch(request(recipe(step("a"))))
        await settle()
        runner.suspend(); await settle()
        host.releaseStart(); await settle()
        let s = host.starts[0].id
        XCTAssertEqual(host.cancelled, [])
        XCTAssertEqual(runner.run(id)?.executions["a"]?.sessionID, s)
        XCTAssertEqual(runner.run(id)?.executions["a"]?.state, .interrupted)
        XCTAssertEqual(runner.run(id)?.status, .paused("Interrupted by quit"))

        host.holdStarts = false
        runner.resume(id); await settle()
        XCTAssertEqual(host.starts.count, 1, "resume reattaches to the session")
        XCTAssertEqual(runner.run(id)?.executions["a"]?.state, .running)
        host.complete(s, "A"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
    }

    func testStopDuringStartCancelsTheNewSession() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        host.holdStarts = true
        let id = try await runner.launch(request(recipe(step("a"))))
        await settle()
        runner.stop(id); await settle()
        host.releaseStart(); await settle()
        XCTAssertEqual(host.cancelled, [host.starts[0].id])
        XCTAssertNil(runner.run(id)?.executions["a"]?.sessionID)
        XCTAssertEqual(runner.run(id)?.status, .stopped)
    }

    func testRelaunchAdoptsSessionCreatedBeforeQuit() async throws {
        let (_, host, _, _, _, store) = makeRunner()
        let launchedAt = Date(timeIntervalSince1970: 1_699_999_000)
        let saved = savedRun(recipe(step("a")), worktree: host.workspaceRoot.path,
                             executions: ["a": NodeExecution(key: "a", nodeID: "a", state: .running, launchedAt: launchedAt)])
        try store.save(saved)
        let sid = UUID()
        host.existing = [("My run · a", launchedAt.addingTimeInterval(1), sid)]
        host.statuses[sid] = .working

        let runner = makeRunner(store: store, host: host)
        XCTAssertEqual(runner.run(saved.id)?.status, .paused("Interrupted by quit"))
        XCTAssertEqual(runner.run(saved.id)?.executions["a"]?.state, .interrupted)
        runner.resume(saved.id); await settle()
        XCTAssertTrue(host.starts.isEmpty)
        XCTAssertEqual(runner.run(saved.id)?.executions["a"]?.sessionID, sid)
        XCTAssertEqual(runner.run(saved.id)?.executions["a"]?.state, .running)
        host.complete(sid, "x"); await settle()
        XCTAssertEqual(runner.run(saved.id)?.status, .completed)
        XCTAssertEqual(runner.output(saved.id, key: "a"), "x")
    }

    func testRelaunchAdoptsIdleSessionsReply() async throws {
        let (_, host, _, _, _, store) = makeRunner()
        let launchedAt = Date(timeIntervalSince1970: 1_699_999_000)
        let saved = savedRun(recipe(step("a")), worktree: host.workspaceRoot.path,
                             executions: ["a": NodeExecution(key: "a", nodeID: "a", state: .running, launchedAt: launchedAt)])
        try store.save(saved)
        let sid = UUID()
        host.existing = [("My run · a", launchedAt, sid)]
        host.statuses[sid] = .idle
        host.replies[sid] = "finished while closed"

        let runner = makeRunner(store: store, host: host)
        runner.resume(saved.id); await settle()
        XCTAssertTrue(host.starts.isEmpty)
        XCTAssertEqual(runner.run(saved.id)?.status, .completed)
        XCTAssertEqual(runner.output(saved.id, key: "a"), "finished while closed")
    }

    func testRelaunchDoesNotAdoptSessionOfAnotherRun() async throws {
        let (_, host, _, _, _, store) = makeRunner()
        let launchedAt = Date(timeIntervalSince1970: 1_699_999_000)
        let sid = UUID()
        try store.save(savedRun(recipe(step("a")), worktree: host.workspaceRoot.path, status: .completed,
                                executions: ["a": NodeExecution(key: "a", nodeID: "a", state: .done, sessionID: sid)]))
        let saved = savedRun(recipe(step("a")), worktree: host.workspaceRoot.path,
                             executions: ["a": NodeExecution(key: "a", nodeID: "a", state: .running, launchedAt: launchedAt)])
        try store.save(saved)
        host.existing = [("My run · a", launchedAt, sid)]
        host.statuses[sid] = .idle

        let runner = makeRunner(store: store, host: host)
        runner.resume(saved.id); await settle()
        XCTAssertEqual(host.starts.count, 1, "a session another run owns is not adopted")
        XCTAssertEqual(runner.run(saved.id)?.executions["a"]?.sessionID, host.starts[0].id)
    }

    func testRelaunchDoesNotAdoptAnotherRunsContinuedSession() async throws {
        let (_, host, _, _, _, store) = makeRunner()
        let launchedAt = Date(timeIntervalSince1970: 1_699_999_000)
        let sid = UUID()
        var other = savedRun(recipe(step("a")), worktree: host.workspaceRoot.path, status: .completed,
                             executions: ["a": NodeExecution(key: "a", nodeID: "a", state: .done)])
        other.stepSessions = ["a": sid] // no execution names it (a retry cleared it), the step still continues it
        try store.save(other)
        let saved = savedRun(recipe(step("a")), worktree: host.workspaceRoot.path,
                             executions: ["a": NodeExecution(key: "a", nodeID: "a", state: .running, launchedAt: launchedAt)])
        try store.save(saved)
        host.existing = [("My run · a", launchedAt, sid)]
        host.statuses[sid] = .working

        let runner = makeRunner(store: store, host: host)
        runner.resume(saved.id); await settle()
        XCTAssertEqual(host.starts.count, 1, "a session another run continues is not adopted")
        XCTAssertEqual(runner.run(saved.id)?.executions["a"]?.sessionID, host.starts[0].id)
    }

    func testLateCallbackFromSupersededSessionIsIgnored() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("a"))))
        await settle()
        let s1 = host.starts[0].id
        host.set(s1, .failed); await settle()
        XCTAssertEqual(runner.run(id)?.executions["a"]?.state, .failed)
        runner.retry(id, key: "a"); await settle()
        XCTAssertEqual(host.starts.count, 2)
        let s2 = host.starts[1].id
        let retried = runner.run(id)
        host.complete(s1, "stale"); await settle()
        XCTAssertEqual(runner.run(id), retried)
        XCTAssertNil(runner.output(id, key: "a"))
        host.complete(s2, "fresh"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
        XCTAssertEqual(runner.output(id, key: "a"), "fresh")
    }

    func testStaleCallbackFromRetriedExecutionsSessionIsIgnored() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let seq = WorkflowNode.sequence(SequenceNode(id: "s", steps: [step("x")]))
        let id = try await runner.launch(request(recipe(seq, step("b"))))
        await settle()
        let s1 = host.starts[0].id
        runner.stop(id); await settle()
        XCTAssertEqual(runner.run(id)?.executions["s/x"]?.state, .cancelled)
        runner.retry(id, key: "s/x"); await settle()
        XCTAssertEqual(runner.run(id)?.events.map(\.text).contains("↻ Retrying s/x"), true)
        let s2 = host.starts[1].id
        host.set(s1, .working); host.complete(s1, "stale"); await settle()
        XCTAssertEqual(runner.run(id)?.executions["s/x"]?.state, .running)
        XCTAssertEqual(runner.run(id)?.executions["s/x"]?.sessionID, s2)
        XCTAssertEqual(host.starts.count, 2)
        host.complete(s2, "X"); await settle()
        XCTAssertEqual(runner.output(id, key: "s/x"), "X")
        XCTAssertEqual(runner.run(id)?.executions["s"]?.state, .done)
    }

    func testRetryFailedStep() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let seq = WorkflowNode.sequence(SequenceNode(id: "s", steps: [step("x")]))
        let id = try await runner.launch(request(recipe(step("a"), seq)))
        await settle(); host.complete(host.starts[0].id, "A"); await settle()
        host.errors[host.starts[1].id] = "boom"
        host.set(host.starts[1].id, .failed); await settle()
        XCTAssertEqual(runner.run(id)?.status, .failed("x: boom"))
        XCTAssertEqual(runner.run(id)?.executions["s"]?.state, .failed)

        runner.retry(id, key: "s/x")
        let reset = try XCTUnwrap(runner.run(id)?.executions["s/x"])
        XCTAssertNil(reset.error)
        XCTAssertNil(reset.sessionID)
        XCTAssertNil(reset.launchedAt)
        XCTAssertEqual(runner.run(id)?.executions["s"]?.state, .pending)
        XCTAssertEqual(runner.run(id)?.status, .running)
        await settle()
        XCTAssertEqual(host.starts.count, 3, "only the failed step runs again")
        XCTAssertEqual(host.starts[2].title, "My run · x")
        host.complete(host.starts[2].id, "X"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
        XCTAssertEqual(runner.run(id)?.executions["s/x"]?.state, .done)
    }

    func testDeleteRemovesReviewsAndRestoresWritable() async throws {
        let (runner, host, git, reviewer, _, store) = makeRunner()
        let id = try await runner.launch(request(recipe(step("a"))))
        await settle()
        let worktree = try XCTUnwrap(runner.run(id)?.worktree)
        var seen: [UUID] = []
        _ = runner.addObserver { seen.append($0) }
        await runner.delete(id)
        XCTAssertEqual(host.cancelled, [host.starts[0].id], "a running run is stopped first")
        XCTAssertEqual(reviewer.removedRuns, [id])
        XCTAssertEqual(git.writable[worktree], true)
        XCTAssertTrue(store.loadAll().isEmpty)
        XCTAssertNil(runner.run(id))
        XCTAssertTrue(runner.runs.isEmpty)
        XCTAssertEqual(seen.last, id)
        host.complete(host.starts[0].id, "late"); await settle()
        XCTAssertTrue(store.loadAll().isEmpty)
    }

    func testMarkFinished() async throws {
        let (runner, host, _, _, _, store) = makeRunner()
        let id = try await runner.launch(request(recipe(step("a"))))
        await settle(); host.complete(host.starts[0].id, "A"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
        runner.markFinished(id, outcome: "merged")
        XCTAssertEqual(runner.run(id)?.status, .finished("merged"))
        XCTAssertEqual(runner.run(id)?.events.last?.text, "✓ Finished · merged")
        runner.markFinished(id, outcome: "discarded")
        XCTAssertEqual(runner.run(id)?.status, .finished("merged"))
        XCTAssertEqual(runner.run(id)?.events.filter { $0.text.hasPrefix("✓ Finished") }.count, 1)
        XCTAssertEqual(store.loadAll(), runner.runs)
    }

    func testControlsInTheWrongStateAreNoOps() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("a"))))
        await settle()
        let running = runner.run(id)
        runner.resume(id); await settle()
        XCTAssertEqual(runner.run(id), running, "resume on a running run")
        XCTAssertEqual(host.starts.count, 1)
        host.complete(host.starts[0].id, "A"); await settle()
        let completed = runner.run(id)
        runner.pause(id); runner.stop(id); runner.resume(id); runner.retry(id, key: "a"); await settle()
        XCTAssertEqual(runner.run(id), completed, "pause, stop, resume and retry on a completed run")
        XCTAssertEqual(host.cancelled, [])
        XCTAssertEqual(host.starts.count, 1)
    }

    // MARK: - Helpers

    private func savedRun(_ r: WorkflowRecipe, worktree: String, status: RunStatus = .running,
                          executions: [String: NodeExecution]) -> WorkflowRun {
        let req = request(r)
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        return WorkflowRun(title: req.title, slug: "my-run", recipe: r, recipeText: req.recipeText, recipeScope: .project,
                           inputs: [:], agents: req.agents, baseCommit: "base123", branch: "wf/my-run", worktree: worktree,
                           createdAt: t, updatedAt: t, status: status, executions: executions)
    }
}
