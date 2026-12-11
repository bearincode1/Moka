import XCTest
import MokaAgents
@testable import MokaWorkflows

@MainActor
final class ContinueSessionTests: XCTestCase {
    /// A step that continues its session across executions.
    private func continuing(_ id: String, role: String = "coder", prompt: String = "pass {{loop.iteration}}",
                            artifacts: [String: String] = [:]) -> WorkflowNode {
        .step(StepNode(id: id, role: role, prompt: prompt, artifacts: artifacts, continueSession: true))
    }

    /// `impl` then a reviewer `r`, repeated until `r` approves.
    private func loop(_ impl: WorkflowNode, max: Int = 3) -> WorkflowNode {
        .loop(RepeatNode(id: "l", steps: [impl, step("r", role: "reviewer")], maxIterations: max,
                         stopCondition: .verdict(.approved, of: "r"), onMaxIterations: .pause))
    }

    /// Runs pass 1 of `loop(impl)`: `impl` replies, then `r` asks for changes. Returns the run and `impl`'s session.
    private func afterPass1(_ impl: WorkflowNode? = nil, _ req: ((WorkflowRecipe) -> LaunchRequest)? = nil)
        async throws -> (WorkflowRunner, FakeSessionHost, WorkflowStore, UUID, UUID) {
        let (runner, host, _, _, _, store) = makeRunner()
        let r = recipe(loop(impl ?? continuing("impl")))
        let id = try await runner.launch((req ?? { request($0) })(r))
        await settle()
        let s0 = host.starts[0].id
        host.complete(s0, "impl 1"); await settle()
        host.complete(host.starts[1].id, "VERDICT: CHANGES_REQUESTED"); await settle()
        return (runner, host, store, id, s0)
    }

    func testRequiredQuestionsAreAskedOnTheFirstPassOnly() async throws {
        let impl = WorkflowNode.step(StepNode(id: "impl", role: "coder", prompt: "pass {{loop.iteration}}",
                                              continueSession: true, requireQuestions: true))
        let (_, host, _, _, s0) = try await afterPass1(impl)
        XCTAssertTrue(host.starts[0].prompt.contains("Do not write it yet."), "pass 1 asks first")
        XCTAssertFalse(host.sends[0].prompt.contains("Do not write it yet."), "pass 2 does not ask again")
        XCTAssertTrue(host.sends[0].prompt.contains("you may instead reply"), "pass 2 may still ask")
        XCTAssertEqual(host.sends.map(\.id), [s0])
    }

