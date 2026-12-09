import XCTest
import MokaAgents
import MokaCodeReview
@testable import MokaWorkflows

/// A step with a command runs it instead of starting an agent, when the command renders to text.
@MainActor
final class StepCommandTests: XCTestCase {
    private func testStep(_ id: String = "run-tests", command: String = "{{project.testCommand}}",
                          timeout: Int? = 1800) -> WorkflowNode {
        .step(StepNode(id: id, role: "validator", prompt: "Build the project and run its tests.", command: command,
                       commandTimeoutSec: timeout))
    }

    private func waitFor(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            await settle()
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("timed out waiting for \(what)")
    }

    func testACommandRunsInsteadOfAnAgent() async throws {
        let (runner, host, git, _, commands, store) = makeRunner()
        runner.projectValues = { ["testCommand": "swift build && swift test"] }
        commands.enqueue(CommandResult(exitCode: 0, output: "Build complete\nExecuted 3 tests, with 0 failures", timedOut: false))
        let id = try await runner.launch(request(recipe(testStep(), step("after", prompt: "{{run-tests.output}}"))))
        try await waitFor("after to start") { host.starts.count == 1 }

        let run = try XCTUnwrap(runner.run(id))
        let worktree = try XCTUnwrap(run.worktree)
        XCTAssertEqual(commands.calls.map(\.command), ["swift build && swift test"])
        XCTAssertEqual(commands.calls.map(\.cwd), [worktree])
        XCTAssertEqual(commands.calls.map(\.timeoutSec), [1800])
        XCTAssertEqual(host.starts.map(\.title), ["My run · after"], "no session for the test step")
        let e = try XCTUnwrap(run.executions["run-tests"])
        XCTAssertEqual(e.state, .done)
        XCTAssertEqual(e.verdict, .passed)
        XCTAssertEqual(e.exitCode, 0)
        XCTAssertTrue(e.ranCommand)
        XCTAssertNil(e.sessionID)
        XCTAssertEqual(run.latest["run-tests"], "run-tests")
        XCTAssertEqual(store.output(run: id, key: "run-tests"), "passed (exit 0) · swift build && swift test")
        XCTAssertEqual(runner.fullOutput(id, key: "run-tests"), "Build complete\nExecuted 3 tests, with 0 failures")
        XCTAssertEqual(runner.prompt(id, key: "run-tests"), "swift build && swift test")
        XCTAssertTrue(host.starts[0].prompt.contains("<<<output of run-tests\npassed (exit 0) · swift build && swift test\n>>>"))
        XCTAssertTrue(run.events.contains { $0.text == "● run-tests started · swift build && swift test" })
        XCTAssertNotEqual(git.writable[worktree], false, "the worktree is writable while the command runs")
    }

    func testAFailedRunHandsOnItsDigest() async throws {
        let (runner, _, _, reviewer, commands, store) = makeRunner()
        runner.projectValues = { ["testCommand": "npm test"] }
        commands.enqueue(CommandResult(exitCode: 1, output: "FAIL src/a.test.js\nTests: 1 failed, 1 total", timedOut: false))
        let id = try await runner.launch(request(recipe(testStep(),
            .review(ReviewNode(id: "rev", role: "reviewer", checks: ["run-tests"])))))
        try await waitFor("the review") { reviewer.calls.count == 1 }
        let e = try XCTUnwrap(runner.run(id)?.executions["run-tests"])
        XCTAssertEqual(e.verdict, .failed)
        XCTAssertEqual(e.exitCode, 1)
        XCTAssertEqual(e.state, .done, "failing tests do not fail the step")
        let digest = "failed (exit 1) · npm test\nFAIL src/a.test.js\nTests: 1 failed, 1 total\nLast lines:\nFAIL src/a.test.js\nTests: 1 failed, 1 total"
        XCTAssertEqual(store.output(run: id, key: "run-tests"), digest)
        XCTAssertEqual(reviewer.briefs.first?.checks, [ReviewBrief.Check(name: "run-tests", state: "failed", detail: digest)])
    }

    func testATimeoutIsAFailure() async throws {
        let (runner, _, _, _, commands, store) = makeRunner()
        runner.projectValues = { ["testCommand": "make test"] }
        commands.enqueue(CommandResult(exitCode: -1, output: "compiling…", timedOut: true))
        let id = try await runner.launch(request(recipe(testStep(timeout: nil))))
        try await waitFor("the run to complete") { runner.run(id)?.status == .completed }
        XCTAssertEqual(commands.calls.first?.timeoutSec, 600, "the default timeout")
        XCTAssertEqual(store.output(run: id, key: "run-tests"), "timed out after 600 s · make test\nLast lines:\ncompiling…")
        XCTAssertEqual(runner.run(id)?.executions["run-tests"]?.verdict, .failed)
        XCTAssertEqual(runner.run(id)?.executions["run-tests"]?.timedOut, true)
    }

