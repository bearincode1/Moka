import XCTest
import MokaCore
import AppKit
import CryptoKit
import MokaAgents
import MokaCodeReview
import MokaTasks
@testable import MokaWorkflows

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

    func testWorktreeButtonStates() throws {
        var waiting = designRun()
        waiting.worktree = nil
        let here = designRun()
        let runner = try runner([waiting, here])
        let none = RunView(runner: runner, runID: waiting.id, git: FakeGit())
        XCTAssertFalse(none.worktreeButton.isEnabled)
        XCTAssertEqual(none.worktreeButton.toolTip, "The worktree has not been created yet (wf/coupon-codes)")

        let view = RunView(runner: runner, runID: here.id, git: FakeGit())
        XCTAssertTrue(view.worktreeButton.isEnabled)
        XCTAssertEqual(view.worktreeButton.title, "", "icon alone in a narrow header")
        XCTAssertTrue(view.worktreeButton.toolTip?.contains("wf/coupon-codes") == true)
        view.setFrameSize(NSSize(width: 1100, height: 600))
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(view.worktreeButton.title, "Switch to Worktree")
        view.currentWorktree = worktree.path
        XCTAssertEqual(view.worktreeButton.title, "Current Worktree")
        XCTAssertEqual(view.worktreeButton.symbol, "checkmark")

        try FileManager.default.removeItem(at: worktree)
        view.currentWorktree = nil
        XCTAssertFalse(view.worktreeButton.isEnabled)
        XCTAssertEqual(view.worktreeButton.toolTip, "The worktree was removed (wf/coupon-codes)")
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

    func testProvenanceRowShowsTaskAndGitAndLinksTheKey() throws {
        var run = designRun()
        run.taskOrigin = TaskOrigin(source: .jira, key: "ABC-12", url: URL(string: "https://example.atlassian.net/browse/ABC-12"),
                                    title: "Fix login")
        let view = RunView(runner: try runner([run]), runID: run.id, git: FakeGit())
        XCTAssertEqual(view.provenanceText, "Jira ABC-12 · Fix login   ⎇ wf/coupon-codes @ a1b2c3d")
        XCTAssertEqual(view.taskLinkURL, URL(string: "https://example.atlassian.net/browse/ABC-12"))
        XCTAssertEqual(view.headerDetail, "3 steps", "the task is not repeated in the detail line")
    }

    func testLocalTaskWithoutURLIsPlainText() throws {
        var run = designRun()
        run.taskOrigin = TaskOrigin(source: .local, key: "LOC-3", url: nil, title: "Tidy cart")
        let view = RunView(runner: try runner([run]), runID: run.id, git: FakeGit())
        XCTAssertEqual(view.provenanceText, "Task LOC-3 · Tidy cart   ⎇ wf/coupon-codes @ a1b2c3d")
        XCTAssertNil(view.taskLinkURL)
    }

    func testOnlyWebURLsAreLinked() throws {
        var run = designRun()
        run.taskOrigin = TaskOrigin(source: .jira, key: "ABC-12", url: URL(string: "moka://tasks/ABC-12"), title: "Fix login")
        XCTAssertNil(RunView(runner: try runner([run]), runID: run.id, git: FakeGit()).taskLinkURL, "a non-http scheme")
        run.taskOrigin?.url = URL(string: "HTTPS://example.atlassian.net/browse/ABC-12")
        XCTAssertNotNil(RunView(runner: try runner([run]), runID: run.id, git: FakeGit()).taskLinkURL, "https in any case")
    }

    func testProvenanceWithoutTitleOrBranch() throws {
        var run = designRun()
        run.taskOrigin = TaskOrigin(source: .jira, key: "ABC-12", url: nil, title: "")
        run.branch = nil
        let view = RunView(runner: try runner([run]), runID: run.id, git: FakeGit())
        XCTAssertEqual(view.provenanceText, "Jira ABC-12   base a1b2c3d", "no empty branch placeholder")
    }

    func testHeaderButtonsPerStatus() throws {
        let run = designRun()
        let runner = try runner([run])
        runner.update(run.id) { $0.status = .running } // a run saved running is interrupted when the runner loads it
        let view = RunView(runner: runner, runID: run.id, git: FakeGit())
        XCTAssertEqual(view.headerTitle, "test · Coupon codes")
        XCTAssertEqual(view.headerDetail, "3 steps")
        XCTAssertEqual(view.provenanceText, "Started without a task   ⎇ wf/coupon-codes @ a1b2c3d")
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

    func testRunStatusInReviewCoding() throws {
        let url = "https://github.com/o/r/pull/3"
        let data = try JSONEncoder().encode(RunStatus.inReview(url))
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains(#""kind":"inReview""#))
        XCTAssertEqual(try JSONDecoder().decode(RunStatus.self, from: data), .inReview(url))
        // A store written before in-review existed still decodes.
        XCTAssertEqual(try JSONDecoder().decode(RunStatus.self, from: Data(#"{"kind":"finished","value":"Merged"}"#.utf8)), .finished("Merged"))
    }

    func testRunViewInReview() async throws {
        let url = "https://github.com/o/r/pull/3"
        let run = designRun()
        let runner = try runner([run])
        let view = RunView(runner: runner, runID: run.id, git: FakeGit())
        var opened: [URL] = []
        view.onOpenURL = { opened.append($0) }
        runner.markInReview(run.id, url: url)
        XCTAssertEqual(runner.run(run.id)?.status, .inReview(url))
        XCTAssertEqual(view.statusPill, "\(WorkflowStyle.glyph(for: .inReview(url))) In review")
        XCTAssertNotEqual(WorkflowStyle.glyph(for: .inReview(url)), WorkflowStyle.glyph(for: .completed))
        XCTAssertEqual(view.headerButtonTitles, ["Open PR"])
        view.tapHeaderButton("Open PR")
        XCTAssertEqual(opened, [URL(string: url)!])
        XCTAssertTrue(view.activityText.contains("In review · \(url)"), view.activityText)
        XCTAssertEqual(WorkflowStyle.statusText(runner.run(run.id)!), "In review · \(url)")
        // A second push changes nothing; the merge finishes it.
        runner.markInReview(run.id, url: url)
        XCTAssertEqual(runner.run(run.id)?.events.filter { $0.text.contains("In review") }.count, 1)
        runner.markFinished(run.id, outcome: "Merged")
        XCTAssertEqual(runner.run(run.id)?.status, .finished("Merged"))
        runner.markInReview(run.id, url: url)
        XCTAssertEqual(runner.run(run.id)?.status, .finished("Merged"), "ignored once finished")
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
        let dir = worktree.appendingPathComponent(".moka/specs/coupon-codes")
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
        let file = try XCTUnwrap(runner.run(id)?.worktree) + "/.moka/specs/my-run/requirements.md"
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
        XCTAssertEqual(detail.stateText, "Waiting for the other branches to finish.")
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
        let dir = try XCTUnwrap(runner.run(id)?.worktree) + "/.moka/specs/my-run"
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
        XCTAssertEqual(detail.changesForTesting.fileCount, 1)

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

    func testFinishMakesTheWorktreeWritableThenCallsBackWithAnchorSession() async throws {
        var run = designRun()
        run.worktreeProtected = true // the run ended read-only and its restore failed
        try store.save(run)
        let git = FakeGit()
        git.setWritableFailure = "chmod failed" // the relaunch's restore fails too
        let runner = makeRunner(store: store, host: FakeSessionHost(workspaceRoot: root.appendingPathComponent("ws")), git: git)
        await settle()
        git.setWritableFailure = nil
        git.writable[worktree.path] = false
        let view = RunView(runner: runner, runID: run.id, git: git)
        var finished: [(UUID, Bool?)] = []
        view.onFinish = { finished.append(($0, git.writable[self.worktree.path])) }
        view.tapHeaderButton("Finish…")
        for _ in 0..<50 where finished.isEmpty { await settle() }
        XCTAssertEqual(finished.map(\.0), [anchor])
        XCTAssertEqual(finished.first?.1, true, "the worktree is writable before the finish sheet opens")
        XCTAssertEqual(runner.run(run.id)?.worktreeProtected, false)

        // The controls act on the run.
        runner.update(run.id) { $0.status = .paused(nil) }
        view.tapHeaderButton("Stop")
        XCTAssertEqual(runner.run(run.id)?.status, .stopped)
    }

    func testDeleteRemovesTheRunThenHandsOverItsSessions() async throws {
        let (s1, s2, s3) = (UUID(), UUID(), UUID())
        var run = designRun()
        run.executions["requirements"]?.sessionID = s1
        run.executions["design-loop[1]/design-draft"]?.sessionID = s2
        run.executions["design-loop[2]/design-draft"]?.sessionID = s2
        run.stepSessions = ["design-review": s3]
        let kept = designRun()
        for r in [run, kept] { try store.save(r) }
        let host = FakeSessionHost(workspaceRoot: root.appendingPathComponent("ws"))
        let runner = makeRunner(store: store, host: host)
        let view = RunView(runner: runner, runID: run.id, git: FakeGit())
        var deleted: [(WorkflowRunDeletion, Bool)] = []
        view.onDeleted = { deleted.append(($0, runner.run(run.id) == nil)) }

        // Run only: the run and its sessions go, its anchor (with the worktree) stays.
        let keep = RunView(runner: runner, runID: kept.id, git: FakeGit())
        keep.onDeleted = { deleted.append(($0, true)) }
        keep.confirmDelete = { $0(false) }
        keep.tapDelete()
        for _ in 0..<50 where deleted.isEmpty { await settle() }
        XCTAssertNil(runner.run(kept.id))
        XCTAssertEqual(deleted.map(\.0), [WorkflowRunDeletion(anchor: anchor, sessions: [], removeWorktree: false)])

        // Run and worktree: the run first, then its sessions, anchor, worktree and branch through the app.
        deleted = []
        view.confirmDelete = { $0(true) }
        view.tapDelete()
        for _ in 0..<50 where deleted.isEmpty { await settle() }
        XCTAssertNil(runner.run(run.id))
        let owned = [s1, s2, s3].sorted { $0.uuidString < $1.uuidString }
        XCTAssertEqual(deleted.map(\.0), [WorkflowRunDeletion(anchor: anchor, sessions: owned, removeWorktree: true)])
        XCTAssertEqual(deleted.first?.1, true, "the run is deleted before its sessions and worktree")
        XCTAssertEqual(host.forgotten.last, owned, "the host forgets the deleted run's sessions")
    }

    func testRunCostAddsUpItsSessionsAndShowsInTheHeader() throws {
        let (s1, s2, s3) = (UUID(), UUID(), UUID())
        var run = designRun()
        run.executions["requirements"]?.sessionID = s1
        run.executions["design-loop[1]/design-draft"]?.sessionID = s2
        run.executions["design-loop[2]/design-draft"]?.sessionID = s2
        run.stepSessions = ["design-review": s3]
        try store.save(run)
        let host = FakeSessionHost(workspaceRoot: root.appendingPathComponent("ws"))
        let runner = makeRunner(store: store, host: host)

        // No session reports a cost: nothing to show.
        XCTAssertNil(runner.cost(run.id))
        var view = RunView(runner: runner, runID: run.id, git: FakeGit())
        XCTAssertFalse(view.headerDetail.contains("$"))

        // s2 is counted once although two executions used it; the anchor counts too; s3 reports none.
        host.costs = [s1: 0.15, s2: 0.25, anchor: 0.02]
        let cost = try XCTUnwrap(runner.cost(run.id))
        XCTAssertEqual(cost.usd, 0.42, accuracy: 0.0001)
        XCTAssertFalse(cost.complete, "s3 reported no cost")
        view = RunView(runner: runner, runID: run.id, git: FakeGit())
        XCTAssertTrue(view.headerDetail.hasSuffix(" · ≥ $0.42"), view.headerDetail)

        host.costs[s3] = 0.08
        XCTAssertEqual(runner.cost(run.id)?.complete, true)
        view = RunView(runner: runner, runID: run.id, git: FakeGit())
        XCTAssertTrue(view.headerDetail.hasSuffix(" · $0.50"), view.headerDetail)
    }

    /// Tokens per step, as Flows showed per stage: a step's sessions add up; a session that
    /// reports no counts makes its step unavailable and the total partial.
    func testRunTokensPerStepAndInTheHeader() throws {
        let (s1, s2, s3) = (UUID(), UUID(), UUID())
        var run = designRun()
        run.executions["requirements"]?.sessionID = s1
        run.executions["design-loop[1]/design-draft"]?.sessionID = s2
        run.executions["design-loop[2]/design-draft"]?.sessionID = s2
        run.stepSessions = ["design-review": s3]
        try store.save(run)
        let host = FakeSessionHost(workspaceRoot: root.appendingPathComponent("ws"))
        let runner = makeRunner(store: store, host: host)
        var view = RunView(runner: runner, runID: run.id, git: FakeGit())
        XCTAssertFalse(view.headerDetail.contains("tokens"), "no session reports tokens yet")
        XCTAssertTrue(view.usageText.isEmpty)

        host.tokens = [s1: TokenUsage(input: 1100, output: 250),
                       s2: TokenUsage(input: 5000, output: 1000), anchor: TokenUsage(input: 9, output: 9)]
        let usage = try XCTUnwrap(runner.usage(run.id))
        XCTAssertEqual(usage.steps.map(\.nodeID), ["requirements", "design-draft", "design-review"])
        XCTAssertEqual(usage.steps.map { $0.usage.tokens.total }, [1350, 6000, 0])
        XCTAssertTrue(usage.steps[2].usage.isUnavailable)
        XCTAssertEqual(usage.total.tokens.total, 7350, "the anchor is not counted")
        XCTAssertTrue(usage.total.isPartial)
        view = RunView(runner: runner, runID: run.id, git: FakeGit())
        XCTAssertTrue(view.headerDetail.hasSuffix(" · ≥ 7,350 tokens"), view.headerDetail)
        XCTAssertEqual(view.usageText, "requirements 1,350  ·  design-draft 6,000  ·  design-review Unavailable  ·  Total 7,350 (partial)")

        host.tokens[s3] = TokenUsage(input: 400, output: 100)
        view = RunView(runner: runner, runID: run.id, git: FakeGit())
        XCTAssertTrue(view.headerDetail.hasSuffix(" · 7,850 tokens"), view.headerDetail)
        XCTAssertTrue(view.usageText.hasSuffix("Total 7,850"), view.usageText)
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
        view.onDeleted = { if let anchor = $0.anchor, $0.removeWorktree { removed.append(anchor) } }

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

    // MARK: - Every node kind

    /// A finished run of `nodes`, saved for a runner to load.
    private func storedRun(_ nodes: WorkflowNode..., agents: [String: ResolvedAgent] = [:]) -> WorkflowRun {
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        let recipe = WorkflowRecipe(version: 1, name: "test", description: nil, inputs: [:], steps: nodes)
        return WorkflowRun(title: "Stored", slug: "stored", recipe: recipe, recipeText: "", recipeScope: .project,
                           inputs: [:], agents: agents, baseCommit: "a1b2c3d", worktree: worktree.path, createdAt: t,
                           updatedAt: t, status: .completed)
    }

    /// code-loop: code, then code-review, until code-review approves.
    private func codeLoop(max: Int = 3) -> WorkflowNode {
        .loop(RepeatNode(id: "code-loop", steps: [step("code"), step("code-review", role: "reviewer")], maxIterations: max,
                         stopCondition: .verdict(.approved, of: "code-review")))
    }

    /// Ends the running pass of the code loop: code replies, then code-review with `verdict`.
    private func finishPass(_ host: FakeSessionHost, verdict: String = "CHANGES_REQUESTED") async {
        host.complete(host.starts[host.starts.count - 1].id, "done"); await settle()
        host.complete(host.starts[host.starts.count - 1].id, "VERDICT: \(verdict)"); await settle()
    }

    /// Launches the code loop and runs it to its cap, every review asking for changes.
    private func loopAtCap(_ runner: WorkflowRunner, _ host: FakeSessionHost, title: String = "My run") async throws -> UUID {
        let id = try await runner.launch(request(recipe(codeLoop()), title: title))
        await settle()
        for _ in 1...3 { await finishPass(host) }
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.loopCap))
        return id
    }

    private let notes = ["notes": "{{run.dir}}/notes.md"]

    func testCapPaneButtonsCallRunner() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await loopAtCap(runner, host)
        let view = RunView(runner: runner, runID: id, git: FakeGit())
        view.select(node: "code-loop")
        let cap = try XCTUnwrap(view.detailView as? CapDetailView)
        XCTAssertEqual(cap.message, "code-loop reached 3 passes without approval")
        XCTAssertEqual(cap.buttonTitles, ["Run One More Pass", "Continue Anyway", "Stop"])
        XCTAssertTrue(cap.runAnotherPassEnabled)
        XCTAssertTrue(cap.continueAnywayEnabled)
        XCTAssertTrue(cap.stopEnabled)
        XCTAssertFalse(cap.waitingNoteShown)

        // Run One More Pass: the runner allows a fourth pass and runs it.
        cap.tapRunAnotherPass(); await settle()
        XCTAssertEqual(runner.run(id)?.executions["code-loop"]?.extraPasses, 1)
        XCTAssertEqual(runner.run(id)?.executions["code-loop[4]/code"]?.state, .running)
        XCTAssertFalse(view.detailView is CapDetailView, "the loop runs again")
        await finishPass(host)
        let again = try XCTUnwrap(view.detailView as? CapDetailView)
        XCTAssertEqual(again.message, "code-loop reached 4 passes without approval")

        // Continue Anyway: the loop ends as it is and the run goes on.
        again.tapContinueAnyway(); await settle()
        XCTAssertEqual(runner.run(id)?.executions["code-loop"]?.state, .done)
        XCTAssertEqual(runner.run(id)?.executions["code-loop"]?.continuedByUser, true)
        XCTAssertEqual(runner.run(id)?.status, .completed)

        // Stop: the run stops at the cap.
        let other = try await loopAtCap(runner, host, title: "Other")
        let otherView = RunView(runner: runner, runID: other, git: FakeGit())
        let otherCap = try XCTUnwrap(otherView.detailView as? CapDetailView, "opening a run that needs you shows why")
        otherCap.tapStop()
        XCTAssertEqual(runner.run(other)?.status, .stopped)
    }

    func testCapPaneTextFollowsTheStopCondition() {
        func text(_ condition: StopCondition?, max: Int = 3, extra: Int = 0) -> String {
            var execution = NodeExecution(key: "code-loop", nodeID: "code-loop")
            execution.extraPasses = extra
            return CapDetailView.capText(RepeatNode(id: "code-loop", steps: [], maxIterations: max, stopCondition: condition),
                                         execution: execution)
        }
        XCTAssertEqual(text(.verdict(.approved, of: "code-review")), "code-loop reached 3 passes without approval")
        XCTAssertEqual(text(.verdict(.passed, of: "tests"), extra: 2), "code-loop reached 5 passes without passing")
        XCTAssertEqual(text(.containsText("DONE", of: nil)), "code-loop reached 3 passes without meeting its stop condition")
        XCTAssertEqual(text(.fileCheck(path: "a.json", jsonPath: "$.ok", value: .bool(true)), max: 1),
                       "code-loop reached 1 pass without meeting its stop condition")
    }

    /// Launches loop l (draft, the approve gate on its notes, check; until check approves) and opens its run view
    /// while draft works on pass 1.
    private func gateInLoop() async throws -> (WorkflowRunner, FakeSessionHost, UUID, RunView) {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(.loop(RepeatNode(
            id: "l", steps: [step("draft", role: "spec-writer", artifacts: notes),
                             .approval(ApprovalNode(id: "approve", artifacts: ["notes"], reviseStep: "draft")),
                             step("check", role: "reviewer")],
            maxIterations: 2, stopCondition: .verdict(.approved, of: "check"))))))
        await settle()
        return (runner, host, id, RunView(runner: runner, runID: id, git: FakeGit()))
    }

    func testNeedsUserAutoSelectsNode() async throws {
        let (runner, host, id, view) = try await gateInLoop()
        XCTAssertNil(view.outline.selectedNodeID)

        host.complete(host.starts[0].id, "# Notes v1"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))
        XCTAssertEqual(view.outline.selectedNodeID, "approve", "the run needs the user at the gate")
        XCTAssertEqual(view.shownExecutionKey, "l[1]/approve")
        XCTAssertTrue(view.detailView is ApprovalDetailView)

        XCTAssertTrue(runner.approve(id, key: "l[1]/approve")); await settle()
        host.complete(host.starts[1].id, "VERDICT: CHANGES_REQUESTED"); await settle()
        // The user looks back at pass 1 while pass 2 drafts.
        view.outline.choosePass(1, forRepeat: "l")
        view.select(node: "check")
        XCTAssertEqual(view.shownExecutionKey, "l[1]/check")

        host.complete(host.starts[2].id, "# Notes v2"); await settle()
        XCTAssertEqual(view.outline.selectedNodeID, "approve")
        XCTAssertEqual(view.shownExecutionKey, "l[2]/approve", "the pass that needs the user")
        XCTAssertEqual((view.detailView as? ApprovalDetailView)?.key, "l[2]/approve")

        // A pass the user picks afterwards stays through later updates.
        view.outline.choosePass(1, forRepeat: "l")
        XCTAssertEqual(view.shownExecutionKey, "l[1]/approve")
        runner.update(id) { $0.events.append(RunEvent(at: Date(), text: "x", level: "info")) }
        XCTAssertEqual(view.shownExecutionKey, "l[1]/approve")
        XCTAssertEqual(view.outline.selectedNodeID, "approve")
    }

    func testAutoSelectRevealsANodeInACollapsedContainer() async throws {
        let (runner, host, id, view) = try await gateInLoop()
        view.select(node: "l")
        view.outline.setExpanded("l", false)
        XCTAssertFalse(view.outline.isExpanded("l"))

        host.complete(host.starts[0].id, "# Notes v1"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))
        XCTAssertTrue(view.outline.isExpanded("l"), "the loop opens to show the gate")
        XCTAssertEqual(view.outline.selectedNodeID, "approve")
        XCTAssertEqual((view.detailView as? ApprovalDetailView)?.key, "l[1]/approve")
        runner.update(id) { $0.events.append(RunEvent(at: Date(), text: "x", level: "info")) }
        XCTAssertTrue(view.outline.isExpanded("l"), "and stays open")
    }

    func testAutoSelectTakesTheWaitingNodesInTurn() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        func asking(_ id: String) -> WorkflowNode {
            .step(StepNode(id: id, role: "spec-writer", prompt: "Write \(id)", artifacts: [id: "{{run.dir}}/\(id).md"],
                           allowQuestions: true))
        }
        let id = try await runner.launch(request(recipe(
            .parallel(ParallelNode(id: "p", branches: [asking("ask2"), asking("ask1")])))))
        await settle()
        let view = RunView(runner: runner, runID: id, git: FakeGit())
        let questions = "## Questions\n1. Which database? — Guess: Postgres"
        for start in host.starts { host.complete(start.id, questions); await settle() }
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.questions))
        XCTAssertEqual(view.outline.selectedNodeID, "ask1", "the same depth: the first by key")
        let first = try XCTUnwrap(view.detailView as? QuestionsDetailView)
        first.tapSend(); await settle()
        XCTAssertEqual(runner.run(id)?.status, .running)

        let ask1 = try XCTUnwrap(host.starts.first { $0.title == "My run · ask1" }).id
        host.complete(ask1, "# One"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.questions))
        XCTAssertEqual(view.outline.selectedNodeID, "ask2", "then the one still waiting")
        XCTAssertEqual((view.detailView as? QuestionsDetailView)?.key, "p/ask2")
    }

    func testWaitingExecutionPrefersTheRunsReason() {
        var run = storedRun(step("s"))
        run.status = .needsUser(.sessionWaiting)
        run.executions = [
            "p/q/gate": NodeExecution(key: "p/q/gate", nodeID: "gate", state: .needsUser, needs: .approval),
            "p/s": NodeExecution(key: "p/s", nodeID: "s", state: .needsUser, needs: .sessionWaiting),
        ]
        XCTAssertEqual(WorkflowStyle.waitingExecution(run)?.key, "p/s", "the session waiting, not the deeper gate")
        run.status = .needsUser(.approval)
        XCTAssertEqual(WorkflowStyle.waitingExecution(run)?.key, "p/q/gate")
    }

    func testAutoSelectKeepsALaterUserSelection() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(
            step("requirements", role: "spec-writer", artifacts: notes),
            .approval(ApprovalNode(id: "approve-spec", artifacts: ["notes"], reviseStep: "requirements")))))
        await settle()
        let view = RunView(runner: runner, runID: id, git: FakeGit())
        host.complete(host.starts[0].id, "# Notes"); await settle()
        XCTAssertEqual(view.outline.selectedNodeID, "approve-spec")

        view.select(node: "requirements")
        runner.update(id) { $0.events.append(RunEvent(at: Date(), text: "x", level: "info")) }
        XCTAssertEqual(view.outline.selectedNodeID, "requirements", "only the change to needs-you selects")
        XCTAssertTrue(view.detailView is StepDetailView)
    }

    func testApprovalPaneApproveCallsRunner() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(
            step("requirements", role: "spec-writer", artifacts: notes),
            .approval(ApprovalNode(id: "approve-spec", artifacts: ["notes"], reviseStep: "requirements")))))
        await settle()
        host.complete(host.starts[0].id, "# Notes"); await settle()
        let view = RunView(runner: runner, runID: id, git: FakeGit())
        let detail = try XCTUnwrap(view.detailView as? ApprovalDetailView)
        XCTAssertTrue(detail.approveEnabled)
        detail.tapApprove(); await settle()
        XCTAssertEqual(runner.run(id)?.executions["approve-spec"]?.state, .done)
        XCTAssertEqual(runner.run(id)?.approvals.map(\.artifact), ["notes"])
        XCTAssertEqual(runner.run(id)?.status, .completed)
    }

    func testQuestionsPaneSendsAnswers() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(.step(StepNode(
            id: "requirements", role: "spec-writer", prompt: "Write the requirements",
            artifacts: ["requirements": "{{run.dir}}/requirements.md"], allowQuestions: true)))))
        await settle()
        let view = RunView(runner: runner, runID: id, git: FakeGit())
        let sid = host.starts[0].id
        host.complete(sid, "## Questions\n1. Which database? — Guess: Postgres\n2. How many? — Guess: one"); await settle()
        let detail = try XCTUnwrap(view.detailView as? QuestionsDetailView, "selected: the step asks")
        XCTAssertTrue(detail.sendEnabled)
        detail.setAnswer(0, "SQLite")
        detail.tapSend(); await settle()
        XCTAssertEqual(runner.run(id)?.executions["requirements"]?.questions?.map(\.answer), ["SQLite", "one"])
        XCTAssertEqual(host.sends.last?.id, sid)
        XCTAssertTrue(host.sends.last?.prompt.contains("1. Which database? — SQLite") == true)
    }

    func testParallelBadgeShowsJoinPolicy() throws {
        let run = storedRun(
            .parallel(ParallelNode(id: "p-any", branches: [step("a"), step("b")], joinPolicy: .any)),
            .parallel(ParallelNode(id: "p-settled", branches: [step("c")], joinPolicy: .allSettled)),
            .parallel(ParallelNode(id: "p-all", branches: [step("d")])))
        let view = RunView(runner: try runner([run]), runID: run.id, git: FakeGit())
        XCTAssertEqual(view.outline.rowTexts, [
            "○ p-any  parallel  any", "  ○ a  coder", "  ○ b  coder",
            "○ p-settled  parallel  allSettled", "  ○ c  coder",
            "○ p-all  parallel", "  ○ d  coder",
        ])
    }

    func testRoleTextShowsTheStepsOwnAgent() throws {
        let run = storedRun(step("code"), step("polish"), agents: [
            "coder": ResolvedAgent(profileID: "claude", model: "Sonnet", warning: nil),
            LaunchPlanner.stepKey("code"): ResolvedAgent(profileID: "claude", model: "Opus", warning: nil),
        ])
        let view = RunView(runner: try runner([run]), runID: run.id, git: FakeGit())
        XCTAssertEqual(view.outline.rowTexts, ["○ code  coder · Opus", "○ polish  coder · Sonnet"])
    }

    func testNeedsYouControlsWaitForTheOtherBranches() async throws {
        // A repeat at its cap in one branch while the other still works.
        let (runner, host, _, _, _, _) = makeRunner()
        let loop = WorkflowNode.loop(RepeatNode(id: "l", steps: [step("r", role: "reviewer")], maxIterations: 1,
                                                stopCondition: .verdict(.approved, of: "r")))
        let id = try await runner.launch(request(recipe(
            .parallel(ParallelNode(id: "p", branches: [loop, step("b", role: "reviewer")])))))
        await settle()
        let view = RunView(runner: runner, runID: id, git: FakeGit())
        host.complete(host.starts[0].id, "VERDICT: CHANGES_REQUESTED"); await settle()
        XCTAssertTrue(runner.isWalking(id))
        view.select(node: "l")
        let cap = try XCTUnwrap(view.detailView as? CapDetailView)
        XCTAssertEqual(cap.message, "l reached 1 pass without approval")
        XCTAssertFalse(cap.runAnotherPassEnabled)
        XCTAssertFalse(cap.continueAnywayEnabled)
        XCTAssertFalse(cap.stopEnabled)
        XCTAssertTrue(cap.waitingNoteShown)
        XCTAssertEqual(cap.waitingNote, "Waiting for the other branches to finish.")

        host.complete(host.starts[1].id, "ok"); await settle()
        XCTAssertFalse(runner.isWalking(id))
        XCTAssertTrue(view.detailView === cap)
        XCTAssertTrue(cap.runAnotherPassEnabled)
        XCTAssertTrue(cap.continueAnywayEnabled)
        XCTAssertTrue(cap.stopEnabled)
        XCTAssertFalse(cap.waitingNoteShown)

        // Nothing to review in one branch while the other review still runs.
        let (runner2, host2, _, reviewer, _, _) = makeRunner()
        reviewer.holdReviews = true
        reviewer.results = [.failure(ReviewEngineError.noReviewableFiles), .success([])]
        let other = try await runner2.launch(request(recipe(step("code"), .parallel(ParallelNode(
            id: "p", branches: [.review(ReviewNode(id: "r1", role: "reviewer")), .review(ReviewNode(id: "r2", role: "reviewer"))],
            joinPolicy: .allSettled)))))
        await settle()
        host2.complete(host2.starts[0].id, "done"); await settle()
        let otherView = RunView(runner: runner2, runID: other, git: FakeGit())
        reviewer.releaseReview(); await settle()
        let first = try XCTUnwrap(reviewer.calls.first?.key.components(separatedBy: "/").last)
        otherView.select(node: first)
        let review = try XCTUnwrap(otherView.detailView as? ReviewDetailView)
        XCTAssertTrue(review.nothingToReviewShown)
        XCTAssertFalse(review.askCoderEnabled)
        XCTAssertFalse(review.reviewAgainEnabled)
        XCTAssertFalse(review.skipEnabled)
        XCTAssertTrue(review.waitingNoteShown)

        reviewer.releaseReview(); await settle()
        XCTAssertTrue(otherView.detailView === review)
        XCTAssertTrue(review.askCoderEnabled)
        XCTAssertTrue(review.reviewAgainEnabled)
        XCTAssertTrue(review.skipEnabled)
        XCTAssertFalse(review.waitingNoteShown)
    }

    // MARK: Project instructions

    func testPromptTabShowsInjectedInstructionsLine() throws {
        var run = designRun()
        let session = UUID()
        run.executions["design-loop[2]/design-review"]?.sessionID = session
        for r in [run] { try store.save(r) }
        let host = FakeSessionHost(workspaceRoot: root.appendingPathComponent("ws"))
        host.instructionsBySession[session] = InjectedInstructions(text: "BLOCK", files: ["AGENTS.md"])
        let runner = makeRunner(store: store, host: host)
        try store.writePrompt("Review it.", run: run.id, key: "design-loop[2]/design-review")
        XCTAssertEqual(runner.instructions(run.id, key: "design-loop[2]/design-review")?.files, ["AGENTS.md"])
        let view = RunView(runner: runner, runID: run.id, git: FakeGit())
        view.select(node: "design-review")
        let detail = try XCTUnwrap(view.detailView as? StepDetailView)
        detail.selectTab(1)
        XCTAssertEqual(detail.promptInstructionsLine, "+ project instructions (1 file)")
        XCTAssertEqual(detail.shownPrompt, "Review it.")
        detail.toggleInstructions()
        XCTAssertEqual(detail.shownPrompt, "BLOCK\n\nReview it.")

        view.select(node: "requirements")
        let other = try XCTUnwrap(view.detailView as? StepDetailView)
        other.selectTab(1)
        XCTAssertNil(other.promptInstructionsLine, "no session, no block")
    }

    // MARK: Gate comments

    /// A run at a gate over requirements, with its approval view open on the current file.
    private func gateView(_ reply: String = "# Req\n\nThe user can export to CSV.\n\nOther.") async throws
        -> (WorkflowRunner, FakeSessionHost, UUID, ApprovalDetailView) {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(
            step("requirements", role: "spec-writer", artifacts: ["requirements": "{{run.dir}}/requirements.md"]),
            .approval(ApprovalNode(id: "approve-spec", artifacts: ["requirements"], reviseStep: "requirements")))))
        await settle()
        host.complete(host.starts[0].id, reply); await settle()
        let view = RunView(runner: runner, runID: id, git: FakeGit())
        view.tapArtifact("requirements")
        return (runner, host, id, try XCTUnwrap(view.detailView as? ApprovalDetailView))
    }

    func testCommentOnSelectionIsListedHighlightedAndSent() async throws {
        let (runner, host, id, view) = try await gateView()
        XCTAssertFalse(view.canComment, "nothing selected")
        view.selectText("export to CSV")
        XCTAssertTrue(view.canComment)
        view.addComment("Also Excel")
        XCTAssertEqual(view.commentRows.map(\.quote), ["export to CSV"])
        XCTAssertEqual(view.commentRows.map(\.changed), [false])
        XCTAssertEqual(view.highlightedRanges.count, 1)
        XCTAssertEqual(runner.run(id)?.executions["approve-spec"]?.draftComments?.map(\.text), ["Also Excel"])
        XCTAssertTrue(view.requestChangesEnabled, "a draft comment is enough")
        view.setComment("Keep it short.")
        view.tapRequestChanges(); await settle()
        let sent = try XCTUnwrap(host.sends.last?.prompt)
        XCTAssertTrue(sent.contains("Comments on requirements.md:\n1. On \"export to CSV\":\n   Also Excel"), sent)
        XCTAssertTrue(sent.contains("General:\nKeep it short."), sent)
        XCTAssertTrue(view.commentRows.isEmpty)
        XCTAssertEqual(view.commentText, "")
    }

    func testCommentWhosePassageVanishedIsMarkedChangedAndStillSent() async throws {
        let (_, host, _, view) = try await gateView()
        view.selectText("export to CSV"); view.addComment("Also Excel")
        view.reloadDocument("# Req\n\nRewritten.")
        XCTAssertEqual(view.commentRows.first?.changed, true)
        XCTAssertTrue(view.highlightedRanges.isEmpty)
        view.tapRequestChanges(); await settle()
        XCTAssertTrue(host.sends.last?.prompt.contains("export to CSV") == true)
    }

    func testEditAndDeleteComment() async throws {
        let (runner, _, id, view) = try await gateView()
        view.selectText("export to CSV"); view.addComment("one")
        view.selectText("Other"); view.addComment("two")
        XCTAssertEqual(view.commentRows.map(\.text), ["one", "two"])
        view.editComment(at: 0, text: "uno")
        view.deleteComment(at: 1)
        XCTAssertEqual(view.commentRows.map(\.text), ["uno"])
        XCTAssertEqual(view.highlightedRanges.count, 1)
        XCTAssertEqual(runner.run(id)?.executions["approve-spec"]?.draftComments?.map(\.text), ["uno"])
        view.deleteComment(at: 0)
        XCTAssertNil(runner.run(id)?.executions["approve-spec"]?.draftComments)
        XCTAssertFalse(view.requestChangesEnabled)
    }

    func testCannotCommentOnOlderRevision() async throws {
        let (_, _, _, view) = try await gateView()
        view.selectRevision("r1")
        view.selectText("export to CSV")
        XCTAssertFalse(view.canComment)
        view.addComment("ignored")
        XCTAssertTrue(view.commentRows.isEmpty)
    }

    func testApproveWithDraftsNeedsConfirmation() async throws {
        let (_, _, _, view) = try await gateView()
        XCTAssertFalse(view.approveNeedsConfirmation)
        view.selectText("export to CSV"); view.addComment("x")
        XCTAssertTrue(view.approveNeedsConfirmation)
    }

    func testManyCommentsLeaveTheDocumentVisible() async throws {
        let text = (1...30).map { "Requirement number \($0) is here." }.joined(separator: "\n\n")
        let (_, _, _, view) = try await gateView("# Req\n\n" + text)
        var root: NSView = view
        while let parent = root.superview { root = parent }
        root.frame = NSRect(x: 0, y: 0, width: 1000, height: 800)
        root.layoutSubtreeIfNeeded()
        for i in 1...20 { view.selectText("number \(i) is"); view.addComment("Comment \(i) with a little more text to wrap.") }
        root.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.commentRows.count, 20)
        XCTAssertGreaterThanOrEqual(view.documentHeight, view.frame.height * 0.4,
                                    "the comment list scrolls instead of squeezing the document")
    }
}