    func testSecondPassReusesSession() async throws {
        let (runner, host, store, id, s0) = try await afterPass1()
        XCTAssertEqual(runner.run(id)?.stepSessions["impl"], s0)
        XCTAssertEqual(host.starts.count, 2, "no new session for impl's second pass")
        XCTAssertEqual(host.sends.map(\.id), [s0])
        XCTAssertTrue(host.sends.first?.prompt.contains("pass 2\n\n" + StepText.contract) ?? false, "the whole composed prompt, contract included")
        let e = try XCTUnwrap(runner.run(id)?.executions["l[2]/impl"])
        XCTAssertEqual(e.state, .running)
        XCTAssertEqual(e.sessionID, s0)
        XCTAssertNotNil(e.launchedAt)
        XCTAssertEqual(e.replyBaseline, "impl 1", "the session's reply before the send")
        XCTAssertEqual(store.prompt(run: id, key: "l[2]/impl"), host.sends.first?.prompt)

        host.complete(s0, "impl 2"); await settle()
        XCTAssertEqual(store.output(run: id, key: "l[2]/impl"), "impl 2")
        XCTAssertEqual(store.output(run: id, key: "l[1]/impl"), "impl 1")
        XCTAssertEqual(host.starts.map(\.title), ["My run · impl", "My run · r", "My run · r"], "the reviewer starts anew")
        host.complete(host.starts[2].id, "VERDICT: APPROVED"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
        XCTAssertEqual(host.sends.count, 1)
    }

    func testFallsBackToNewSessionWhenGone() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(loop(continuing("impl")))))
        await settle()
        let s0 = host.starts[0].id
        host.complete(s0, "impl 1"); await settle()
        host.delete(s0) // the user deleted the session in Agents
        host.complete(host.starts[1].id, "VERDICT: CHANGES_REQUESTED"); await settle()
        XCTAssertTrue(host.sends.isEmpty)
        XCTAssertEqual(host.starts.map(\.title), ["My run · impl", "My run · r", "My run · impl"])
        let s1 = host.starts[2].id
        XCTAssertEqual(runner.run(id)?.stepSessions["impl"], s1)
        XCTAssertEqual(runner.run(id)?.executions["l[2]/impl"]?.sessionID, s1)

        host.complete(s1, "impl 2"); await settle()
        host.statuses[s1] = .failed // a failed session is not continued either
        host.complete(host.starts[3].id, "VERDICT: CHANGES_REQUESTED"); await settle()
        XCTAssertTrue(host.sends.isEmpty)
        XCTAssertEqual(host.starts.count, 5)
        XCTAssertEqual(host.starts[4].title, "My run · impl")
        XCTAssertEqual(runner.run(id)?.stepSessions["impl"], host.starts[4].id)
    }

    func testWithoutContinueEachPassStartsNewSession() async throws {
        let (runner, host, _, id, s0) = try await afterPass1(step("impl", prompt: "pass {{loop.iteration}}"))
        XCTAssertTrue(host.sends.isEmpty)
        XCTAssertEqual(host.starts.map(\.title), ["My run · impl", "My run · r", "My run · impl"])
        XCTAssertNotEqual(host.starts[2].id, s0)
        XCTAssertTrue(runner.run(id)?.stepSessions.isEmpty ?? false)
    }

    func testContinuedStepGetsTheFullComposedPromptOnPass2() async throws {
        let planner = continuing("impl", role: "planner", prompt: "Plan pass {{loop.iteration}} for {{task}}")
        let (runner, host, store, id, s0) = try await afterPass1(planner) { r in
            request(r, inputs: ["task": "coupons"])
        }
        XCTAssertTrue(host.starts[0].readOnly, "a read-only role runs read-only")
        let role = try XCTUnwrap(builtInRole("planner"))
        let composed = StepText.compose(role: role, prompt: "Plan pass 2 for coupons", artifacts: [], allowQuestions: false)
        XCTAssertEqual(host.sends.map(\.id), [s0])
        XCTAssertEqual(host.sends.first?.prompt, composed, "role instructions and the whole rendered prompt, every pass")
        XCTAssertEqual(store.prompt(run: id, key: "l[2]/impl"), composed)
        host.complete(s0, "plan 2"); await settle()
        XCTAssertEqual(store.output(run: id, key: "l[2]/impl"), "plan 2")
        XCTAssertEqual(runner.run(id)?.executions["l[2]/impl"]?.state, .done)
    }

    func testRetryOfFailedExecutionReusesSession() async throws {
        let (runner, host, _, _, _, store) = makeRunner()
        let id = try await runner.launch(request(recipe(continuing("impl", prompt: "do it", artifacts: ["notes": "notes.md"]))))
        await settle()
        let s0 = host.starts[0].id
        host.complete(s0, "forgot the notes"); await settle()
        XCTAssertEqual(runner.run(id)?.executions["impl"]?.state, .failed)
        XCTAssertEqual(runner.run(id)?.status, .failed("impl: impl did not produce notes"))

        runner.retry(id, key: "impl"); await settle()
        XCTAssertEqual(host.starts.count, 1, "the retry continues the session")
        XCTAssertEqual(host.sends.map(\.id), [s0])
        XCTAssertEqual(host.sends.first?.prompt, host.starts[0].prompt)
        XCTAssertEqual(runner.run(id)?.executions["impl"]?.sessionID, s0)
        let worktree = try XCTUnwrap(runner.run(id)?.worktree)
        try Data("notes".utf8).write(to: URL(fileURLWithPath: worktree).appendingPathComponent("notes.md"))
        host.complete(s0, "wrote the notes"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
        XCTAssertEqual(store.output(run: id, key: "impl"), "wrote the notes")
    }

    func testReuseWaitsForAUserTurnInFlight() async throws {
        let (runner, host, _, _, _, store) = makeRunner()
        let id = try await runner.launch(request(recipe(loop(continuing("impl")))))
        await settle()
        let s0 = host.starts[0].id
        host.complete(s0, "impl 1"); await settle()
        host.set(s0, .working) // the user talks to impl's session while the reviewer works
        host.complete(host.starts[1].id, "VERDICT: CHANGES_REQUESTED"); await settle()
        XCTAssertTrue(host.sends.isEmpty, "waits for the user's turn")
        XCTAssertEqual(host.starts.count, 2)
        XCTAssertEqual(runner.run(id)?.executions["l[2]/impl"]?.state, .running)
        XCTAssertNil(runner.run(id)?.executions["l[2]/impl"]?.sessionID)

        host.set(s0, .needsApproval); await settle()
        XCTAssertEqual(runner.run(id)?.executions["l[2]/impl"]?.needs, .sessionWaiting)
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.sessionWaiting))
        host.set(s0, .working); await settle()
        XCTAssertEqual(runner.run(id)?.status, .running)

        host.complete(s0, "the user's answer"); await settle()
        XCTAssertEqual(host.sends.map(\.id), [s0])
        XCTAssertEqual(runner.run(id)?.executions["l[2]/impl"]?.sessionID, s0)
        host.complete(s0, "impl 2"); await settle()
        XCTAssertEqual(store.output(run: id, key: "l[2]/impl"), "impl 2", "the user's turn is not the step's reply")
    }

    func testRelaunchMidPass2ReattachesToSameSession() async throws {
        let (runner, host, store, id, s0) = try await afterPass1()
        XCTAssertEqual(host.sends.count, 1)
        runner.suspend() // the app quit while impl works on pass 2

        let relaunched = makeRunner(store: store, host: host)
        XCTAssertEqual(relaunched.run(id)?.executions["l[2]/impl"]?.state, .interrupted)
        relaunched.resume(id); await settle()
        XCTAssertEqual(host.sends.count, 1, "still working on it: not sent again")
        XCTAssertEqual(host.starts.count, 2)
        XCTAssertEqual(relaunched.run(id)?.executions["l[2]/impl"]?.state, .running)
        XCTAssertEqual(relaunched.run(id)?.executions["l[2]/impl"]?.sessionID, s0)
        host.complete(s0, "impl 2"); await settle()
        XCTAssertEqual(store.output(run: id, key: "l[2]/impl"), "impl 2")
        XCTAssertEqual(host.starts.last?.title, "My run · r")
    }

    func testStopMidPass2SendsAgainOnResume() async throws {
        let (runner, host, store, id, s0) = try await afterPass1()
        host.holdCancel = true // the agent has not ended the cancelled turn yet
        runner.stop(id)
        XCTAssertEqual(host.cancelled, [s0])
        XCTAssertEqual(runner.run(id)?.executions["l[2]/impl"]?.state, .cancelled)
        await settle()

        runner.resume(id); await settle()
        XCTAssertEqual(host.sends.count, 1, "nothing is sent while the cancelled turn is in flight")
        host.complete(s0, "partial"); await settle() // the cancelled turn's last message
        XCTAssertEqual(host.sends.map(\.id), [s0, s0], "the cancelled turn is not adopted: the prompt goes again")
        XCTAssertEqual(host.sends.last?.prompt, host.sends.first?.prompt)
        XCTAssertEqual(host.starts.count, 2)
        host.complete(s0, "impl 2"); await settle()
        XCTAssertEqual(store.output(run: id, key: "l[2]/impl"), "impl 2")
        XCTAssertNotEqual(store.output(run: id, key: "l[2]/impl"), "partial")
    }

    /// Pass 2 sent to `s0`, then the app quit; `prepare` sets the session as the relaunch finds it. Returns the
    /// relaunched runner, resumed.
    private func relaunchMidPass2(_ prepare: (FakeSessionHost, UUID) -> Void) async throws
        -> (WorkflowRunner, FakeSessionHost, WorkflowStore, UUID, UUID) {
        let (runner, host, store, id, s0) = try await afterPass1()
        XCTAssertEqual(runner.run(id)?.executions["l[2]/impl"]?.replyBaseline, "impl 1")
        runner.suspend()
        prepare(host, s0)
        let relaunched = makeRunner(store: store, host: host)
        relaunched.resume(id); await settle()
        return (relaunched, host, store, id, s0)
    }

    func testRelaunchAfterAQuitCutPass2ShortSendsAgain() async throws {
        let (runner, host, store, id, s0) = try await relaunchMidPass2 { host, s0 in
            host.statuses[s0] = .idle // Agents ends every turn active at quit and marks the session interrupted
            host.interrupted.insert(s0)
        }
        XCTAssertEqual(host.sends.map(\.id), [s0, s0], "the pass-1 reply is not taken as pass 2's")
        XCTAssertEqual(host.sends.last?.prompt, host.sends.first?.prompt)
        XCTAssertEqual(host.closed, [], "a continued session is kept")
        XCTAssertEqual(host.starts.count, 2)
        XCTAssertEqual(runner.run(id)?.executions["l[2]/impl"]?.state, .running)
        host.complete(s0, "impl 2"); await settle()
        XCTAssertEqual(store.output(run: id, key: "l[2]/impl"), "impl 2")
    }

    func testRelaunchBeforeThePromptReachedTheSessionSendsAgain() async throws {
        let (_, host, store, id, s0) = try await relaunchMidPass2 { host, s0 in
            host.statuses[s0] = .idle // never got the prompt: its last reply is still pass 1's
        }
        XCTAssertEqual(host.sends.map(\.id), [s0, s0])
        XCTAssertEqual(host.closed, [])
        host.complete(s0, "impl 2"); await settle()
        XCTAssertEqual(store.output(run: id, key: "l[2]/impl"), "impl 2")
    }

    func testRelaunchCapturesAPass2TurnThatFinishedWhileClosed() async throws {
        let (runner, host, store, id, _) = try await relaunchMidPass2 { host, s0 in
            host.statuses[s0] = .idle
            host.replies[s0] = "impl 2"
        }
        XCTAssertEqual(host.sends.count, 1, "not sent again")
        XCTAssertEqual(store.output(run: id, key: "l[2]/impl"), "impl 2")
        XCTAssertEqual(runner.run(id)?.executions["l[2]/impl"]?.state, .done)
        XCTAssertEqual(host.starts.last?.title, "My run · r")
    }

    func testFirstPassCutShortByAQuitRestartsAndIsContinuedFromTheNewSession() async throws {
        let (runner, host, _, _, _, store) = makeRunner()
        let id = try await runner.launch(request(recipe(loop(continuing("impl")))))
        await settle()
        let s0 = host.starts[0].id
        XCTAssertEqual(runner.run(id)?.stepSessions["impl"], s0)
        runner.suspend()
        host.statuses[s0] = .idle
        host.interrupted.insert(s0)
        host.replies[s0] = "half an answ"

        let relaunched = makeRunner(store: store, host: host)
        relaunched.resume(id); await settle()
        XCTAssertEqual(host.closed, [s0])
        XCTAssertEqual(host.starts.count, 2)
        let s1 = host.starts[1].id
        XCTAssertEqual(relaunched.run(id)?.stepSessions["impl"], s1)
        host.complete(s1, "impl 1"); await settle()
        XCTAssertEqual(store.output(run: id, key: "l[1]/impl"), "impl 1")
        host.complete(host.starts[2].id, "VERDICT: CHANGES_REQUESTED"); await settle()
        XCTAssertEqual(host.sends.map(\.id), [s1], "pass 2 continues the new session, never the closed one")
    }
}
