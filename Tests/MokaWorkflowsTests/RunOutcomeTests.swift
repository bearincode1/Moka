import XCTest
import MokaAgents
import MokaCodeReview
@testable import MokaWorkflows

/// What a run makes of checks that fail, passes that change nothing, and steps that are retried.
@MainActor
final class RunOutcomeTests: XCTestCase {
    private func sid(_ host: FakeSessionHost, _ title: String) throws -> UUID {
        try XCTUnwrap(host.starts.last { $0.title == "My run · \(title)" }?.id, "no session for \(title)")
    }

    private func waitFor(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            await settle()
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("timed out waiting for \(what)")
    }

    private func loop(_ steps: [WorkflowNode], max: Int = 3, until condition: StopCondition? = .verdict(.approved, of: "r"),
                      onMax: OnMaxIterations = .pause) -> WorkflowNode {
        .loop(RepeatNode(id: "l", steps: steps, maxIterations: max, stopCondition: condition, onMaxIterations: onMax))
    }

    private func finding(_ severity: FindingSeverity, _ title: String) -> ReviewFinding {
        ReviewFinding(id: title, file: "a.swift", line: 1, title: title, comment: "c", rationale: "w", nextAction: "f",
                      severity: severity, category: .correctness, anchored: true, status: .pending)
    }

    // MARK: The end of a run

