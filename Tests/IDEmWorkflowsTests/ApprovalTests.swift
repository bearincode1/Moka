import XCTest
import CryptoKit
import IDEmAgents
@testable import IDEmWorkflows

@MainActor
final class ApprovalTests: XCTestCase {
    private let gate = "approve-spec"
    private let t = Date(timeIntervalSince1970: 1_700_000_000)

    private func approval(artifacts: [String] = ["requirements"], reviseStep: String = "requirements") -> WorkflowNode {
        .approval(ApprovalNode(id: gate, artifacts: artifacts, reviseStep: reviseStep))
    }

    /// requirements (read-only, captures requirements.md from its reply), the gate, then a planner step.
    private func gated() -> WorkflowRecipe {
        recipe(step("requirements", role: "spec-writer", artifacts: ["requirements": "{{run.dir}}/requirements.md"]),
               approval(), step("after", role: "planner"))
    }

    private func file(_ runner: WorkflowRunner, _ id: UUID) throws -> String {
        try XCTUnwrap(runner.run(id)?.worktree) + "/.idem/specs/my-run/requirements.md"
    }

    private func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Launches `gated()` and completes requirements with `reply`, leaving the run at the gate.
    private func atGate(_ reply: String = "# Req v1") async throws
        -> (WorkflowRunner, FakeSessionHost, FakeGit, WorkflowStore, UUID) {
        let (runner, host, git, _, _, store) = makeRunner()
        let id = try await runner.launch(request(gated()))
        await settle()
        host.complete(host.starts[0].id, reply); await settle()
        return (runner, host, git, store, id)
    }

    func testGateWaitsAndApproveRecordsHash() async throws {
        let (runner, host, git, store, id) = try await atGate()
        let wt = try XCTUnwrap(runner.run(id)?.worktree)

        var run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .needsUser(.approval))
        XCTAssertEqual(run.executions[gate]?.state, .needsUser)
        XCTAssertEqual(run.executions[gate]?.needs, .approval)
        XCTAssertEqual(run.revisions, ["requirements": 1])
        XCTAssertEqual(store.revision(run: id, artifact: "requirements", revision: 1), "# Req v1")
        XCTAssertEqual(runner.revision(id, artifact: "requirements", revision: 1), "# Req v1")
        XCTAssertEqual(git.writable[wt], true, "the user may edit the artifacts at the gate")
        XCTAssertTrue(runner.walkers.isEmpty, "the walker ends at the gate")
        XCTAssertEqual(host.starts.count, 1)

