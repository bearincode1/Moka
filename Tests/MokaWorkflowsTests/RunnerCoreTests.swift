import XCTest
import MokaAgents
@testable import MokaWorkflows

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

    func testLaunchCapturesTheProjectValues() async throws {
        let (runner, host, _, _, _, store) = makeRunner()
        var command = "swift test"
        runner.projectValues = { ["testCommand": command] }
        let id = try await runner.launch(request(recipe(step("a", prompt: "Test command: {{project.testCommand}}"))))
        await settle()
        command = "make test" // a later change of the setting does not reach the run
        XCTAssertEqual(runner.run(id)?.project, ["testCommand": "swift test"])
        XCTAssertTrue(host.starts[0].prompt.contains("Test command: swift test"), host.starts[0].prompt)
        XCTAssertEqual(store.loadAll().first?.project, ["testCommand": "swift test"], "saved with the run")
    }

    func testARunWithoutCapturedProjectValuesReadsThemAsEmpty() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("a", prompt: "[{{project.testCommand}}]"))))
        await settle()
        XCTAssertEqual(runner.run(id)?.project, [:])
        XCTAssertTrue(host.starts[0].prompt.contains("[]"))
        var run = try XCTUnwrap(runner.run(id))
        run.project = nil
        let json = try JSONEncoder().encode(run)
        XCTAssertNil(try JSONDecoder().decode(WorkflowRun.self, from: json).project, "an older run decodes without it")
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
        XCTAssertEqual(runner.run(id)?.events.map(\.text), ["● a started · p", "└ a done · no verdict", "✓ Run completed · Finish… to open the PR or merge"])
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
        XCTAssertEqual(run.artifacts["requirements"], ".moka/specs/my-run/requirements.md")
        XCTAssertEqual(try String(contentsOfFile: run.worktree! + "/.moka/specs/my-run/requirements.md"), "# Requirements\nAC-1")
    }

    func testArtifactPathFromAnInputMayNotLeaveTheRunFolderOrWorktree() async throws {
        // A read-only step's artifact must stay in the run's folder, a write step's in the worktree.
        let cases: [(role: String, template: String, name: String, message: String)] = [
            ("spec-writer", "{{run.dir}}/{{name}}.md", "../../escape",
             "Artifact \"x\" (.moka/specs/my-run/../../escape.md) is outside the run's folder"),
            ("coder", "{{name}}", "../../../escape.md", "Artifact \"x\" (../../../escape.md) is outside the worktree"),
            ("coder", "{{name}}", "/tmp/escape.md", "Artifact \"x\" (/tmp/escape.md) is outside the worktree"),
        ]
        for c in cases {
            let (runner, host, _, _, _, _) = makeRunner()
            let id = try await runner.launch(request(recipe(step("s", role: c.role, artifacts: ["x": c.template])),
                                                     inputs: ["name": c.name]))
            await settle()
            XCTAssertTrue(host.starts.isEmpty, "\(c.name): the step never starts")
            XCTAssertEqual(runner.run(id)?.executions["s"]?.state, .failed, c.name)
            XCTAssertEqual(runner.run(id)?.executions["s"]?.error, c.message)
            XCTAssertEqual(runner.run(id)?.status, .failed("s: \(c.message)"))
            XCTAssertNil(runner.run(id)?.artifacts["x"], "nothing is recorded")
        }
        let escaped = FileManager.default.temporaryDirectory.appendingPathComponent("escape.md")
        XCTAssertFalse(FileManager.default.fileExists(atPath: escaped.path), "nothing is written")
    }

    func testArtifactPathInsideTheRunFolderMayUseDotDot() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("s", role: "spec-writer", artifacts: ["x": "{{run.dir}}/{{name}}.md"])),
                                                 inputs: ["name": "drafts/../final"]))
        await settle()
        host.complete(host.starts[0].id, "# Final"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
        XCTAssertEqual(try String(contentsOfFile: runner.run(id)!.worktree! + "/.moka/specs/my-run/final.md", encoding: .utf8),
                       "# Final")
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
        XCTAssertTrue(host.starts[0].prompt.contains("Write design to .moka/specs/my-run/design.md."))
        let dir = host.workspaces[0].worktree + "/.moka/specs/my-run"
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

// MARK: - Roles snapshot

@MainActor
final class RunnerRoleSnapshotTests: XCTestCase {
    private var library: [String: WorkflowRole] = [:]

    private func role(_ id: String, _ access: RoleAccess, _ instructions: String) -> WorkflowRole {
        WorkflowRole(id: id, name: id, description: "", access: access, instructions: instructions)
    }

    private func makeRunner(store: WorkflowStore, host: FakeSessionHost) -> WorkflowRunner {
        makeRunner(store: store, host: host, roles: { [unowned self] id in self.library[id] })
    }

    private func tempRoot() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wfroles-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testEditingOrDeletingARoleAfterLaunchDoesNotChangeTheRun() async throws {
        let root = tempRoot()
        library = ["first": role("first", .write, "FIRST ROLE"), "auditor": role("auditor", .readOnly, "OLD AUDITOR")]
        let host = FakeSessionHost(workspaceRoot: root.appendingPathComponent("ws"))
        let runner = makeRunner(store: WorkflowStore(directory: root.appendingPathComponent("store")), host: host)
        let id = try await runner.launch(request(recipe(step("one", role: "first"), step("two", role: "auditor"),
                                                        step("three", role: "first"))))
        XCTAssertEqual(runner.run(id)?.roles?["auditor"], role("auditor", .readOnly, "OLD AUDITOR"),
                       "the launch snapshots every role the recipe uses")
        XCTAssertEqual(Set(runner.run(id)?.roles?.keys.map { $0 } ?? []), ["first", "auditor"])

        // The user edits one role and deletes the other while the run is under way.
        library["auditor"] = role("auditor", .write, "NEW AUDITOR")
        library["first"] = nil
        await settle()
        host.complete(host.starts[0].id, "one"); await settle()
        XCTAssertEqual(host.starts.count, 2)
        XCTAssertTrue(host.starts[1].prompt.contains("OLD AUDITOR"), host.starts[1].prompt)
        XCTAssertFalse(host.starts[1].prompt.contains("NEW AUDITOR"))
        XCTAssertTrue(host.starts[1].readOnly, "the access is the launch's")
        host.complete(host.starts[1].id, "two"); await settle()
        XCTAssertEqual(host.starts.count, 3)
        XCTAssertTrue(host.starts[2].prompt.contains("FIRST ROLE"), "a deleted role still runs as it was")
        host.complete(host.starts[2].id, "three"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
        XCTAssertEqual(runner.latestWriteSession(id), host.starts[2].id, "the write session follows the launch's roles")
    }

    func testRunSavedWithoutRolesReadsTheLibrary() async throws {
        let root = tempRoot()
        let store = WorkflowStore(directory: root.appendingPathComponent("store"))
        let worktree = root.appendingPathComponent("wt")
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        let old = WorkflowRun(title: "Old", slug: "old", recipe: recipe(step("a", role: "auditor")), recipeText: "",
                              recipeScope: .project, inputs: [:],
                              agents: ["auditor": ResolvedAgent(profileID: "p", model: nil, warning: nil)],
                              baseCommit: "b", branch: "wf/old", worktree: worktree.path, anchorSession: UUID(),
                              createdAt: t, updatedAt: t, status: .paused(nil))
        XCTAssertNil(old.roles)
        try store.save(old)
        library = ["auditor": role("auditor", .readOnly, "LIBRARY AUDITOR")]
        let host = FakeSessionHost(workspaceRoot: root.appendingPathComponent("ws"))
        let runner = makeRunner(store: store, host: host)
        runner.resume(old.id); await settle()
        XCTAssertEqual(host.starts.count, 1)
        XCTAssertTrue(host.starts[0].prompt.contains("LIBRARY AUDITOR"))
        XCTAssertTrue(host.starts[0].readOnly)
        host.complete(host.starts[0].id, "done"); await settle()
        XCTAssertEqual(runner.run(old.id)?.status, .completed)
    }
}