    func testARunThatEndsOnAFailedCheckSaysSo() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("impl"), step("verify", role: "validator"))))
        await settle()
        host.complete(try sid(host, "impl"), "STATUS: done"); await settle()
        host.complete(try sid(host, "verify"), "AC-1: fail — crashes\nVERDICT: FAILED"); await settle()
        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .completed)
        XCTAssertEqual(run.unresolved, ["verify"])
        XCTAssertEqual(WorkflowStyle.statusText(run), "Ready to finish · verify did not pass · <1 min")
        XCTAssertEqual(run.events.last { $0.text.contains("Run completed") }?.level, "warn")
    }

    func testAFailureThatLaterWorkMayHaveFixedIsNotReported() async throws {
        let (runner, host, _, _, commands, _) = makeRunner()
        commands.enqueue(CommandResult(exitCode: 1, output: "1 failed", timedOut: false))
        let id = try await runner.launch(request(recipe(.command(CommandNode(id: "lint", run: "lint")), step("fix"))))
        try await waitFor("fix") { !host.starts.isEmpty }
        host.complete(try sid(host, "fix"), "STATUS: done"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
        XCTAssertNil(runner.run(id)?.unresolved)
    }

    // MARK: Failed checks and the review

    func testAReviewWaitsUntilTheChecksPass() async throws {
        let (runner, host, _, reviewer, commands, store) = makeRunner()
        commands.enqueue(CommandResult(exitCode: 1, output: "1 failed", timedOut: false))
        commands.enqueue(CommandResult(exitCode: 0, output: "", timedOut: false))
        let coder = WorkflowNode.step(StepNode(id: "impl", role: "coder", prompt: "[{{r.output}}]", continueSession: true))
        let id = try await runner.launch(request(recipe(loop([
            coder, .command(CommandNode(id: "tests", run: "t")), .review(ReviewNode(id: "r", role: "reviewer", checks: ["tests"])),
        ]))))
        await settle()
        let s = try sid(host, "impl")
        host.complete(s, "STATUS: done")
        try await waitFor("the second pass") { host.sends.count == 1 }
        XCTAssertTrue(reviewer.calls.isEmpty, "the code will change before it is worth a review")
        XCTAssertEqual(runner.run(id)?.executions["l[1]/r"]?.verdict, .changesRequested)
        XCTAssertEqual(store.output(run: id, key: "l[1]/r"), "Check tests failed.\n\nThe changes were not reviewed in this pass.")
        host.complete(s, "STATUS: done")
        try await waitFor("the end") { runner.run(id)?.status == .completed }
        XCTAssertEqual(reviewer.calls.count, 1)
    }

    func testTheLastPassIsReviewedWhateverTheChecksSay() async throws {
        let (runner, host, _, reviewer, commands, _) = makeRunner()
        commands.enqueue(CommandResult(exitCode: 1, output: "1 failed", timedOut: false))
        let id = try await runner.launch(request(recipe(loop([
            step("impl"), .command(CommandNode(id: "tests", run: "t")), .review(ReviewNode(id: "r", role: "reviewer", checks: ["tests"])),
        ], max: 1))))
        await settle()
        host.complete(try sid(host, "impl"), "STATUS: done")
        try await waitFor("the cap") { runner.run(id)?.status == .needsUser(.loopCap) }
        XCTAssertEqual(reviewer.calls.count, 1)
    }

    func testFindingsThatDoNotBlockAreTheCodersCall() {
        let node = ReviewNode(id: "r", role: "reviewer")
        let blocks: (ReviewFinding) -> Bool = { WorkflowRunner.isBlocking($0, node) }
        let both = WorkflowRunner.reviewOutput([finding(.low, "Naming"), finding(.high, "Leak")], blocks: blocks)
        XCTAssertTrue(both.hasPrefix("Must fix:\n\na.swift:1 [high] Leak"), both)
        XCTAssertTrue(both.contains("Optional (fix one only when it is right, small and safe"), both)
        XCTAssertLessThan(try XCTUnwrap(both.range(of: "Leak")?.lowerBound), try XCTUnwrap(both.range(of: "Naming")?.lowerBound))
        XCTAssertEqual(WorkflowRunner.reviewOutput([finding(.high, "Leak")], blocks: blocks),
                       WorkflowRunner.reviewOutput([finding(.high, "Leak")]), "no headings when all of them block")
        XCTAssertEqual(WorkflowRunner.reviewOutput([], blocks: blocks), "")
    }

    // MARK: Passes without progress

    func testAPassThatChangesNothingAsksTheUser() async throws {
        let (runner, host, git, _, _, _) = makeRunner()
        git.tree = "A"
        let id = try await runner.launch(request(recipe(loop([step("impl"), step("r", role: "reviewer")], max: 5))))
        await settle()
        for _ in 0..<2 {
            host.complete(try sid(host, "impl"), "STATUS: done"); await settle()
            host.complete(try sid(host, "r"), "VERDICT: CHANGES_REQUESTED"); await settle()
        }
        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .needsUser(.loopCap))
        XCTAssertEqual(run.executions["l"]?.pass, 2)
        XCTAssertTrue(run.events.contains { $0.text == "l changed nothing in pass 2" })
        guard case .loop(let node)? = run.recipe.node("l") else { return XCTFail("no loop") }
        XCTAssertEqual(CapDetailView.capText(node, execution: run.executions["l"]),
                       "l changed nothing in pass 2 and is still without approval")

        runner.runAnotherPass(id, key: "l"); await settle()
        XCTAssertEqual(runner.run(id)?.executions["l"]?.pass, 3)
        XCTAssertNil(runner.run(id)?.executions["l"]?.changedNothing)
        git.tree = "B"
        host.complete(try sid(host, "impl"), "STATUS: done"); await settle()
        host.complete(try sid(host, "r"), "VERDICT: APPROVED"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
    }

    func testPassesThatChangeSomethingGoOn() async throws {
        let (runner, host, git, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(loop([step("impl"), step("r", role: "reviewer")], max: 3))))
        await settle()
        for n in 1...3 {
            git.tree = "tree \(n)"
            host.complete(try sid(host, "impl"), "STATUS: done"); await settle()
            host.complete(try sid(host, "r"), "VERDICT: CHANGES_REQUESTED"); await settle()
        }
        XCTAssertTrue(runner.run(id)?.events.contains { $0.text == "l reached its cap of 3 passes" } == true)
    }

    func testACommandLoopIsNotTakenForOneWithoutProgress() async throws {
        let (runner, _, git, _, commands, _) = makeRunner()
        git.tree = "A"
        for _ in 0..<3 { commands.enqueue(CommandResult(exitCode: 1, output: "not up yet", timedOut: false)) }
        let id = try await runner.launch(request(recipe(loop([.command(CommandNode(id: "wait", run: "curl"))], max: 3,
                                                             until: .verdict(.passed, of: "wait")))))
        try await waitFor("the cap") { runner.run(id)?.status == .needsUser(.loopCap) }
        XCTAssertEqual(commands.calls.count, 3)
    }

    // MARK: Retry

    func testRetryGoesOnInTheSessionThenStartsAfresh() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("impl"))))
        await settle()
        let s = try sid(host, "impl")
        host.worked = [s]
        host.errors[s] = "Internal error"
        host.set(s, .failed); await settle()
        XCTAssertEqual(runner.run(id)?.status, .failed("impl: Internal error"))

        runner.retry(id, key: "impl"); await settle()
        XCTAssertEqual(host.starts.count, 1, "the agent knows what it did so far")
        XCTAssertEqual(host.sends.map(\.prompt), [StepText.goOn(.failed("Internal error"))])
        XCTAssertEqual(runner.run(id)?.executions["impl"]?.state, .running)
        XCTAssertNil(runner.run(id)?.executions["impl"]?.error)
        host.set(s, .failed); await settle()

        runner.retry(id, key: "impl"); await settle()
        XCTAssertEqual(host.starts.count, 2, "a session that fails twice is left")
        host.complete(try sid(host, "impl"), "STATUS: done"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
    }

    func testRetryStartsAfreshWhenTheAgentNeverBegan() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("impl"))))
        await settle()
        host.set(try sid(host, "impl"), .failed); await settle()
        runner.retry(id, key: "impl"); await settle()
        XCTAssertEqual(host.starts.count, 2)
        XCTAssertTrue(host.sends.isEmpty)
    }

    func testRetryKeepsTheAnswers() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(.step(StepNode(id: "plan", role: "planner", prompt: "p", allowQuestions: true)))))
        await settle()
        let s = try sid(host, "plan")
        host.complete(s, "## Questions\n1. Which DB? — Guess: Postgres"); await settle()
        runner.answerQuestions(id, key: "plan", answers: ["MySQL"]); await settle()
        host.set(s, .failed); await settle()
        runner.retry(id, key: "plan"); await settle()
        XCTAssertEqual(host.starts.count, 2)
        XCTAssertTrue(host.starts[1].prompt.contains("1. Which DB? — MySQL"), host.starts[1].prompt)
        XCTAssertEqual(runner.run(id)?.status, .running, "the user is not asked again")
    }

    func testRetryOfALoopThatFailedAtItsCapRunsAnotherPass() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(loop([step("r", role: "reviewer")], max: 1, onMax: .abort))))
        await settle()
        host.complete(try sid(host, "r"), "VERDICT: CHANGES_REQUESTED"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .failed("l reached its cap of 1 passes"))
        runner.retry(id, key: "l"); await settle()
        XCTAssertEqual(host.starts.count, 2)
        host.complete(try sid(host, "r"), "VERDICT: APPROVED"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
    }

    // MARK: Gates

    func testEditsByHandAtAGateReachTheStep() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(
            step("plan", role: "planner", artifacts: ["spec": "{{run.dir}}/spec.md"]),
            .approval(ApprovalNode(id: "gate", artifacts: ["spec"], reviseStep: "plan")))))
        await settle()
        let s = try sid(host, "plan")
        host.complete(s, "# Spec"); await settle()
        runner.requestChanges(id, key: "gate", feedback: "Shorter"); await settle()
        XCTAssertEqual(host.sends.last?.prompt, "Revise spec based on this feedback:\n\nShorter", "nothing was edited")
        host.complete(s, "# Spec 2"); await settle()

        let path = ".moka/specs/my-run/spec.md"
        let url = URL(fileURLWithPath: try XCTUnwrap(runner.run(id)?.worktree)).appendingPathComponent(path)
        try "# Spec 2, mine".write(to: url, atomically: true, encoding: .utf8)
        runner.requestChanges(id, key: "gate", feedback: "Longer"); await settle()
        XCTAssertEqual(host.sends.last?.prompt, StepText.revise(artifacts: ["spec"], feedback: "Longer", edited: [path]))
        XCTAssertTrue(host.sends.last?.prompt.contains("The user edited \(path) by hand") == true)
    }

    // MARK: Agent processes

    func testAgentsAreLetGoOfWhenTheirWorkIsDone() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let coder = WorkflowNode.step(StepNode(id: "impl", role: "coder", prompt: "do", continueSession: true))
        let id = try await runner.launch(request(recipe(loop([coder, step("r", role: "reviewer")]))))
        await settle()
        let c = try sid(host, "impl")
        host.complete(c, "STATUS: done"); await settle()
        XCTAssertTrue(host.released.isEmpty, "the coder's session goes on in the next pass")
        let r = try sid(host, "r")
        host.complete(r, "VERDICT: APPROVED"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
        XCTAssertEqual(host.released.first, [r])
        XCTAssertEqual(Set(host.released.last ?? []), [c, r], "a run that stands still keeps none")
    }

    func testARunSaysThatAStepWaitsForAUsageLimit() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("impl"))))
        await settle()
        let s = try sid(host, "impl")
        host.waits[s] = Date(timeIntervalSince1970: 1_700_003_600)
        host.set(s, .starting); await settle()
        host.set(s, .starting); await settle()
        XCTAssertEqual(runner.run(id)?.status, .running)
        XCTAssertEqual(runner.run(id)?.events.filter { $0.text.contains("impl reached the agent's usage limit · goes on by itself at") }.count, 1)
        host.waits = [:]
        host.set(s, .working)
        host.complete(s, "STATUS: done"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
    }

    // MARK: Commands

    func testACommandNodeHandsOnItsLastLinesAndKeepsTheRest() async throws {
        let (runner, _, _, _, commands, store) = makeRunner()
        let long = (1...300).map(String.init).joined(separator: "\n")
        commands.enqueue(CommandResult(exitCode: 1, output: long, timedOut: false))
        let id = try await runner.launch(request(recipe(.command(CommandNode(id: "c", run: "make")))))
        try await waitFor("the end") { runner.run(id)?.status == .completed }
        XCTAssertEqual(store.output(run: id, key: "c"), (101...300).map(String.init).joined(separator: "\n"))
        XCTAssertEqual(store.fullOutput(run: id, key: "c"), long)
    }

    func testALogOfMegabytesIsShownFromItsEnd() {
        let line = String(repeating: "x", count: 99) + "\n"
        let shown = CommandDetailView.shown(String(repeating: line, count: 10_000) + "the end")
        XCTAssertLessThan(shown.utf8.count, 401_000)
        XCTAssertTrue(shown.hasPrefix("… the first 600 KB are left out\nx"))
        XCTAssertTrue(shown.hasSuffix("the end"))
        XCTAssertEqual(CommandDetailView.shown("short"), "short")
    }
}