    func testAnEmptyCommandRunsTheAgent() async throws {
        let (runner, host, _, _, commands, _) = makeRunner()
        let id = try await runner.launch(request(recipe(testStep())))
        await settle()
        XCTAssertEqual(commands.calls.count, 0)
        XCTAssertEqual(host.starts.map(\.title), ["My run · run-tests"])
        XCTAssertTrue(host.starts[0].prompt.contains("Build the project and run its tests."))
        host.complete(host.starts[0].id, "STATUS: done\nVERDICT: PASSED"); await settle()
        let e = try XCTUnwrap(runner.run(id)?.executions["run-tests"])
        XCTAssertEqual(e.verdict, .passed)
        XCTAssertFalse(e.ranCommand)
    }

    func testAResumedRunUsesTheValueItStartedWith() async throws {
        let (runner, _, _, _, commands, _) = makeRunner()
        runner.projectValues = { ["testCommand": "make test"] }
        commands.holdRuns = true
        let id = try await runner.launch(request(recipe(testStep())))
        try await waitFor("the command") { commands.pendingRuns == 1 }
        runner.stop(id)
        commands.release()
        runner.projectValues = { ["testCommand": "make check"] }
        commands.holdRuns = false
        runner.resume(id)
        try await waitFor("the run to complete") { runner.run(id)?.status == .completed }
        XCTAssertEqual(commands.calls.map(\.command), ["make test", "make test"])
    }

    /// While its command runs, and after a stop, the step shows as a command, not as an agent step without a session.
    func testARunningStepCommandShowsAsACommand() async throws {
        let (runner, _, _, _, commands, _) = makeRunner()
        runner.projectValues = { ["testCommand": "make test"] }
        commands.holdRuns = true
        let id = try await runner.launch(request(recipe(testStep())))
        try await waitFor("the command") { commands.pendingRuns == 1 }
        XCTAssertEqual(runner.run(id)?.executions["run-tests"]?.ranCommand, true)
        let view = RunView(runner: runner, runID: id, git: FakeGit())
        view.select(node: "run-tests")
        XCTAssertNotNil(view.detailView as? CommandDetailView)
        runner.stop(id)
        commands.release()
        await settle()
        XCTAssertEqual(runner.run(id)?.executions["run-tests"]?.ranCommand, true, "a stopped command step stays a command")
    }

    func testAStepCommandMayUseAnInput() async throws {
        let (runner, host, _, _, commands, _) = makeRunner()
        var r = recipe(testStep("check", command: "{{checkCommand}}"))
        r.inputs = ["checkCommand": WorkflowInput(kind: .string, defaultValue: "")]
        let id = try await runner.launch(request(r, inputs: ["checkCommand": "swift test --filter Login"]))
        try await waitFor("the run to complete") { runner.run(id)?.status == .completed }
        XCTAssertEqual(commands.calls.map(\.command), ["swift test --filter Login"])
        XCTAssertTrue(host.starts.isEmpty)
    }

    func testTheRunViewShowsAStepThatRanAsACommandAsACommand() async throws {
        let (runner, _, _, _, commands, _) = makeRunner()
        runner.projectValues = { ["testCommand": "npm test"] }
        commands.enqueue(CommandResult(exitCode: 1, output: "FAIL a\nTests: 1 failed", timedOut: false))
        let id = try await runner.launch(request(recipe(testStep())))
        try await waitFor("the run to complete") { runner.run(id)?.status == .completed }
        let view = RunView(runner: runner, runID: id, git: FakeGit())
        view.select(node: "run-tests")
        let detail = try XCTUnwrap(view.detailView as? CommandDetailView, "no Open in Agents: there is no session")
        XCTAssertEqual(detail.commandText, "npm test")
        XCTAssertEqual(detail.exitText, "exit 1")
        XCTAssertEqual(detail.shownOutput, "failed (exit 1) · npm test\nFAIL a\nTests: 1 failed\nLast lines:\nFAIL a\nTests: 1 failed"
                       + "\n\nFull output\nFAIL a\nTests: 1 failed")
    }

    func testTheRunViewShowsAStepTheAgentRanAsAStep() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(testStep())))
        await settle()
        host.complete(host.starts[0].id, "STATUS: done\nVERDICT: PASSED"); await settle()
        let view = RunView(runner: runner, runID: id, git: FakeGit())
        view.select(node: "run-tests")
        XCTAssertNotNil(view.detailView as? StepDetailView)
    }
}
