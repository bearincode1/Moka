import XCTest
import AppKit
import CryptoKit
@testable import IDEmWorkflows

@MainActor
final class RunViewTests: XCTestCase {
    private var root: URL!
    private var worktree: URL!
    private var store: WorkflowStore!
    private let anchor = UUID()

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("wfrunview-\(UUID().uuidString)")
        worktree = root.appendingPathComponent("worktree")
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        store = WorkflowStore(directory: root.appendingPathComponent("store"))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// requirements, then design-loop (×2: design-draft, design-review): pass 1 asked for changes, pass 2 approved.
    private func designRun(status: RunStatus = .completed) -> WorkflowRun {
        let loop = WorkflowNode.loop(RepeatNode(
            id: "design-loop", steps: [step("design-draft", role: "designer"), step("design-review", role: "design-reviewer")],
            maxIterations: 2))
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        func done(_ key: String, _ node: String, verdict: Verdict? = nil, pass: Int? = nil) -> (String, NodeExecution) {
            (key, NodeExecution(key: key, nodeID: node, state: .done, startedAt: t.addingTimeInterval(-120),
                                endedAt: t.addingTimeInterval(-60), verdict: verdict, pass: pass))
        }
        return WorkflowRun(
            title: "Coupon codes", slug: "coupon-codes", recipe: recipe(step("requirements", role: "spec-writer"), loop),
            recipeText: "", recipeScope: .project, inputs: [:],
            agents: ["spec-writer": ResolvedAgent(profileID: "claude", model: "Opus", warning: nil)],
            baseCommit: "a1b2c3d4e5f6a7b8", branch: "wf/coupon-codes", worktree: worktree.path, anchorSession: anchor,
            createdAt: t, updatedAt: t, status: status,
            executions: Dictionary(uniqueKeysWithValues: [
                done("requirements", "requirements"),
                done("design-loop", "design-loop", pass: 2),
                done("design-loop[1]/design-draft", "design-draft"),
                done("design-loop[1]/design-review", "design-review", verdict: .changesRequested),
                done("design-loop[2]/design-draft", "design-draft"),
                done("design-loop[2]/design-review", "design-review", verdict: .approved),
            ]))
    }

    private func runner(_ runs: [WorkflowRun]) throws -> WorkflowRunner {
        for r in runs { try store.save(r) }
        return makeRunner(store: store, host: FakeSessionHost(workspaceRoot: root.appendingPathComponent("ws")))
    }

    private func row(_ view: RunView, _ title: String) -> String? {
        view.outline.rowTexts.first { $0.trimmingCharacters(in: .whitespaces).dropFirst(2).hasPrefix(title) }
    }

    func testOutlineShowsStateGlyphsBadgesAndVerdicts() throws {
        let run = designRun()
        let runner = try runner([run])
        let view = RunView(runner: runner, runID: run.id, git: FakeGit())

        XCTAssertEqual(view.outline.rowTexts.count, 4)
        let loopRow = try XCTUnwrap(row(view, "design-loop"))
        XCTAssertTrue(loopRow.hasPrefix("✓ design-loop"), loopRow)
        XCTAssertTrue(loopRow.contains("loop ×2"), loopRow)
        XCTAssertTrue(loopRow.contains("pass 2 of 2"), loopRow)
        let reviewRow = try XCTUnwrap(row(view, "design-review"))
        XCTAssertTrue(reviewRow.hasPrefix("  ✓ design-review"), "indented under its loop: \(reviewRow)")
        XCTAssertTrue(reviewRow.contains("design-reviewer"), reviewRow)
        XCTAssertTrue(reviewRow.hasSuffix("Approved  1 min"), "verdict, then duration, on the right: \(reviewRow)")
        let requirements = try XCTUnwrap(row(view, "requirements"))
        XCTAssertTrue(requirements.contains("spec-writer · Opus"), "role and agent: \(requirements)")

        // Live: the run moves on, the row follows and the selection stays.
        view.select(node: "design-review")
        runner.update(run.id) { r in
            r.status = .running
            r.executions["design-loop[2]/design-review"]?.state = .running
            r.executions["design-loop[2]/design-review"]?.verdict = nil
        }
        XCTAssertTrue(try XCTUnwrap(row(view, "design-review")).hasPrefix("  ◐ design-review"))
        XCTAssertFalse(try XCTUnwrap(row(view, "design-review")).contains("Approved"))
        XCTAssertEqual(view.outline.selectedNodeID, "design-review")

        // Parallel badges: "parallel", and the join policy when it is not `all`.
        let parallel = WorkflowNode.parallel(ParallelNode(id: "reviews", branches: [step("a"), step("b")], joinPolicy: .any))
        let outline = RecipeOutlineView(recipe: recipe(parallel), mode: .edit)
        XCTAssertEqual(outline.rowTexts, ["• reviews  parallel  any", "  • a  coder", "  • b  coder"])
        outline.update(recipe: recipe(.parallel(ParallelNode(id: "reviews", branches: [step("a")]))), mode: .edit)
        XCTAssertEqual(outline.rowTexts, ["• reviews  parallel", "  • a  coder"])
    }

