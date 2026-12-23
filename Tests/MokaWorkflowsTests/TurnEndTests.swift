import XCTest
import MokaAgents
@testable import MokaWorkflows

/// A step is done when its agent finished, not whenever its session falls idle.
@MainActor
final class TurnEndTests: XCTestCase {
    private func sid(_ host: FakeSessionHost, _ title: String) throws -> UUID {
        try XCTUnwrap(host.starts.last { $0.title == "My run · \(title)" }?.id, "no session for \(title)")
    }

    func testStoppingTheAgentDoesNotFinishTheStep() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(
            step("plan", role: "planner", artifacts: ["spec": "{{run.dir}}/spec.md"]), step("after"))))
        await settle()
        host.complete(try sid(host, "plan"), "I'll start by reading", end: .cancelled); await settle()

        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.executions["plan"]?.state, .failed)
        XCTAssertEqual(run.executions["plan"]?.error, "The agent was stopped before it finished.")
        XCTAssertEqual(host.starts.count, 1, "the next step does not start")
        let path = try XCTUnwrap(run.worktree) + "/.moka/specs/my-run/spec.md"
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "a half-written reply is not the document")
    }

    func testARefusalFailsTheStep() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("impl"))))
        await settle()
        host.complete(try sid(host, "impl"), "I can't", end: .refusal); await settle()
        XCTAssertEqual(runner.run(id)?.executions["impl"]?.error, "The agent declined to go on.")
    }

    func testACutOffTurnGoesOnInTheSameSession() async throws {
        for end in [StopReason.max_tokens, .max_turn_requests] {
            let (runner, host, _, _, _, store) = makeRunner()
            let id = try await runner.launch(request(recipe(step("impl"))))
            await settle()
            let s = try sid(host, "impl")
            host.complete(s, "half of it", end: end); await settle()
            XCTAssertEqual(host.sends.map(\.id), [s])
            XCTAssertEqual(host.sends.first?.prompt, StepText.goOn(.cutOff))
            XCTAssertEqual(runner.run(id)?.executions["impl"]?.state, .running)
            host.complete(s, "STATUS: done\nall of it"); await settle()
            XCTAssertEqual(runner.run(id)?.status, .completed)
            XCTAssertEqual(store.output(run: id, key: "impl"), "STATUS: done\nall of it")
            XCTAssertEqual(host.starts.count, 1)
        }
    }

    func testATurnCutOffAgainAndAgainFails() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("impl"))))
        await settle()
        let s = try sid(host, "impl")
        for _ in 0..<4 { host.complete(s, "more", end: .max_turn_requests); await settle() }
        XCTAssertEqual(host.sends.count, 3, "it is sent on three times at most")
        XCTAssertEqual(runner.run(id)?.executions["impl"]?.state, .failed)
        XCTAssertEqual(runner.run(id)?.executions["impl"]?.error, "The agent reached its limit for one turn before it finished.")
    }

    func testAnEmptyReplyIsAskedForOnceThenFails() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("impl"))))
        await settle()
        let s = try sid(host, "impl")
        host.complete(s, "  \n"); await settle()
        XCTAssertEqual(host.sends.map(\.prompt), [StepText.goOn(.noReply)])
        host.complete(s, ""); await settle()
        XCTAssertEqual(host.sends.count, 1)
        XCTAssertEqual(runner.run(id)?.executions["impl"]?.error, "The agent ended its turn without a result.")
    }

    /// A turn of the user's in a session a step continues may end any way: the step only waits for it.
    func testAUsersStoppedTurnDoesNotCostTheStepItsSession() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let coder = WorkflowNode.step(StepNode(id: "impl", role: "coder", prompt: "do it", continueSession: true))
        let id = try await runner.launch(request(recipe(
            .loop(RepeatNode(id: "l", steps: [coder, step("r", role: "reviewer")], maxIterations: 3,
                             stopCondition: .verdict(.approved, of: "r"))))))
        await settle()
        let s = try sid(host, "impl")
        host.complete(s, "STATUS: done"); await settle()
        host.set(s, .working) // the user writes in the coder's session …
        host.complete(try sid(host, "r"), "VERDICT: CHANGES_REQUESTED"); await settle()
        host.complete(s, "", end: .cancelled); await settle() // … and stops it
        XCTAssertEqual(host.sends.last?.id, s, "the coder goes on in its session")
        XCTAssertEqual(host.starts.filter { $0.title == "My run · impl" }.count, 1)
        XCTAssertEqual(runner.run(id)?.status, .running)
    }

    // MARK: Verdicts

    func testAMissingVerdictIsAskedForOnce() async throws {
        let (runner, host, _, _, _, store) = makeRunner()
        let id = try await runner.launch(request(recipe(
            .loop(RepeatNode(id: "l", steps: [step("impl"), step("r", role: "reviewer")], maxIterations: 3,
                             stopCondition: .verdict(.approved, of: "r"))))))
        await settle()
        host.complete(try sid(host, "impl"), "STATUS: done"); await settle()
        let r = try sid(host, "r")
        host.complete(r, "STATUS: done\nLooks good to me."); await settle()
        XCTAssertEqual(host.sends.map(\.id), [r])
        XCTAssertEqual(host.sends.first?.prompt, StepText.askVerdict([.approved, .changesRequested]))
        XCTAssertEqual(runner.run(id)?.executions["l[1]/r"]?.state, .running)
        host.complete(r, "VERDICT: APPROVED"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
        XCTAssertEqual(runner.run(id)?.executions["l[1]/r"]?.verdict, .approved)
        XCTAssertEqual(store.output(run: id, key: "l[1]/r"), "STATUS: done\nLooks good to me.\n\nVERDICT: APPROVED",
                       "the report stays the step's output")
    }

    func testACheckOfAReviewIsAskedForItsVerdict() async throws {
        let (runner, host, _, reviewer, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(
            step("tests", role: "validator"), .review(ReviewNode(id: "rev", role: "reviewer", checks: ["tests"])))))
        await settle()
        let t = try sid(host, "tests")
        host.complete(t, "All 12 tests pass."); await settle()
        XCTAssertEqual(host.sends.first?.prompt, StepText.askVerdict([.passed, .failed]))
        host.complete(t, "**VERDICT: PASSED**"); await settle()
        XCTAssertEqual(reviewer.calls.count, 1)
        XCTAssertEqual(runner.run(id)?.status, .completed)
    }

    func testAStepWhoseVerdictNobodyReadsIsNotAsked() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("impl"))))
        await settle()
        host.complete(try sid(host, "impl"), "STATUS: done"); await settle()
        XCTAssertTrue(host.sends.isEmpty)
        XCTAssertEqual(runner.run(id)?.status, .completed)
    }
}