        runner.approve(id, key: "requirements") // not a gate
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))

        // The user edits the file before approving: the approval records what is on disk.
        try "# Req v1, edited".write(toFile: try file(runner, id), atomically: true, encoding: .utf8)
        runner.approve(id, key: gate)
        run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.approvals, [ApprovalRecord(artifact: "requirements", sha256: hash("# Req v1, edited"),
                                                      revision: 1, approvedAt: t)])
        XCTAssertEqual(run.executions[gate]?.state, .done)
        XCTAssertNil(run.executions[gate]?.needs)
        XCTAssertEqual(run.status, .running)
        XCTAssertEqual(run.events.last?.text, "✓ \(gate) approved")
        await settle()
        XCTAssertEqual(host.starts.last?.title, "My run · after")
        runner.approve(id, key: gate) // once
        XCTAssertEqual(runner.run(id)?.approvals.count, 1)
        host.complete(host.starts[1].id, "plan"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
    }

    func testRequestChangesRevisesInSameSessionAndAsksAgain() async throws {
        let (runner, host, git, store, id) = try await atGate()
        let wt = try XCTUnwrap(runner.run(id)?.worktree)
        let s0 = host.starts[0].id

        runner.requestChanges(id, key: gate, feedback: "  \n")
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval), "no feedback, no revision")

        runner.requestChanges(id, key: gate, feedback: "Add error cases")
        XCTAssertEqual(runner.run(id)?.status, .running)
        XCTAssertEqual(runner.run(id)?.executions[gate]?.pendingFeedback, "Add error cases")
        await settle()
        XCTAssertEqual(host.starts.count, 1, "the step's own session revises")
        XCTAssertEqual(host.sends.count, 1)
        XCTAssertEqual(host.sends.last?.id, s0)
        XCTAssertEqual(host.sends.last?.prompt, "Revise requirements based on this feedback:\n\nAdd error cases")
        XCTAssertTrue(host.sends.last?.prompt.hasPrefix("Revise requirements based on this feedback") == true)
        XCTAssertEqual(runner.run(id)?.executions[gate]?.state, .running)
        XCTAssertEqual(git.writable[wt], false, "a read-only step revises in an unwritable worktree")

        host.complete(s0, "# Req v2"); await settle()
        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .needsUser(.approval))
        XCTAssertEqual(run.executions[gate]?.state, .needsUser)
        XCTAssertEqual(run.executions[gate]?.needs, .approval)
        XCTAssertNil(run.executions[gate]?.pendingFeedback)
        XCTAssertEqual(run.revisions, ["requirements": 2])
        XCTAssertEqual(store.revision(run: id, artifact: "requirements", revision: 1), "# Req v1")
        XCTAssertEqual(store.revision(run: id, artifact: "requirements", revision: 2), "# Req v2")
        XCTAssertEqual(try String(contentsOfFile: try file(runner, id), encoding: .utf8), "# Req v2", "re-captured")
        XCTAssertEqual(runner.output(id, key: "requirements"), "# Req v2", "downstream sees the revision")
        XCTAssertEqual(git.writable[wt], true)

        runner.approve(id, key: gate)
        XCTAssertEqual(runner.run(id)?.approvals.last?.revision, 2)
        XCTAssertEqual(runner.run(id)?.approvals.last?.sha256, hash("# Req v2"))
    }

    func testRequestChangesStartsNewSessionWhenGone() async throws {
        let (runner, host, _, _, id) = try await atGate()
        let s0 = host.starts[0]
        host.delete(s0.id)

        runner.requestChanges(id, key: gate, feedback: "More detail")
        await settle()
        XCTAssertTrue(host.sends.isEmpty)
        XCTAssertEqual(host.starts.count, 2)
        let s1 = host.starts[1]
        XCTAssertEqual(s1.title, "My run · requirements")
        XCTAssertEqual(s1.prompt, s0.prompt + "\n\nRevise requirements based on this feedback:\n\nMore detail")
        XCTAssertTrue(s1.readOnly)
        XCTAssertEqual(runner.run(id)?.executions["requirements"]?.sessionID, s1.id)
        XCTAssertEqual(runner.run(id)?.stepSessions["requirements"], s1.id)

        host.complete(s1.id, "# Req v2"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))
        XCTAssertEqual(runner.run(id)?.revisions["requirements"], 2)
        XCTAssertEqual(try String(contentsOfFile: try file(runner, id), encoding: .utf8), "# Req v2")

        // A further revision goes to the new session.
        runner.requestChanges(id, key: gate, feedback: "Shorter")
        await settle()
        XCTAssertEqual(host.sends.map(\.id), [s1.id])
        host.complete(s1.id, "# Req v3"); await settle()
        XCTAssertEqual(runner.run(id)?.revisions["requirements"], 3)

        // A failed session is replaced too.
        host.set(s1.id, .failed)
        runner.requestChanges(id, key: gate, feedback: "Again")
        await settle()
        XCTAssertEqual(host.sends.count, 1)
        XCTAssertEqual(host.starts.count, 3)
        host.complete(host.starts[2].id, "# Req v4"); await settle()
        XCTAssertEqual(runner.run(id)?.revisions["requirements"], 4)
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))
    }

    func testWriteStepRevisesAndMustKeepItsArtifact() async throws {
        let (runner, host, git, _, _, store) = makeRunner()
        let id = try await runner.launch(request(recipe(
            step("design", role: "designer", artifacts: ["design": "{{run.dir}}/design.md"]),
            approval(artifacts: ["design"], reviseStep: "design"))))
        let wt = try XCTUnwrap(runner.run(id)?.worktree)
        let path = wt + "/.idem/specs/my-run/design.md"
        await settle()
        try "# Design".write(toFile: path, atomically: true, encoding: .utf8)
        host.complete(host.starts[0].id, "wrote design.md"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))

        runner.requestChanges(id, key: gate, feedback: "Simpler")
        await settle()
        XCTAssertEqual(runner.worktreeWritable[id], true, "a write step revises in a writable worktree")
        XCTAssertFalse(git.setWritableCalls.contains { !$0.writable })
        try "# Design, simpler".write(toFile: path, atomically: true, encoding: .utf8)
        host.complete(host.starts[0].id, "revised design.md"); await settle()
        XCTAssertEqual(store.revision(run: id, artifact: "design", revision: 2), "# Design, simpler")
        XCTAssertEqual(runner.output(id, key: "design"), "wrote design.md", "a write step's output is not re-captured")

        runner.requestChanges(id, key: gate, feedback: "Gone?")
        await settle()
        try FileManager.default.removeItem(atPath: path)
        host.complete(host.starts[0].id, "deleted it"); await settle()
        XCTAssertEqual(runner.run(id)?.executions[gate]?.state, .failed)
        XCTAssertEqual(runner.run(id)?.status, .failed("\(gate): design did not produce design"))
    }

    func testChangedSinceApproval() async throws {
        let (runner, _, _, _, id) = try await atGate()
        let path = try file(runner, id)
        XCTAssertFalse(runner.artifactChangedSinceApproval(id, artifact: "requirements"), "not approved")
        runner.approve(id, key: gate)
        XCTAssertFalse(runner.artifactChangedSinceApproval(id, artifact: "requirements"))
        try "# Req v1, changed".write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertTrue(runner.artifactChangedSinceApproval(id, artifact: "requirements"))
        try "# Req v1".write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertFalse(runner.artifactChangedSinceApproval(id, artifact: "requirements"))
        try FileManager.default.removeItem(atPath: path)
        XCTAssertTrue(runner.artifactChangedSinceApproval(id, artifact: "requirements"), "a missing file has changed")
        XCTAssertFalse(runner.artifactChangedSinceApproval(id, artifact: "nope"))
        // Finish removed the worktree: nothing left to compare, so nothing is shown as changed.
        try FileManager.default.removeItem(atPath: try XCTUnwrap(runner.run(id)?.worktree))
        XCTAssertFalse(runner.artifactChangedSinceApproval(id, artifact: "requirements"), "the worktree is gone")
    }

    func testGateSurvivesRelaunch() async throws {
        let (runner, host, _, store, id) = try await atGate()
        XCTAssertEqual(runner.run(id)?.revisions["requirements"], 1)

        let relaunched = makeRunner(store: store, host: host)
        XCTAssertEqual(relaunched.run(id)?.status, .paused("Interrupted by quit"))
        XCTAssertEqual(relaunched.run(id)?.executions[gate]?.state, .interrupted)
        relaunched.approve(id, key: gate)
        XCTAssertTrue(relaunched.run(id)?.approvals.isEmpty == true, "only a waiting gate is approved")

        relaunched.resume(id); await settle()
        var run = try XCTUnwrap(relaunched.run(id))
        XCTAssertEqual(run.status, .needsUser(.approval))
        XCTAssertEqual(run.executions[gate]?.state, .needsUser)
        XCTAssertEqual(run.executions[gate]?.needs, .approval)
        XCTAssertEqual(run.revisions["requirements"], 1, "asking again stores no new revision")
        XCTAssertNil(store.revision(run: id, artifact: "requirements", revision: 2))
        XCTAssertEqual(host.starts.count, 1)

        // Stopped at the gate and resumed: the same.
        relaunched.stop(id)
        XCTAssertEqual(relaunched.run(id)?.executions[gate]?.state, .cancelled)
        relaunched.resume(id); await settle()
        run = try XCTUnwrap(relaunched.run(id))
        XCTAssertEqual(run.status, .needsUser(.approval))
        XCTAssertEqual(run.revisions["requirements"], 1)

        relaunched.approve(id, key: gate); await settle()
        XCTAssertEqual(relaunched.run(id)?.approvals.map(\.revision), [1])
        XCTAssertEqual(host.starts.last?.title, "My run · after")
        host.complete(host.starts[1].id, "plan"); await settle()
        XCTAssertEqual(relaunched.run(id)?.status, .completed)
    }

    func testInterruptedReviseStartsNewSessionWhenGone() async throws {
        let (runner, host, _, store, id) = try await atGate()
        let s0 = host.starts[0]
        runner.requestChanges(id, key: gate, feedback: "More detail")
        await settle()
        XCTAssertEqual(host.sends.map(\.id), [s0.id])
        runner.suspend() // the window closed during the revise turn

        let relaunched = makeRunner(store: store, host: host)
        XCTAssertEqual(relaunched.run(id)?.executions[gate]?.state, .interrupted)
        XCTAssertEqual(relaunched.run(id)?.executions[gate]?.pendingFeedback, "More detail")
        host.statuses[s0.id] = nil // the session is gone
        relaunched.resume(id); await settle()
        XCTAssertEqual(host.sends.count, 1, "not sent again")
        XCTAssertEqual(host.starts.count, 2)
        XCTAssertEqual(host.starts[1].prompt, s0.prompt + "\n\nRevise requirements based on this feedback:\n\nMore detail")
        host.complete(host.starts[1].id, "# Req v2"); await settle()
        XCTAssertEqual(relaunched.run(id)?.status, .needsUser(.approval))
        XCTAssertEqual(relaunched.run(id)?.revisions["requirements"], 2)
        XCTAssertEqual(store.revision(run: id, artifact: "requirements", revision: 2), "# Req v2")
    }

    func testInterruptedReviseWaitsForItsSession() async throws {
        let (runner, host, _, store, id) = try await atGate()
        let s0 = host.starts[0].id
        runner.requestChanges(id, key: gate, feedback: "More detail")
        await settle()
        runner.suspend()

        let relaunched = makeRunner(store: store, host: host)
        relaunched.resume(id); await settle()
        XCTAssertEqual(host.sends.count, 1, "still working on it: not sent again")
        XCTAssertEqual(host.starts.count, 1)
        XCTAssertEqual(relaunched.run(id)?.executions[gate]?.state, .running)
        host.complete(s0, "# Req v2"); await settle()
        XCTAssertEqual(relaunched.run(id)?.revisions["requirements"], 2)
        XCTAssertEqual(relaunched.run(id)?.status, .needsUser(.approval))

        // Interrupted after the turn ended while closed: its reply is captured without another send.
        relaunched.requestChanges(id, key: gate, feedback: "Shorter")
        await settle()
        relaunched.suspend()
        host.replies[s0] = "# Req v3"
        host.statuses[s0] = .idle
        let third = makeRunner(store: store, host: host)
        third.resume(id); await settle()
        XCTAssertEqual(host.sends.count, 2)
        XCTAssertEqual(third.run(id)?.revisions["requirements"], 3)
        XCTAssertEqual(store.revision(run: id, artifact: "requirements", revision: 3), "# Req v3")
    }

    func testInterruptedReviseCutShortByAQuitIsSentAgain() async throws {
        let (runner, host, _, store, id) = try await atGate()
        let s0 = host.starts[0].id
        runner.requestChanges(id, key: gate, feedback: "More detail")
        await settle()
        runner.suspend()
        host.statuses[s0] = .idle // Agents ends every turn active at quit and marks the session interrupted
        host.interrupted.insert(s0)
        host.replies[s0] = "# Req v1 and a ha"

        let relaunched = makeRunner(store: store, host: host)
        relaunched.resume(id); await settle()
        XCTAssertEqual(host.sends.map(\.id), [s0, s0], "the partial reply is not a revision: the text goes again")
        XCTAssertEqual(host.closed, [])
        XCTAssertEqual(relaunched.run(id)?.revisions["requirements"], 1)
        host.complete(s0, "# Req v2"); await settle()
        XCTAssertEqual(relaunched.run(id)?.revisions["requirements"], 2)
        XCTAssertEqual(store.revision(run: id, artifact: "requirements", revision: 2), "# Req v2")
    }

    func testStopDuringReviseSendsAgainOnResume() async throws {
        let (runner, host, _, store, id) = try await atGate()
        let s0 = host.starts[0].id
        runner.requestChanges(id, key: gate, feedback: "More detail")
        await settle()
        XCTAssertEqual(host.sends.count, 1)
        runner.stop(id)
        XCTAssertEqual(host.cancelled, [s0])
        XCTAssertEqual(runner.run(id)?.executions[gate]?.state, .cancelled)
        host.replies[s0] = "partial answer" // the cancelled turn's last message
        await settle()

        runner.resume(id); await settle()
        XCTAssertEqual(host.sends.count, 2, "the cancelled turn is not adopted: the text is sent again")
        XCTAssertEqual(host.sends.last?.id, s0)
        XCTAssertEqual(host.sends.last?.prompt, "Revise requirements based on this feedback:\n\nMore detail")
        XCTAssertEqual(runner.run(id)?.revisions["requirements"], 1)
        XCTAssertEqual(runner.run(id)?.executions[gate]?.pendingFeedback, "More detail")
        host.complete(s0, "# Req v2"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))
        XCTAssertEqual(store.revision(run: id, artifact: "requirements", revision: 2), "# Req v2")
        XCTAssertEqual(try String(contentsOfFile: try file(runner, id), encoding: .utf8), "# Req v2")
    }

    func testResumeAfterStopWaitsForTheCancelledTurnToEnd() async throws {
        let (runner, host, _, store, id) = try await atGate()
        let s0 = host.starts[0].id
        runner.requestChanges(id, key: gate, feedback: "More detail")
        await settle()
        host.holdCancel = true
        runner.stop(id); await settle()
        XCTAssertEqual(host.cancelled, [s0])
        XCTAssertEqual(host.statuses[s0], .working, "the agent has not ended the cancelled turn yet")

        runner.resume(id); await settle()
        XCTAssertEqual(host.sends.count, 1, "nothing is sent while the old turn is in flight")
        XCTAssertEqual(runner.run(id)?.executions[gate]?.state, .running)
        host.complete(s0, "partial answer"); await settle()
        XCTAssertEqual(host.sends.count, 2, "sent once the old turn ended")
        XCTAssertEqual(runner.run(id)?.revisions["requirements"], 1, "the old turn's reply is not a revision")
        XCTAssertNil(store.revision(run: id, artifact: "requirements", revision: 2))
        XCTAssertEqual(runner.run(id)?.executions[gate]?.pendingFeedback, "More detail")

        host.complete(s0, "# Req v2"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))
        XCTAssertEqual(store.revision(run: id, artifact: "requirements", revision: 2), "# Req v2")
        XCTAssertNil(runner.run(id)?.executions[gate]?.pendingFeedback)
    }

    func testReviseWaitsForATurnInFlight() async throws {
        let (runner, host, _, store, id) = try await atGate()
        let s0 = host.starts[0].id
        host.set(s0, .working) // the user is talking to the step's session
        runner.requestChanges(id, key: gate, feedback: "More detail")
        await settle()
        XCTAssertTrue(host.sends.isEmpty, "waits for the user's turn")
        XCTAssertEqual(runner.run(id)?.executions[gate]?.state, .running)

        // The session asks for a permission meanwhile: the run waits for it, as for a step.
        host.set(s0, .needsApproval); await settle()
        XCTAssertEqual(runner.run(id)?.executions[gate]?.state, .needsUser)
        XCTAssertEqual(runner.run(id)?.executions[gate]?.needs, .sessionWaiting)
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.sessionWaiting))
        host.set(s0, .working); await settle()
        XCTAssertEqual(runner.run(id)?.status, .running)

        host.complete(s0, "the user's answer"); await settle()
        XCTAssertEqual(host.sends.map(\.prompt), ["Revise requirements based on this feedback:\n\nMore detail"])
        host.complete(s0, "# Req v2"); await settle()
        XCTAssertEqual(store.revision(run: id, artifact: "requirements", revision: 2), "# Req v2")
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))
    }

    func testReviseWaitsForUserTurnsStartedOneAfterAnother() async throws {
        let (runner, host, _, store, id) = try await atGate()
        let s0 = host.starts[0].id
        host.set(s0, .working) // the user's turn, with another message queued behind it
        host.queued[s0] = 1
        runner.requestChanges(id, key: gate, feedback: "More detail")
        await settle()
        host.complete(s0, "first user answer"); await settle()
        XCTAssertEqual(host.statuses[s0], .working, "the queued turn started as the first ended")
        XCTAssertTrue(host.sends.isEmpty, "waits for the queued turn too")
        host.complete(s0, "second user answer"); await settle()
        XCTAssertEqual(host.sends.count, 1)
        XCTAssertEqual(runner.run(id)?.revisions["requirements"], 1)
        host.complete(s0, "# Req v2"); await settle()
        XCTAssertEqual(store.revision(run: id, artifact: "requirements", revision: 2), "# Req v2")
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))
    }

    func testReviseWaitsForAQueuedTurnOfAnIdleSession() async throws {
        let (runner, host, _, store, id) = try await atGate()
        let s0 = host.starts[0].id
        host.queued[s0] = 1 // idle, its queued turn waiting for an agent slot
        runner.requestChanges(id, key: gate, feedback: "More detail")
        await settle()
        XCTAssertTrue(host.sends.isEmpty, "waits for the queued turn to start")
        host.queued[s0] = 0
        host.set(s0, .working); await settle()
        XCTAssertTrue(host.sends.isEmpty, "and to end")
        host.complete(s0, "queued answer"); await settle()
        XCTAssertEqual(host.sends.count, 1)
        host.complete(s0, "# Req v2"); await settle()
        XCTAssertEqual(store.revision(run: id, artifact: "requirements", revision: 2), "# Req v2")
    }

    func testReviseSendsOnceAQueuedTurnOfAnIdleSessionIsDropped() async throws {
        let (runner, host, _, store, id) = try await atGate()
        let s0 = host.starts[0].id
        host.queued[s0] = 1 // idle, its queued turn waiting for an agent slot
        runner.requestChanges(id, key: gate, feedback: "More detail")
        await settle()
        XCTAssertTrue(host.sends.isEmpty, "waits for the queued turn")
        host.dropQueue(s0); await settle() // the user cancels it: no turn starts, the status does not change
        XCTAssertEqual(host.sends.count, 1, "nothing is left to wait for")
        XCTAssertEqual(host.sends.last?.id, s0)
        XCTAssertTrue(host.sends.last?.prompt.hasPrefix("Revise requirements based on this feedback") ?? false)
        XCTAssertEqual(runner.run(id)?.revisions["requirements"], 1)
        host.complete(s0, "# Req v2"); await settle()
        XCTAssertEqual(store.revision(run: id, artifact: "requirements", revision: 2), "# Req v2")
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))
    }

    func testSessionGoneWhileSettlingStartsNewSession() async throws {
        let (runner, host, _, _, id) = try await atGate()
        let s0 = host.starts[0]
        host.set(s0.id, .working)
        runner.requestChanges(id, key: gate, feedback: "More detail")
        await settle()
        host.delete(s0.id); await settle()
        XCTAssertTrue(host.sends.isEmpty)
        XCTAssertEqual(host.starts.count, 2)
        XCTAssertEqual(host.starts[1].prompt, s0.prompt + "\n\nRevise requirements based on this feedback:\n\nMore detail")
        host.complete(host.starts[1].id, "# Req v2"); await settle()
        XCTAssertEqual(runner.run(id)?.revisions["requirements"], 2)
    }

    func testGateInParallelBranchDoesNotCancelSibling() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(
            step("requirements", role: "spec-writer", artifacts: ["requirements": "{{run.dir}}/requirements.md"]),
            .parallel(ParallelNode(id: "p", branches: [approval(), step("check", role: "reviewer")])),
            step("after", role: "planner"))))
        await settle()
        host.complete(host.starts[0].id, "# Req"); await settle()
        let key = "p/\(gate)"
        XCTAssertEqual(runner.run(id)?.executions[key]?.state, .needsUser)
        XCTAssertEqual(runner.run(id)?.executions[key]?.needs, .approval)
        XCTAssertEqual(runner.run(id)?.executions["p/check"]?.state, .running, "the sibling goes on")
        XCTAssertEqual(runner.run(id)?.status, .running, "the run waits once the other branches settle")
        XCTAssertEqual(runner.worktreeWritable[id], false, "the gate leaves the read-only sibling protected")
        runner.approve(id, key: key)
        XCTAssertEqual(runner.run(id)?.executions[key]?.state, .needsUser, "not while the walker runs")

        host.complete(host.starts[1].id, "ok"); await settle()
        XCTAssertEqual(runner.run(id)?.executions["p/check"]?.state, .done)
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))
        XCTAssertEqual(runner.worktreeWritable[id], true, "writable for the user once no branch works")
        XCTAssertTrue(runner.walkers.isEmpty)

        runner.approve(id, key: key); await settle()
        XCTAssertEqual(runner.run(id)?.executions["p"]?.state, .done)
        XCTAssertEqual(host.starts.map(\.title), ["My run · requirements", "My run · check", "My run · after"])
        host.complete(host.starts[2].id, "plan"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .completed)
    }

    // MARK: Draft comments

    func testDraftCommentsSurviveRelaunchAndClearOnRequestChanges() async throws {
        let (runner, host, _, store, id) = try await atGate()
        runner.setDraftComments(id, key: gate, [GateComment(id: UUID(), artifact: "requirements", quote: "Req", text: "More")])
        XCTAssertEqual(runner.run(id)?.executions[gate]?.draftComments?.count, 1)
        let reloaded = makeRunner(store: store, host: host)
        XCTAssertEqual(reloaded.run(id)?.executions[gate]?.draftComments?.map(\.text), ["More"])
        reloaded.resume(id); await settle()
        XCTAssertEqual(reloaded.run(id)?.status, .needsUser(.approval))
        XCTAssertEqual(reloaded.run(id)?.executions[gate]?.draftComments?.map(\.text), ["More"], "asking again keeps drafts")
        XCTAssertTrue(reloaded.requestChanges(id, key: gate, feedback: "x"))
        XCTAssertNil(reloaded.run(id)?.executions[gate]?.draftComments)
    }

    func testDraftCommentsAreIgnoredUnlessTheGateWaits() async throws {
        let (runner, _, _, _, id) = try await atGate()
        runner.setDraftComments(id, key: "requirements", [GateComment(id: UUID(), artifact: "requirements", quote: "Q", text: "T")])
        XCTAssertNil(runner.run(id)?.executions["requirements"]?.draftComments)
        runner.setDraftComments(id, key: gate, [GateComment(id: UUID(), artifact: "requirements", quote: "Q", text: "T")])
        runner.setDraftComments(id, key: gate, [])
        XCTAssertNil(runner.run(id)?.executions[gate]?.draftComments, "no comments is nil, not an empty list")
    }

    func testApproveDiscardsDraftComments() async throws {
        let (runner, _, _, _, id) = try await atGate()
        runner.setDraftComments(id, key: gate, [GateComment(artifact: "requirements", quote: "Req", text: "More")])
        XCTAssertTrue(runner.approve(id, key: gate))
        XCTAssertNil(runner.run(id)?.executions[gate]?.draftComments)
    }
}
