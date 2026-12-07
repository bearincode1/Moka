import XCTest
import AppKit
@testable import MokaWorkflows

/// Step sessions as the Agents tab sees them: which run and execution a session belongs to, which sessions are live,
/// and the "continued by you" mark when the user talks to a finished step's session.
@MainActor
final class StepSessionTests: XCTestCase {
    private var root: URL!
    private var store: WorkflowStore!
    private var host: FakeSessionHost!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("wfsteps-\(UUID().uuidString)")
        store = WorkflowStore(directory: root.appendingPathComponent("store"))
        host = FakeSessionHost(workspaceRoot: root.appendingPathComponent("ws"))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private let anchor = UUID()

    /// A run of `nodes` with `executions`, saved and loaded by a new runner, then put in `status` (a runner interrupts
    /// what was active when it loads).
    private func seeded(_ status: RunStatus, _ nodes: [WorkflowNode], _ executions: [NodeExecution]) throws
        -> (WorkflowRunner, UUID) {
        let run = WorkflowRun(title: "Run", slug: "run", recipe: WorkflowRecipe(version: 1, name: "t", description: nil,
                                                                               inputs: [:], steps: nodes),
                              recipeText: "", recipeScope: .project, inputs: [:],
                              agents: ["coder": ResolvedAgent(profileID: "p", model: nil, warning: nil)], baseCommit: "abc",
                              worktree: root.appendingPathComponent("wt").path, anchorSession: anchor,
                              createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                              updatedAt: Date(timeIntervalSince1970: 1_700_000_000), status: .completed)
        try store.save(run)
        let runner = makeRunner(store: store, host: host)
        runner.update(run.id) { r in
            r.status = status
            for e in executions { r.executions[e.key] = e }
        }
        return (runner, run.id)
    }

    private func exec(_ key: String, _ state: NodeState, _ session: UUID?) -> NodeExecution {
        NodeExecution(key: key, nodeID: String(key.split(separator: "/").last ?? ""), state: state, sessionID: session)
    }

    private var loopRecipe: [WorkflowNode] {
        [.loop(RepeatNode(id: "code-loop", steps: [.step(StepNode(id: "code", role: "coder", prompt: "x", continueSession: true))],
                          maxIterations: 20)), step("other")]
    }

    func testRunAndKeyPrefersTheLiveExecutionElseTheLatest() throws {
        let s = UUID(), other = UUID()
        let (runner, id) = try seeded(.running, loopRecipe, [
            exec("code-loop[9]/code", .done, s), exec("code-loop[10]/code", .running, s), exec("other", .done, other),
        ])
        XCTAssertEqual(runner.runAndKey(forSession: s)?.0, id)
        XCTAssertEqual(runner.runAndKey(forSession: s)?.1, "code-loop[10]/code", "the live execution")
        XCTAssertEqual(runner.runAndKey(forSession: other)?.1, "other")
        XCTAssertNil(runner.runAndKey(forSession: UUID()), "not a workflow's session")
        XCTAssertNil(runner.runAndKey(forSession: anchor), "the anchor runs no step")

        // Nothing live: the latest pass (10 after 9, not by text).
        runner.update(id) { $0.executions["code-loop[10]/code"]?.state = .done }
        XCTAssertEqual(runner.runAndKey(forSession: s)?.1, "code-loop[10]/code")
        runner.update(id) { r in
            r.executions["code-loop[10]/code"]?.state = .interrupted
            r.executions["code-loop[9]/code"]?.state = .running
        }
        XCTAssertEqual(runner.runAndKey(forSession: s)?.1, "code-loop[9]/code")

        XCTAssertTrue(runner.isLiveSession(s))
        XCTAssertFalse(runner.isLiveSession(other), "a done step's session")
    }

    func testParallelStepSessionsAreLiveTogether() throws {
        let a = UUID(), b = UUID()
        let (runner, id) = try seeded(.running, [.parallel(ParallelNode(id: "reviews", branches: [step("a"), step("b")]))], [
            exec("reviews", .running, nil), exec("reviews/a", .running, a), exec("reviews/b", .needsUser, b),
        ])
        XCTAssertTrue(runner.isLiveSession(a))
        XCTAssertTrue(runner.isLiveSession(b), "a step waiting in its session is live too")
        XCTAssertEqual(runner.runAndKey(forSession: b)?.1, "reviews/b")
        runner.update(id) { $0.executions["reviews/a"]?.state = .done }
        XCTAssertFalse(runner.isLiveSession(a))
    }

    func testXalFollowUpSessionMapsToItsExecution() throws {
        let first = UUID(), fix1 = UUID(), fix2 = UUID()
        host.logicalIDs = [fix1: first, fix2: first]
        host.currentIDs = [first: fix2]
        let (runner, id) = try seeded(.running, [step("code")], [exec("code", .running, first)])
        for session in [first, fix1, fix2] {
            XCTAssertEqual(runner.runAndKey(forSession: session)?.0, id)
            XCTAssertEqual(runner.runAndKey(forSession: session)?.1, "code")
        }
        XCTAssertTrue(runner.isLiveSession(fix2), "the follow-up answering for the step now")
        XCTAssertFalse(runner.isLiveSession(fix1), "superseded: a message there would not reach the step")
        XCTAssertFalse(runner.isLiveSession(first))
    }

