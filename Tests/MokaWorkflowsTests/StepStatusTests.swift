import XCTest
import MokaAgents
@testable import MokaWorkflows

/// A step whose final message starts `STATUS: blocked` fails the run with its reason.
@MainActor
final class StepStatusTests: XCTestCase {
    private func session(_ host: FakeSessionHost, _ title: String) throws -> UUID {
        try XCTUnwrap(host.starts.last { $0.title == "My run · \(title)" }?.id, "no session for \(title)")
    }

    func testBlockedStepFailsTheRunAndKeepsItsReply() async throws {
        let (runner, host, _, _, _, store) = makeRunner()
        let id = try await runner.launch(request(recipe(step("impl"), step("after"))))
        await settle()
        host.complete(try session(host, "impl"), "STATUS: blocked — no access to the database\nVERDICT: APPROVED")
        await settle()

        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .failed("impl: impl is blocked: no access to the database"))
        XCTAssertEqual(run.executions["impl"]?.state, .failed)
        XCTAssertEqual(run.executions["impl"]?.error, "impl is blocked: no access to the database")
        XCTAssertNil(run.executions["impl"]?.verdict, "a blocked step's verdict is ignored")
        XCTAssertEqual(run.executions["impl"]?.hasOutput, true)
        XCTAssertEqual(store.output(run: id, key: "impl"), "STATUS: blocked — no access to the database\nVERDICT: APPROVED")
        XCTAssertEqual(host.starts.count, 1, "the next step does not start")
    }

    func testTrailingMessageDoesNotHideTheStepsVerdict() async throws {
        let (runner, host, _, _, _, store) = makeRunner()
        let id = try await runner.launch(request(recipe(step("check"), step("after"))))
        await settle()
        let report = "STATUS: done\nCHANGED: none\n- `composer test` — FAIL\n\nVERDICT: FAILED"
        host.complete(try session(host, "check"), replies: [report, "Acknowledged."]); await settle()

        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.executions["check"]?.verdict, .failed)
        XCTAssertEqual(store.output(run: id, key: "check"), report, "the report is the step's result, not the aside after it")
    }

    func testBlockedWithoutReason() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("impl"))))
        await settle()
        host.complete(try session(host, "impl"), "status: blocked"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .failed("impl: impl is blocked"))
    }

    func testDoneAndMissingStatusCompleteAsBefore() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("a"), step("b"))))
        await settle()
        host.complete(try session(host, "a"), "STATUS: done\nCHANGED: none\nPROBLEMS: none"); await settle()
        host.complete(try session(host, "b"), "Did it."); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
    }

    func testBlockedDocumentStepWritesNoDocument() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(
            step("plan", role: "planner", artifacts: ["spec": "{{run.dir}}/spec.md"]))))
        await settle()
        host.complete(try session(host, "plan"), "STATUS: blocked — the task names no file"); await settle()
        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .failed("plan: plan is blocked: the task names no file"))
        let path = try XCTUnwrap(run.worktree) + "/.moka/specs/my-run/spec.md"
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "no document is written")
    }

    func testBlockedBranchFailsTheParallel() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(
            .parallel(ParallelNode(id: "p", branches: [step("a", role: "reviewer"), step("b", role: "reviewer")])))))
        await settle()
        host.complete(try session(host, "a"), "STATUS: blocked — cannot read the diff"); await settle()
        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.executions["p"]?.error, "a: a is blocked: cannot read the diff")
        XCTAssertEqual(run.status, .failed("p: a: a is blocked: cannot read the diff"))
    }

    func testResumeRunsABlockedStepAgain() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("impl"))))
        await settle()
        host.complete(try session(host, "impl"), "STATUS: blocked — flaky network"); await settle()
        runner.resume(id); await settle()
        XCTAssertEqual(host.starts.count, 2)
        host.complete(try session(host, "impl"), "STATUS: done"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
        XCTAssertEqual(runner.run(id)?.executions["impl"]?.error, nil)
    }

    func testQuestionsReplyStillWins() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(.step(StepNode(id: "plan", role: "planner", prompt: "p",
                                                                         allowQuestions: true)))))
        await settle()
        host.complete(try session(host, "plan"), "## Questions\n1. Which DB? — Guess: Postgres"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.questions))
    }

    func testBlockedReviseTurnFailsTheGateAndKeepsTheDocument() async throws {
        let (runner, host, _, _, _, store) = makeRunner()
        let id = try await runner.launch(request(recipe(
            step("requirements", role: "spec-writer", artifacts: ["requirements": "{{run.dir}}/requirements.md"]),
            .approval(ApprovalNode(id: "gate", artifacts: ["requirements"], reviseStep: "requirements")))))
        await settle()
        let sid = try session(host, "requirements")
        host.complete(sid, "# Req v1"); await settle()
        runner.requestChanges(id, key: "gate", feedback: "Add Excel")
        await settle()
        host.complete(sid, "STATUS: blocked — Excel is not in the codebase"); await settle()

        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.executions["gate"]?.state, .failed)
        XCTAssertEqual(run.executions["gate"]?.error, "requirements is blocked: Excel is not in the codebase")
        let path = try XCTUnwrap(run.worktree) + "/.moka/specs/my-run/requirements.md"
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "# Req v1", "the document is not replaced")
        XCTAssertEqual(store.output(run: id, key: "requirements"), "# Req v1")
    }
}