    func testPassSelectorShowsEarlierPass() throws {
        let run = designRun()
        let runner = try runner([run])
        let view = RunView(runner: runner, runID: run.id, git: FakeGit())
        XCTAssertEqual(view.outline.passChoices(forRepeat: "design-loop"), ["pass 1 of 2", "pass 2 of 2"])
        XCTAssertTrue(try XCTUnwrap(row(view, "design-review")).contains("Approved"))

        view.select(node: "design-review")
        view.outline.choosePass(1, forRepeat: "design-loop")
        XCTAssertEqual(view.outline.selectedPass["design-loop"], 1)
        let earlier = try XCTUnwrap(row(view, "design-review"))
        XCTAssertTrue(earlier.contains("Changes requested"), earlier)
        XCTAssertTrue(try XCTUnwrap(row(view, "design-loop")).contains("pass 1 of 2"))
        XCTAssertEqual(view.shownExecutionKey, "design-loop[1]/design-review", "the detail follows the pass")

        // An update keeps the pass the user chose.
        runner.update(run.id) { $0.events.append(RunEvent(at: Date(), text: "x", level: "info")) }
        XCTAssertTrue(try XCTUnwrap(row(view, "design-review")).contains("Changes requested"))

        // A loop that ran once has no pass selector.
        var once = designRun()
        once.executions = once.executions.filter { !$0.key.hasPrefix("design-loop[2]") }
        once.executions["design-loop"]?.pass = 1
        let single = RunView(runner: try self.runner([once]), runID: once.id, git: FakeGit())
        XCTAssertEqual(single.outline.passChoices(forRepeat: "design-loop"), [])
    }

    func testHeaderButtonsPerStatus() throws {
        let run = designRun()
        let runner = try runner([run])
        runner.update(run.id) { $0.status = .running } // a run saved running is interrupted when the runner loads it
        let view = RunView(runner: runner, runID: run.id, git: FakeGit())
        XCTAssertEqual(view.headerTitle, "test · Coupon codes")
        XCTAssertEqual(view.headerDetail, "3 steps · base a1b2c3d · wf/coupon-codes")
        XCTAssertEqual(view.statusPill, "◐ Running")

        let expected: [(RunStatus, [String])] = [
            (.running, ["Pause", "Stop"]),
            (.needsUser(.sessionWaiting), ["Pause", "Stop"]),
            (.paused(nil), ["Resume", "Stop"]),
            (.stopped, ["Resume"]),
            (.failed("boom"), ["Retry"]),
            (.completed, ["Finish…"]),
            (.finished("Merged"), []),
        ]
        for (status, titles) in expected {
            runner.update(run.id) { $0.status = status }
            XCTAssertEqual(view.headerButtonTitles, titles, "\(status)")
            XCTAssertTrue(view.canDelete, "delete is always offered")
        }
        XCTAssertEqual(view.statusPill, "✓ Finished")
    }

