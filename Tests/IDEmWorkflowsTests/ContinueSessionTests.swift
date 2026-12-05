import XCTest
import IDEmAgents
@testable import IDEmWorkflows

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

    func testSecondPassReusesSession() async throws {
        let (runner, host, store, id, s0) = try await afterPass1()
        XCTAssertEqual(runner.run(id)?.stepSessions["impl"], s0)
        XCTAssertEqual(host.starts.count, 2, "no new session for impl's second pass")
        XCTAssertEqual(host.sends.map(\.id), [s0])
        XCTAssertTrue(host.sends.first?.prompt.hasSuffix("pass 2") ?? false)
        let e = try XCTUnwrap(runner.run(id)?.executions["l[2]/impl"])
        XCTAssertEqual(e.state, .running)
        XCTAssertEqual(e.sessionID, s0)
        XCTAssertNotNil(e.launchedAt)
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

    func testXalStepGetsTheFullComposedPromptOnPass2() async throws {
        let planner = continuing("impl", role: "planner", prompt: "Plan pass {{loop.iteration}} for {{task}}")
        let (runner, host, store, id, s0) = try await afterPass1(planner) { r in
            var req = request(r, inputs: ["task": "coupons"])
            req.agents["planner"] = ResolvedAgent(profileID: "xal", model: nil, warning: nil)
            return req
        }
        XCTAssertEqual(host.starts[0].agent.profileID, "xal")
        XCTAssertTrue(host.starts[0].readOnly, "a read-only role runs Xal read-only")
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
        runner.stop(id)
        XCTAssertEqual(host.cancelled, [s0])
        XCTAssertEqual(runner.run(id)?.executions["l[2]/impl"]?.state, .cancelled)
        host.replies[s0] = "partial" // the cancelled turn's last message
        await settle()

        runner.resume(id); await settle()
        XCTAssertEqual(host.sends.map(\.id), [s0, s0], "the cancelled turn is not adopted: the prompt goes again")
        XCTAssertEqual(host.sends.last?.prompt, host.sends.first?.prompt)
        XCTAssertEqual(host.starts.count, 2)
        host.complete(s0, "impl 2"); await settle()
        XCTAssertEqual(store.output(run: id, key: "l[2]/impl"), "impl 2")
    }
}
