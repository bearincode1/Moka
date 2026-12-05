import XCTest
import IDEmAgents
@testable import IDEmWorkflows

@MainActor
final class RunnerCoreTests: XCTestCase {
    func testLaunchCreatesWorkspaceAndRunsStepsInOrder() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("a", prompt: "first {{task}}"), step("b", prompt: "then {{previous.output}}")), inputs: ["task": "T"]))
        await settle()
        XCTAssertEqual(host.workspaces.count, 1)
        XCTAssertEqual(host.starts.map(\.title), ["My run · a"])
        XCTAssertTrue(host.starts[0].prompt.contains("first T"))
        XCTAssertEqual(host.starts[0].worktree, host.workspaces[0].worktree)
        host.complete(host.starts[0].id, "A-out"); await settle()
        XCTAssertTrue(host.starts[1].prompt.contains("<<<output of a\nA-out\n>>>"))
        host.complete(host.starts[1].id, "B-out"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
        XCTAssertEqual(runner.output(id, key: "b"), "B-out")
    }

    func testLaunchRecordsWorkspaceAndEvents() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("a"))))
        await settle()
        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.baseCommit, "base123")
        XCTAssertEqual(run.branch, "wf/my-run")
        XCTAssertEqual(run.worktree, host.workspaces[0].worktree)
        XCTAssertEqual(run.anchorSession, host.workspaces[0].anchorSession)
        XCTAssertEqual(run.slug, "my-run")
        XCTAssertEqual(run.executions["a"]?.state, .running)
        XCTAssertEqual(run.executions["a"]?.sessionID, host.starts[0].id)
        XCTAssertEqual(runner.prompt(id, key: "a"), host.starts[0].prompt)
        host.complete(host.starts[0].id, "ok"); await settle()
        XCTAssertEqual(runner.run(id)?.events.map(\.text), ["● a started · p", "└ a done · no verdict", "✓ Run completed"])
        XCTAssertEqual(runner.run(id)?.latest, ["a": "a"])
    }

    func testNestedSequenceKeysAndPreviousSibling() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let seq = WorkflowNode.sequence(SequenceNode(id: "s", steps: [step("x", prompt: "[{{previous.output}}]")]))
        let id = try await runner.launch(request(recipe(step("a"), seq)))
        await settle(); host.complete(host.starts[0].id, "A"); await settle()
        XCTAssertTrue(host.starts[1].prompt.contains("[]"), "the first step of a container has no previous sibling")
        host.complete(host.starts[1].id, "X"); await settle()
        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.executions["s/x"]?.state, .done)
        XCTAssertEqual(run.executions["s"]?.state, .done)
        XCTAssertEqual(run.latest["x"], "s/x")
        XCTAssertEqual(runner.output(id, key: "s/x"), "X")
        XCTAssertEqual(run.status, .completed)
    }

    func testReadOnlyStepWritesItsArtifact() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("req", role: "spec-writer", artifacts: ["requirements": "{{run.dir}}/requirements.md"]))))
        await settle()
        XCTAssertTrue(host.starts[0].readOnly)
        host.complete(host.starts[0].id, "# Requirements\nAC-1"); await settle()
        let run = runner.run(id)!
        XCTAssertEqual(run.artifacts["requirements"], ".idem/specs/my-run/requirements.md")
        XCTAssertEqual(try String(contentsOfFile: run.worktree! + "/.idem/specs/my-run/requirements.md"), "# Requirements\nAC-1")
    }

    func testWriteStepMissingArtifactFails() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("d", role: "designer", artifacts: ["design": "{{run.dir}}/design.md"]))))
        await settle(); host.complete(host.starts[0].id, "done"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .failed("d: d did not produce design"))
        XCTAssertEqual(runner.run(id)?.executions["d"]?.state, .failed)
    }

    func testWriteStepWithItsArtifactSucceeds() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("d", role: "designer", artifacts: ["design": "{{run.dir}}/design.md"]))))
        await settle()
        XCTAssertFalse(host.starts[0].readOnly)
        XCTAssertTrue(host.starts[0].prompt.contains("Write design to .idem/specs/my-run/design.md."))
        let dir = host.workspaces[0].worktree + "/.idem/specs/my-run"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try "D".write(toFile: dir + "/design.md", atomically: true, encoding: .utf8)
        host.complete(host.starts[0].id, "done"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
    }

    func testSessionWaitingMarksNeedsUserThenContinues() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("a"))))
        await settle(); host.set(host.starts[0].id, .needsApproval); await settle()
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.sessionWaiting))
        XCTAssertEqual(runner.run(id)?.executions["a"]?.state, .needsUser)
        host.set(host.starts[0].id, .working); await settle()
        XCTAssertEqual(runner.run(id)?.status, .running)
        XCTAssertEqual(runner.run(id)?.executions["a"]?.state, .running)
        host.complete(host.starts[0].id, "ok"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
    }

    func testSessionFailureFailsRun() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("a"), step("b"))))
        await settle()
        host.errors[host.starts[0].id] = "agent exited"
        host.set(host.starts[0].id, .failed); await settle()
        XCTAssertEqual(runner.run(id)?.status, .failed("a: agent exited"))
        XCTAssertEqual(runner.run(id)?.executions["a"]?.state, .failed)
        XCTAssertEqual(runner.run(id)?.executions["a"]?.error, "agent exited")
        XCTAssertEqual(host.starts.count, 1)
    }

    func testSessionFailedBeforeSeenActiveFailsRun() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        host.startStatus = .failed
        host.startError = "spawn failed"
        let id = try await runner.launch(request(recipe(step("a"))))
        await settle()
        XCTAssertEqual(runner.run(id)?.status, .failed("a: spawn failed"))
    }

    func testSessionIdleBeforeSeenActiveCompletesStep() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        host.startStatus = .idle
        host.startReply = "quick"
        let id = try await runner.launch(request(recipe(step("a"))))
        await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
        XCTAssertEqual(runner.output(id, key: "a"), "quick")
    }

    func testDeletedSessionFailsRun() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("a"))))
        await settle(); host.delete(host.starts[0].id); await settle()
        XCTAssertEqual(runner.run(id)?.status, .failed("a: session was deleted"))
    }

    func testTemplateErrorFailsStep() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("a", prompt: "{{missing}}"))))
        await settle()
        XCTAssertTrue(host.starts.isEmpty)
        guard case .failed(let message)? = runner.run(id)?.status else { return XCTFail("run should fail") }
        XCTAssertTrue(message.hasPrefix("a: "), message)
        XCTAssertEqual(runner.run(id)?.executions["a"]?.state, .failed)
    }

    func testMissingAgentFailsStep() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        var r = request(recipe(step("a")))
        r.agents = [:]
        let id = try await runner.launch(r)
        await settle()
        XCTAssertTrue(host.starts.isEmpty)
        XCTAssertEqual(runner.run(id)?.status, .failed("a: No agent resolved for role coder"))
    }

    func testStepAgentOverridesRoleAgent() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        var r = request(recipe(step("a"), step("b")))
        r.agents["step:b"] = ResolvedAgent(profileID: "codex", model: "gpt", warning: nil)
        _ = try await runner.launch(r)
        await settle(); host.complete(host.starts[0].id, "A"); await settle()
        XCTAssertEqual(host.starts.map(\.agent), [ResolvedAgent(profileID: "p", model: nil, warning: nil),
                                                  ResolvedAgent(profileID: "codex", model: "gpt", warning: nil)])
    }

    func testUnsupportedNodeFailsRun() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(.command(CommandNode(id: "c", run: "true")))))
        await settle()
        XCTAssertTrue(host.starts.isEmpty)
        guard case .failed(let message)? = runner.run(id)?.status else { return XCTFail("run should fail") }
        XCTAssertTrue(message.contains("command"), message)
    }

    func testVerdictIsRecorded() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("a"))))
        await settle(); host.complete(host.starts[0].id, "Looks good.\nVERDICT: APPROVED"); await settle()
        XCTAssertEqual(runner.run(id)?.executions["a"]?.verdict, .approved)
        XCTAssertEqual(runner.run(id)?.events.map(\.text).contains("└ a done · approved"), true)
    }

    func testEveryTransitionIsPersisted() async throws {
        let (runner, host, _, _, _, store) = makeRunner()
        let id = try await runner.launch(request(recipe(step("a"), step("b"))))
        await settle()
        XCTAssertEqual(store.loadAll(), runner.runs)
        host.set(host.starts[0].id, .needsInput); await settle()
        XCTAssertEqual(store.loadAll(), runner.runs)
        host.complete(host.starts[0].id, "A"); await settle()
        XCTAssertEqual(store.loadAll(), runner.runs)
        host.complete(host.starts[1].id, "B"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
        XCTAssertEqual(store.loadAll(), runner.runs)
    }

    func testConcurrentRunsGetDistinctSlugs() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let a = try await runner.launch(request(recipe(step("a"))))
        let b = try await runner.launch(request(recipe(step("a"))))
        await settle()
        XCTAssertEqual(runner.run(a)?.slug, "my-run")
        XCTAssertEqual(runner.run(b)?.slug, "my-run-2")
        XCTAssertEqual(host.workspaces.count, 2)
        XCTAssertEqual(host.starts.count, 2)
    }

    func testObserversAreNotifiedUntilRemoved() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        var seen: [UUID] = []
        let token = runner.addObserver { seen.append($0) }
        let id = try await runner.launch(request(recipe(step("a"))))
        await settle()
        XCTAssertTrue(seen.contains(id))
        runner.removeObserver(token)
        seen = []
        host.complete(host.starts[0].id, "ok"); await settle()
        XCTAssertEqual(seen, [])
    }
}
