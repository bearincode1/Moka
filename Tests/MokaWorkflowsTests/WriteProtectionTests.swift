import XCTest
import MokaAgents
@testable import MokaWorkflows

@MainActor
final class WriteProtectionTests: XCTestCase {
    /// The host's `setWritable` calls, as `<path> <writable>` with the worktree shown as `wt`.
    private func calls(_ git: FakeGit, worktree: String) -> [String] {
        git.setWritableCalls.map { "\($0.path.replacingOccurrences(of: worktree, with: "wt")) \($0.writable)" }
    }

    private func worktree(_ runner: WorkflowRunner, _ id: UUID) throws -> String {
        try XCTUnwrap(runner.run(id)?.worktree)
    }

    func testReadOnlyStepRunsInUnwritableWorktree() async throws {
        let (runner, host, git, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(
            step("spec", role: "spec-writer", artifacts: ["spec": "{{run.dir}}/spec.md"]))))
        let wt = try worktree(runner, id)
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: wt + "/.idem/specs/my-run", isDirectory: &isDir) && isDir.boolValue,
                      "the run's folder is created at launch, while the worktree is writable")
        await settle()
        XCTAssertEqual(host.starts.count, 1)
        XCTAssertEqual(calls(git, worktree: wt), ["wt false"], "the worktree is unwritable before the session starts")

        host.complete(host.starts[0].id, "# Spec"); await settle()
        XCTAssertEqual(calls(git, worktree: wt), ["wt false", "wt/.idem/specs/my-run true", "wt/.idem/specs/my-run false",
                                                  "wt true"], "the completed run gives write access back")
        XCTAssertEqual(try String(contentsOfFile: wt + "/.idem/specs/my-run/spec.md", encoding: .utf8), "# Spec")
        XCTAssertEqual(runner.run(id)?.status, .completed)
    }

    func testWriteStepMakesWritableAgain() async throws {
        let (runner, host, git, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("plan", role: "planner"), step("code", role: "coder"))))
        let wt = try worktree(runner, id)
        await settle()
        host.holdStarts = true
        host.complete(host.starts[0].id, "plan"); await settle()
        XCTAssertEqual(host.pendingStarts.count, 1, "code's session is starting")
        XCTAssertEqual(host.starts.last?.title, "My run · code")
        XCTAssertEqual(calls(git, worktree: wt), ["wt false", "wt true"], "writable before the write step starts")
        host.releaseStart(); await settle()
        host.complete(host.starts[1].id, "done"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
    }

    func testNoRedundantCalls() async throws {
        let (runner, host, git, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("plan", role: "planner"), step("plan-2", role: "planner"))))
        let wt = try worktree(runner, id)
        await settle(); host.complete(host.starts[0].id, "one"); await settle()
        host.complete(host.starts[1].id, "two"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
        XCTAssertEqual(calls(git, worktree: wt), ["wt false", "wt true"],
                       "one call for both read-only steps, then the completion's restore")
    }

    func testLaunchStartsWritable() async throws {
        let (runner, host, git, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("code", role: "coder"))))
        await settle()
        XCTAssertEqual(host.starts.count, 1)
        XCTAssertTrue(git.setWritableCalls.isEmpty, "a new worktree is writable already")
        host.complete(host.starts[0].id, "done"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
    }

    func testStopRestoresWritable() async throws {
        let (runner, _, git, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("plan", role: "planner"))))
        let wt = try worktree(runner, id)
        await settle()
        runner.stop(id); await settle()
        XCTAssertEqual(calls(git, worktree: wt), ["wt false", "wt true"])
    }

    func testFinishRestoresWritableAndSuspendDoesNot() async throws {
        let (runner, host, git, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("plan", role: "planner"), step("plan-2", role: "planner"))))
        let wt = try worktree(runner, id)
        await settle()
        runner.suspend(); await settle()
        XCTAssertEqual(calls(git, worktree: wt), ["wt false"], "read-only sessions may still be working")
        runner.resume(id); await settle()
        host.complete(host.starts[0].id, "one"); await settle()
        runner.markFinished(id, outcome: "Discarded"); await settle()
        XCTAssertEqual(calls(git, worktree: wt), ["wt false", "wt true"])
    }

    func testStopRestoresEvenWhenTheHostFails() async throws {
        let (runner, _, git, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("plan", role: "planner"))))
        await settle()
        git.setWritableFailure = "chmod failed"
        runner.stop(id); await settle()
        XCTAssertEqual(runner.run(id)?.status, .stopped, "a failed restore does not fail the stop")
        XCTAssertEqual(git.setWritableCalls.last?.writable, true)
    }

    func testRelaunchRestoresWritableForStoppedRun() async throws {
        let (runner, host, git, _, _, store) = makeRunner()
        let stopped = try await runner.launch(request(recipe(step("plan", role: "planner")), title: "Stopped"))
        await settle()
        git.setWritableFailure = "chmod failed"
        runner.stop(stopped); await settle()
        git.setWritableFailure = nil
        XCTAssertEqual(runner.run(stopped)?.worktreeProtected, true, "the stop's restore failed")
        let running = try await runner.launch(request(recipe(step("code", role: "coder")), title: "Running"))
        await settle()
        let stoppedWT = try worktree(runner, stopped)
        let runningWT = try worktree(runner, running)
        XCTAssertEqual(runner.run(stopped)?.status, .stopped)
        XCTAssertEqual(runner.run(running)?.status, .running)

        // A new runner (the app relaunched) over the saved runs, with a fresh host.
        let git2 = FakeGit()
        let relaunched = makeRunner(store: store, host: host, git: git2)
        await settle()
        XCTAssertEqual(git2.setWritableCalls.map(\.path), [stoppedWT],
                       "only the run that was not active and is marked protected is restored")
        XCTAssertEqual(git2.setWritableCalls.map(\.writable), [true])

        // The interrupted run's state is unknown: its first ensure asks the host even for the launch-time value.
        relaunched.resume(running); await settle()
        XCTAssertEqual(git2.setWritableCalls.map(\.path), [stoppedWT, runningWT])
        XCTAssertEqual(git2.setWritableCalls.map(\.writable), [true, true])
    }

    func testRelaunchLeavesASuspendedRunAsItIs() async throws {
        let (runner, host, _, _, _, store) = makeRunner()
        let id = try await runner.launch(request(recipe(step("plan", role: "planner"))))
        await settle()
        let wt = try worktree(runner, id)
        let sid = host.starts[0].id
        runner.suspend(); await settle()

        // The plugin is turned off and on: a new runner over the same sessions, whose read-only session still works.
        let git2 = FakeGit()
        let relaunched = makeRunner(store: store, host: host, git: git2)
        await settle()
        XCTAssertTrue(git2.setWritableCalls.isEmpty, "an interrupted run is not made writable at init")

        git2.holdSetWritable = true
        relaunched.resume(id); await settle()
        XCTAssertEqual(calls(git2, worktree: wt), ["wt false"])
        XCTAssertEqual(relaunched.run(id)?.executions["plan"]?.state, .interrupted, "not adopted before the ensure")
        git2.releaseSetWritable(); await settle()
        XCTAssertEqual(relaunched.run(id)?.executions["plan"]?.state, .running)
        XCTAssertEqual(relaunched.run(id)?.executions["plan"]?.sessionID, sid, "the session is adopted")
        XCTAssertEqual(host.starts.count, 1)
    }

    func testCancelledWalkerQueuedEnsureMakesNoCall() async throws {
        let (runner, _, git, _, _, store) = makeRunner()
        let id = try await runner.launch(request(recipe(step("plan", role: "planner"))))
        await settle()
        let wt = try worktree(runner, id)
        git.setWritableFailure = "chmod failed" // the stop's restore fails: the relaunch restores it
        runner.stop(id); await settle()

        let git2 = FakeGit()
        git2.holdSetWritable = true
        let relaunched = makeRunner(store: store, host: FakeSessionHost(workspaceRoot: URL(fileURLWithPath: wt)), git: git2)
        await settle()
        XCTAssertEqual(calls(git2, worktree: wt), ["wt true"], "the stopped run's restore is under way")
        relaunched.resume(id); await settle() // its ensure(false) waits behind the restore
        relaunched.stop(id); await settle()
        git2.releaseSetWritable(); await settle()
        XCTAssertEqual(calls(git2, worktree: wt), ["wt true", "wt true"], "the cancelled walker's ensure asks nothing")
        git2.releaseSetWritable(); await settle()
        XCTAssertEqual(calls(git2, worktree: wt), ["wt true", "wt true"])
        XCTAssertEqual(relaunched.run(id)?.status, .stopped)
    }

    func testParallelReadOnlyArtifactWritesDoNotInterleave() async throws {
        let (runner, host, git, _, _, _) = makeRunner()
        git.holdSetWritable = true
        let id = try await runner.launch(request(recipe(.parallel(ParallelNode(id: "p", branches: [
            step("a", role: "planner", artifacts: ["a": "{{run.dir}}/a.md"]),
            step("b", role: "researcher", artifacts: ["b": "{{run.dir}}/b.md"]),
        ])))))
        let wt = try worktree(runner, id)
        let dir = "wt/.idem/specs/my-run"
        await settle()
        XCTAssertEqual(calls(git, worktree: wt), ["wt false"])
        XCTAssertTrue(host.starts.isEmpty, "both branches wait for the worktree to be unwritable")
        git.releaseSetWritable(); await settle()
        XCTAssertEqual(host.starts.count, 2)
        XCTAssertEqual(calls(git, worktree: wt), ["wt false"], "the second branch's ensure needs no call")

        for s in host.starts { host.complete(s.id, s.title) }
        await settle()
        XCTAssertEqual(calls(git, worktree: wt), ["wt false", "\(dir) true"])
        git.releaseSetWritable(); await settle()
        XCTAssertEqual(calls(git, worktree: wt), ["wt false", "\(dir) true", "\(dir) false"],
                       "the other branch waits until the first one's window is closed")
        git.releaseSetWritable(); await settle()
        XCTAssertEqual(calls(git, worktree: wt), ["wt false", "\(dir) true", "\(dir) false", "\(dir) true"])
        git.releaseSetWritable(); await settle()
        git.releaseSetWritable(); await settle()
        XCTAssertEqual(calls(git, worktree: wt), ["wt false", "\(dir) true", "\(dir) false", "\(dir) true", "\(dir) false",
                                                  "wt true"], "then the completed run's restore")
        XCTAssertEqual(runner.run(id)?.status, .completed)
        git.releaseSetWritable(); await settle()
        XCTAssertEqual(git.writable[wt], true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: wt + "/.idem/specs/my-run/a.md"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: wt + "/.idem/specs/my-run/b.md"))
    }

    func testSetWritableFailureFailsTheStep() async throws {
        let (runner, host, git, _, _, _) = makeRunner()
        git.setWritableFailure = "chmod: Operation not permitted"
        let id = try await runner.launch(request(recipe(step("plan", role: "planner"))))
        let wt = try worktree(runner, id)
        await settle()
        XCTAssertTrue(host.starts.isEmpty)
        XCTAssertEqual(runner.run(id)?.executions["plan"]?.state, .failed)
        XCTAssertEqual(runner.run(id)?.executions["plan"]?.error, "chmod: Operation not permitted")
        XCTAssertEqual(runner.run(id)?.status, .failed("plan: chmod: Operation not permitted"))

        // The failed run's restore fails as well; the state stays unknown: the retry asks the host again.
        XCTAssertEqual(calls(git, worktree: wt), ["wt false", "wt true"])
        git.setWritableFailure = nil
        runner.retry(id, key: "plan"); await settle()
        XCTAssertEqual(calls(git, worktree: wt), ["wt false", "wt true", "wt false"])
        XCTAssertEqual(host.starts.count, 1)
    }

    // MARK: Runs that end, Finish and relaunch

    func testRunThatCompletesReadOnlyEndsWritable() async throws {
        let (runner, host, git, _, _, store) = makeRunner()
        let id = try await runner.launch(request(recipe(step("code", role: "coder"), step("plan", role: "planner"))))
        let wt = try worktree(runner, id)
        XCTAssertEqual(runner.run(id)?.worktreeProtected, false, "a new worktree is writable")
        await settle()
        host.complete(host.starts[0].id, "code"); await settle()
        XCTAssertEqual(git.writable[wt], false)
        XCTAssertEqual(runner.run(id)?.worktreeProtected, true)
        XCTAssertEqual(store.loadAll().first?.worktreeProtected, true, "the protection is saved with the run")

        host.complete(host.starts[1].id, "plan"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
        XCTAssertEqual(calls(git, worktree: wt), ["wt false", "wt true"], "a completed run gives write access back")
        XCTAssertEqual(git.writable[wt], true)
        XCTAssertEqual(store.loadAll().first?.worktreeProtected, false)
        XCTAssertFalse(runner.isWalking(id))
    }

    func testRunThatFailsReadOnlyEndsWritable() async throws {
        let (runner, host, git, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("plan", role: "planner"))))
        let wt = try worktree(runner, id)
        await settle()
        host.errors[host.starts[0].id] = "agent exited"
        host.set(host.starts[0].id, .failed); await settle()
        XCTAssertEqual(runner.run(id)?.status, .failed("plan: agent exited"))
        XCTAssertEqual(calls(git, worktree: wt), ["wt false", "wt true"])
        XCTAssertEqual(runner.run(id)?.worktreeProtected, false)
    }

    func testRunThatEndsWritableAsksNothingMore() async throws {
        let (runner, host, git, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("plan", role: "planner"), step("code", role: "coder"))))
        let wt = try worktree(runner, id)
        await settle()
        host.complete(host.starts[0].id, "plan"); await settle()
        host.complete(host.starts[1].id, "code"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
        XCTAssertEqual(calls(git, worktree: wt), ["wt false", "wt true"], "no restore for a worktree known writable")
    }

    func testPrepareForFinishRestoresWriteAccess() async throws {
        let (runner, host, git, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(step("plan", role: "planner"))))
        let wt = try worktree(runner, id)
        await settle()
        git.setWritableFailure = "chmod failed" // the completion's restore fails: the worktree stays read-only
        host.complete(host.starts[0].id, "plan"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
        XCTAssertEqual(git.writable[wt], false)
        XCTAssertEqual(runner.run(id)?.worktreeProtected, true, "a failed restore leaves the run marked protected")

        git.setWritableFailure = nil
        await runner.prepareForFinish(id)
        XCTAssertEqual(git.writable[wt], true)
        XCTAssertEqual(runner.run(id)?.worktreeProtected, false)
    }

    func testRelaunchRestoresOnlyRunsMarkedProtected() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wfprot-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = WorkflowStore(directory: root.appendingPathComponent("store"))
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        func saved(_ title: String, _ status: RunStatus, protected: Bool?, interrupted: Bool = false) throws -> String {
            let wt = root.appendingPathComponent(title).path
            try FileManager.default.createDirectory(atPath: wt, withIntermediateDirectories: true)
            var run = WorkflowRun(title: title, slug: title, recipe: recipe(step("a", role: "planner")), recipeText: "",
                                  recipeScope: .project, inputs: [:], agents: [:], baseCommit: "b", worktree: wt,
                                  createdAt: t, updatedAt: t, status: status, worktreeProtected: protected)
            if interrupted { run.executions["a"] = NodeExecution(key: "a", nodeID: "a", state: .interrupted) }
            try store.save(run)
            return wt
        }
        let protectedWT = try saved("protected", .completed, protected: true)
        _ = try saved("writable", .stopped, protected: false)
        _ = try saved("unknown", .completed, protected: nil)
        _ = try saved("suspended", .paused("Interrupted by quit"), protected: true, interrupted: true)

        let git = FakeGit()
        _ = makeRunner(store: store, host: FakeSessionHost(workspaceRoot: root.appendingPathComponent("ws")), git: git)
        await settle()
        XCTAssertEqual(git.setWritableCalls.map(\.path), [protectedWT],
                       "only an idle run marked protected is restored; a suspended one may still have a session working")
        XCTAssertEqual(git.setWritableCalls.map(\.writable), [true])
    }

    func testArtifactWindowFailureFailsTheStep() async throws {
        let (runner, host, git, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(
            step("spec", role: "spec-writer", artifacts: ["spec": "{{run.dir}}/spec.md"]))))
        await settle()
        git.setWritableFailure = "chmod: denied"
        host.complete(host.starts[0].id, "# Spec"); await settle()
        XCTAssertEqual(runner.run(id)?.executions["spec"]?.state, .failed)
        XCTAssertEqual(runner.run(id)?.status, .failed("spec: chmod: denied"))
    }
}