    func testMarkContinuedByUserFlagsAFinishedExecution() throws {
        let done = UUID(), failed = UUID(), skipped = UUID()
        let (runner, id) = try seeded(.paused(nil), [step("a"), step("b"), step("c")], [
            exec("a", .done, done), exec("b", .failed, failed), exec("c", .skipped, skipped),
        ])
        var notified = 0
        let token = runner.addObserver { if $0 == id { notified += 1 } }
        defer { runner.removeObserver(token) }

        runner.markContinuedByUser(session: done)
        XCTAssertEqual(runner.run(id)?.executions["a"]?.continuedByUser, true)
        XCTAssertEqual(notified, 1)
        runner.markContinuedByUser(session: done)
        XCTAssertEqual(notified, 1, "already marked: nothing to save")
        runner.markContinuedByUser(session: failed)
        runner.markContinuedByUser(session: skipped)
        XCTAssertEqual(runner.run(id)?.executions["b"]?.continuedByUser, true)
        XCTAssertEqual(runner.run(id)?.executions["c"]?.continuedByUser, true)
        runner.markContinuedByUser(session: UUID())   // no execution has it
        XCTAssertEqual(notified, 3)

        // Saved with the run.
        let reloaded = makeRunner(store: store, host: host)
        XCTAssertEqual(reloaded.run(id)?.executions["a"]?.continuedByUser, true)

        // The outline row and the step's detail say so.
        let view = RunView(runner: runner, runID: id, git: FakeGit())
        let row = try XCTUnwrap(view.outline.rowTexts.first { $0.hasPrefix("✓ a") })
        XCTAssertTrue(row.contains("continued by you"), row)
        view.select(node: "a")
        let detail = try XCTUnwrap(view.detailView as? StepDetailView)
        XCTAssertEqual(detail.continuedNote, StepDetailView.continuedText)
    }

    func testUnfinishedExecutionIsNotMarkedContinued() throws {
        let interrupted = UUID(), cancelled = UUID(), running = UUID()
        let (runner, id) = try seeded(.paused(nil), [step("a"), step("b"), step("c")], [
            exec("a", .interrupted, interrupted), exec("b", .cancelled, cancelled), exec("c", .running, running),
        ])
        var notified = 0
        let token = runner.addObserver { _ in notified += 1 }
        defer { runner.removeObserver(token) }
        for s in [interrupted, cancelled, running] { runner.markContinuedByUser(session: s) }
        XCTAssertEqual(notified, 0, "a message to an unfinished step steers it; the run takes its reply on resume")
        XCTAssertFalse(runner.run(id)?.executions.values.contains { $0.continuedByUser } ?? true)

        let view = RunView(runner: runner, runID: id, git: FakeGit())
        view.select(node: "a")
        XCTAssertNil(try XCTUnwrap(view.detailView as? StepDetailView).continuedNote)
    }

    func testRetryClearsContinuedByUser() async throws {
        let s = UUID()
        let (runner, id) = try seeded(.failed("a failed"), [step("a")], [exec("a", .failed, s)])
        runner.markContinuedByUser(session: s)
        XCTAssertEqual(runner.run(id)?.executions["a"]?.continuedByUser, true)
        runner.retry(id, key: "a")
        XCTAssertEqual(runner.run(id)?.executions["a"]?.continuedByUser, false, "a re-run's output is the run's again")
        await settle()
        runner.stop(id)
    }

    func testRelaunchedStepClearsContinuedByUser() async throws {
        let s = UUID()
        // A step marked continued that the walk runs again (here: reset to pending as a re-run would leave it).
        let (runner, id) = try seeded(.paused(nil), [step("a")], [exec("a", .done, s)])
        runner.markContinuedByUser(session: s)
        runner.update(id) { $0.executions["a"]?.state = .pending }
        runner.resume(id)
        for _ in 0..<50 where host.starts.isEmpty { await settle() }
        XCTAssertEqual(host.starts.count, 1)
        XCTAssertEqual(runner.run(id)?.executions["a"]?.continuedByUser, false)
        runner.stop(id)
    }

    // MARK: Project instructions

    func testStepStartPassesChangedFilesAndArtifactsAsContextPaths() async throws {
        let (runner, host, git, _, _, _) = makeRunner()
        git.changes = [WorkflowChangedFile(status: "M", path: "app/Models/User.php", additions: 1, deletions: 0)]
        let id = try await runner.launch(request(recipe(step("design", role: "designer",
                                                             artifacts: ["design": "{{run.dir}}/design.md"]))))
        await settle()
        XCTAssertEqual(host.starts.first?.contextPaths, ["app/Models/User.php", ".moka/specs/my-run/design.md"])
        runner.stop(id)
    }
}