    func testSpecStripMarksApprovedAndChangedArtifacts() throws {
        // Paths come from the recipe's declarations, rendered with the run's values; a loop's uses its latest pass.
        let loop = WorkflowNode.loop(RepeatNode(
            id: "design-loop", steps: [step("design", artifacts: ["design": "{{run.dir}}/design-{{loop.iteration}}.md"])],
            maxIterations: 3))
        var run = designRun()
        run.recipe = recipe(step("requirements", artifacts: ["requirements": "{{run.dir}}/requirements.md",
                                                             "tasks": "{{run.dir}}/tasks.md",
                                                             "notes": "{{run.dir}}/notes.md"]), loop)
        run.executions = [
            "design-loop": NodeExecution(key: "design-loop", nodeID: "design-loop", state: .done, pass: 2),
            "design-loop[1]/design": NodeExecution(key: "design-loop[1]/design", nodeID: "design", state: .done),
            "design-loop[2]/design": NodeExecution(key: "design-loop[2]/design", nodeID: "design", state: .done),
        ]
        let dir = worktree.appendingPathComponent(".idem/specs/coupon-codes")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func write(_ name: String, _ text: String) throws {
            try text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        func hash(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
        try write("requirements.md", "# Requirements v2")
        try write("design-2.md", "# Design, edited after approval")
        try write("design-1.md", "# Design of pass 1")
        try write("tasks.md", "# Tasks")
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        run.approvals = [
            ApprovalRecord(artifact: "requirements", sha256: hash("# Requirements v1"), revision: 1, approvedAt: t),
            ApprovalRecord(artifact: "requirements", sha256: hash("# Requirements v2"), revision: 2, approvedAt: t),
            ApprovalRecord(artifact: "design", sha256: hash("# Design of pass 1"), revision: 1, approvedAt: t),
            ApprovalRecord(artifact: "notes", sha256: hash("# Notes"), revision: 1, approvedAt: t),
        ]
        let runner = try runner([run])
        let view = RunView(runner: runner, runID: run.id, git: FakeGit())

        XCTAssertEqual(view.specStripTexts, [
            "notes ✓ changed since approval",         // approved, but the file is gone
            "requirements ✓",                         // the latest revision matches the file
            "tasks",                                  // not approved
            "design ✓ changed since approval",        // design-2.md differs from what was approved
        ])

        // The file changes back: the strip follows on the next update.
        try write("design-2.md", "# Design of pass 1")
        runner.update(run.id) { $0.events.append(RunEvent(at: t, text: "x", level: "info")) }
        XCTAssertEqual(view.specStripTexts.last, "design ✓")

        // A run without artifacts has no strip.
        let plain = designRun()
        let other = RunView(runner: try self.runner([plain]), runID: plain.id, git: FakeGit())
        XCTAssertEqual(other.specStripTexts, [])
        XCTAssertTrue(other.specStripHidden)
    }

    func testSpecStripUsesTheRunnersCheck() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(
            step("requirements", role: "spec-writer", artifacts: ["requirements": "{{run.dir}}/requirements.md"]),
            .approval(ApprovalNode(id: "approve-spec", artifacts: ["requirements"], reviseStep: "requirements")))))
        await settle()
        host.complete(host.starts[0].id, "# Req"); await settle()
        runner.approve(id, key: "approve-spec"); await settle()
        let view = RunView(runner: runner, runID: id, git: FakeGit())
        XCTAssertEqual(view.specStripTexts, ["requirements ✓"])
        let file = try XCTUnwrap(runner.run(id)?.worktree) + "/.idem/specs/my-run/requirements.md"
        try FileManager.default.removeItem(atPath: file)
        XCTAssertTrue(runner.artifactChangedSinceApproval(id, artifact: "requirements"))
        runner.update(id) { $0.events.append(RunEvent(at: Date(), text: "x", level: "info")) }
        XCTAssertEqual(view.specStripTexts, ["requirements ✓ changed since approval"], "a missing approved file has changed")
    }

    func testGateInParallelIsAnsweredOnceSiblingsSettle() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(
            step("requirements", role: "spec-writer", artifacts: ["requirements": "{{run.dir}}/requirements.md"]),
            .parallel(ParallelNode(id: "p", branches: [
                .approval(ApprovalNode(id: "approve-spec", artifacts: ["requirements"], reviseStep: "requirements")),
                step("check", role: "reviewer"),
            ])))))
        await settle()
        host.complete(host.starts[0].id, "# Req"); await settle()
        let view = RunView(runner: runner, runID: id, git: FakeGit())
        view.select(node: "approve-spec")
        let detail = try XCTUnwrap(view.detailView as? ApprovalDetailView)
        XCTAssertEqual(detail.key, "p/approve-spec")
        XCTAssertFalse(detail.approveEnabled, "a sibling still runs")
        detail.setComment("More detail")
        XCTAssertFalse(detail.requestChangesEnabled)
        XCTAssertEqual(detail.stateText, "Waiting for the other branches to finish before you can answer.")
        detail.tapRequestChanges()
        XCTAssertEqual(detail.commentText, "More detail", "a rejected request keeps the comment")
        XCTAssertNil(runner.run(id)?.executions["p/approve-spec"]?.pendingFeedback)

        host.complete(host.starts[1].id, "ok"); await settle()
        XCTAssertTrue(detail.approveEnabled)
        XCTAssertTrue(detail.requestChangesEnabled)
        detail.tapRequestChanges()
        XCTAssertEqual(detail.commentText, "")
        XCTAssertEqual(runner.run(id)?.executions["p/approve-spec"]?.pendingFeedback, "More detail")
    }

    func testApprovalDetailAndSpecStripOpenTheGate() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(
            step("requirements", role: "spec-writer", artifacts: ["requirements": "{{run.dir}}/requirements.md"]),
            step("notes", role: "spec-writer", artifacts: ["notes": "{{run.dir}}/notes.md"]),
            .approval(ApprovalNode(id: "approve-spec", artifacts: ["requirements"], reviseStep: "requirements")))))
        await settle()
        host.complete(host.starts[0].id, "# Req v1"); await settle()
        host.complete(host.starts[1].id, "# Notes"); await settle()
        let dir = try XCTUnwrap(runner.run(id)?.worktree) + "/.idem/specs/my-run"
        let view = RunView(runner: runner, runID: id, git: FakeGit())
        var opened: [String] = []
        view.onOpenFile = { path, line in opened.append("\(path):\(line)") }

        // An artifact a gate lists opens the gate.
        view.tapArtifact("requirements")
        XCTAssertEqual(view.outline.selectedNodeID, "approve-spec")
        let detail = try XCTUnwrap(view.detailView as? ApprovalDetailView)
        XCTAssertEqual(detail.selectedArtifact, "requirements")
        XCTAssertTrue(detail.shownText.contains("Req v1"))
        XCTAssertEqual(detail.revisionTitles, ["Current file", "r1"])
        XCTAssertTrue(detail.approveEnabled)
        XCTAssertFalse(detail.requestChangesEnabled, "no comment yet")
        detail.setComment("  ")
        XCTAssertFalse(detail.requestChangesEnabled)
        detail.tapOpenInEditor()
        XCTAssertEqual(opened, ["\(dir)/requirements.md:1"])

        // The current file and the stored revision.
        try "# Req edited".write(toFile: dir + "/requirements.md", atomically: true, encoding: .utf8)
        detail.selectRevision("r1")
        XCTAssertTrue(detail.shownText.contains("Req v1"))
        detail.selectRevision("Current file")
        XCTAssertTrue(detail.shownText.contains("Req edited"))

        detail.setComment("Add error cases")
        XCTAssertTrue(detail.requestChangesEnabled)
        detail.tapRequestChanges()
        XCTAssertEqual(runner.run(id)?.executions["approve-spec"]?.pendingFeedback, "Add error cases")
        XCTAssertFalse(detail.approveEnabled, "not while revising")
        XCTAssertFalse(detail.requestChangesEnabled)
        await settle()
        host.complete(host.starts[0].id, "# Req v2"); await settle()
        XCTAssertTrue(view.detailView === detail)
        XCTAssertEqual(detail.revisionTitles, ["Current file", "r2", "r1"])
        XCTAssertTrue(detail.shownText.contains("Req v2"))
        XCTAssertTrue(detail.approveEnabled)
        detail.tapApprove()
        XCTAssertEqual(runner.run(id)?.executions["approve-spec"]?.state, .done)
        XCTAssertFalse(detail.approveEnabled)
        XCTAssertEqual(view.specStripTexts, ["requirements ✓", "notes"])

        // An artifact no gate lists is previewed.
        view.tapArtifact("notes")
        XCTAssertEqual(view.previewedArtifact, "notes")
        XCTAssertEqual(view.outline.selectedNodeID, "approve-spec")
        let preview = ArtifactPreviewView(name: "notes", url: URL(fileURLWithPath: dir + "/notes.md"))
        preview.onOpenFile = { path, line in opened.append("\(path):\(line)") }
        XCTAssertTrue(preview.shownText.contains("Notes"))
        preview.tapOpenInEditor()
        XCTAssertEqual(opened.last, "\(dir)/notes.md:1")
    }

    func testStepDetailShowsOutputAndPromptFromStore() async throws {
        var run = designRun()
        let session = UUID()
        run.executions["design-loop[2]/design-review"]?.sessionID = session
        run.executions["design-loop[2]/design-review"]?.hasOutput = true
        let runner = try runner([run])
        try store.writeOutput("# Review\n\nAll **good**.\n\nVERDICT: APPROVED", run: run.id, key: "design-loop[2]/design-review")
        try store.writePrompt("Review the design.\n{{exactly as sent}}", run: run.id, key: "design-loop[2]/design-review")
        XCTAssertEqual(runner.prompt(run.id, key: "design-loop[2]/design-review"), "Review the design.\n{{exactly as sent}}")
        let git = FakeGit()
        git.changes = [WorkflowChangedFile(status: "M", path: "Sources/Cart.swift", additions: 3, deletions: 1)]
        let view = RunView(runner: runner, runID: run.id, git: git)
        var transcripts: [UUID] = []
        view.makeSessionView = { id in transcripts.append(id); return NSView() }
        var opened: [UUID] = []
        view.onOpenSession = { opened.append($0) }

        view.select(node: "design-review")
        let detail = try XCTUnwrap(view.detailView as? StepDetailView)
        XCTAssertEqual(detail.tabTitles, ["Output", "Prompt", "Transcript", "Files"])
        XCTAssertEqual(detail.caption, "design-review · pass 2")
        XCTAssertTrue(detail.shownOutput.contains("All good."), "rendered Markdown, not the source: \(detail.shownOutput)")
        XCTAssertFalse(detail.shownOutput.contains("**"))
        XCTAssertEqual(detail.shownPrompt, "Review the design.\n{{exactly as sent}}")
        XCTAssertTrue(detail.promptFont?.isFixedPitch == true, "the prompt is monospaced")

        detail.selectTab(2)
        XCTAssertEqual(transcripts, [session])
        XCTAssertNotNil(detail.shownSessionView)
        detail.tapOpenInAgents()
        XCTAssertEqual(opened, [session])

        detail.selectTab(3)
        for _ in 0..<50 where detail.changedFiles.isEmpty { await settle() }
        XCTAssertEqual(detail.changedFiles, ["Sources/Cart.swift"])

        // Pass 1's output, through the pass selector; an update in between keeps the detail as it is.
        try store.writeOutput("Pass one: needs work", run: run.id, key: "design-loop[1]/design-review")
        runner.update(run.id) { $0.executions["design-loop[1]/design-review"]?.hasOutput = true }
        XCTAssertTrue(view.detailView === detail)
        XCTAssertEqual(detail.selectedTab, 3)
        view.outline.choosePass(1, forRepeat: "design-loop")
        let first = try XCTUnwrap(view.detailView as? StepDetailView)
        first.selectTab(0)
        XCTAssertTrue(first.shownOutput.contains("Pass one: needs work"))

        // A session waiting for the user: its text and Open session.
        runner.update(run.id) { r in
            r.status = .needsUser(.sessionWaiting)
            r.executions["design-loop[1]/design-review"]?.state = .needsUser
            r.executions["design-loop[1]/design-review"]?.needs = .sessionWaiting
            r.executions["design-loop[1]/design-review"]?.sessionID = session
        }
        let waiting = try XCTUnwrap(view.detailView as? SessionWaitingView)
        XCTAssertTrue(waiting.message.contains("design-review"), waiting.message)
        waiting.tapOpenSession()
        XCTAssertEqual(opened, [session, session])
    }

    func testFinishCallsBackWithAnchorSession() throws {
        let run = designRun()
        let runner = try runner([run])
        let view = RunView(runner: runner, runID: run.id, git: FakeGit())
        var finished: [UUID] = []
        view.onFinish = { finished.append($0) }
        view.tapHeaderButton("Finish…")
        XCTAssertEqual(finished, [anchor])

        // The controls act on the run.
        runner.update(run.id) { $0.status = .paused(nil) }
        view.tapHeaderButton("Stop")
        XCTAssertEqual(runner.run(run.id)?.status, .stopped)
    }

    func testDeleteRemovesTheRunThenItsWorktree() async throws {
        let run = designRun()
        let kept = designRun()
        let runner = try runner([run, kept])
        let view = RunView(runner: runner, runID: run.id, git: FakeGit())
        var removed: [(UUID, Bool)] = []
        view.onDeleteWorktree = { removed.append(($0, runner.run(run.id) == nil)) }

        // No: only the run goes.
        let keep = RunView(runner: runner, runID: kept.id, git: FakeGit())
        keep.onDeleteWorktree = { removed.append(($0, false)) }
        keep.confirmDelete = { $0(false) }
        keep.tapDelete()
        for _ in 0..<50 where runner.run(kept.id) != nil { await settle() }
        XCTAssertNil(runner.run(kept.id))
        XCTAssertTrue(removed.isEmpty)

        // Yes: the run first, then its worktree and branch through the app.
        view.confirmDelete = { $0(true) }
        view.tapDelete()
        for _ in 0..<50 where removed.isEmpty { await settle() }
        XCTAssertNil(runner.run(run.id))
        XCTAssertEqual(removed.map(\.0), [anchor])
        XCTAssertEqual(removed.first?.1, true, "the run is deleted before its worktree")
    }

    func testDeleteRunsOnceWhileItIsUnderWay() async throws {
        let run = designRun()
        for r in [run] { try store.save(r) }
        let git = FakeGit()
        let runner = makeRunner(store: store, host: FakeSessionHost(workspaceRoot: root.appendingPathComponent("ws")), git: git)
        await settle() // the relaunched runner restores the finished run's write permission first
        git.setWritableCalls.removeAll()
        git.holdSetWritable = true
        let view = RunView(runner: runner, runID: run.id, git: git)
        var confirmations = 0
        var removed: [UUID] = []
        view.confirmDelete = { confirmations += 1; $0(true) }
        view.onDeleteWorktree = { removed.append($0) }

        view.tapDelete()
        for _ in 0..<50 where git.pendingSetWritable.isEmpty { await settle() }
        XCTAssertEqual(git.pendingSetWritable.count, 1, "the deletion waits on making the worktree writable")
        XCTAssertFalse(view.canDelete, "delete is disabled while the run is being deleted")
        view.tapDelete()
        await settle()
        XCTAssertEqual(confirmations, 1, "a second tap asks nothing")

        git.releaseSetWritable()
        for _ in 0..<50 where removed.isEmpty { await settle() }
        XCTAssertNil(runner.run(run.id))
        XCTAssertEqual(removed, [anchor])
        XCTAssertEqual(git.setWritableCalls.count, 1, "the run is deleted once")
    }

    func testActivityShowsEventsInFlowsStyle() throws {
        var run = designRun()
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        run.events = [RunEvent(at: t, text: "● requirements started · claude Opus", level: "info"),
                      RunEvent(at: t, text: "└ requirements done · approved", level: "ok")]
        let runner = try runner([run])
        let view = RunView(runner: runner, runID: run.id, git: FakeGit())
        let lines = view.activityText.components(separatedBy: "\n").filter { !$0.isEmpty }
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].hasSuffix("●  requirements started · claude Opus"), lines[0])
        XCTAssertTrue(lines[1].hasSuffix("  └ requirements done · approved"), lines[1])
        runner.update(run.id) { $0.events.append(RunEvent(at: t, text: "✓ Run completed", level: "ok")) }
        XCTAssertTrue(view.activityText.hasSuffix("✓ Run completed"))
    }
}
