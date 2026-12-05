import XCTest
import AppKit
@testable import IDEmApp
import IDEmCore
@testable import IDEmAgents
import IDEmCodeReview
import IDEmTasks
@testable import IDEmWorkflows

// MARK: - Fakes

@MainActor private final class FakeHost: WorkflowSessionHost {
    struct Unused: Error {}
    func createWorkspace(title: String, baseCommit: String, taskOrigin: TaskOrigin?) async throws -> WorkflowWorkspaceInfo {
        throw Unused()
    }
    func startSession(title: String, prompt: String, agent: ResolvedAgent, worktree: String, readOnly: Bool,
                      taskOrigin: TaskOrigin?) async throws -> UUID { throw Unused() }
    func findSession(title: String, startedAfter: Date) -> UUID? { nil }
    func send(_ id: UUID, prompt: String) async {}
    func status(_ id: UUID) -> SessionStatus? { nil }
    func agentReplies(_ id: UUID) -> [String] { [] }
    func queuedTurns(_ id: UUID) -> Int { 0 }
    func lastError(_ id: UUID) -> String? { nil }
    func wasInterrupted(_ id: UUID) -> Bool { false }
    func cancel(_ id: UUID) {}
    func close(_ id: UUID) {}
    func isXal(_ profileID: String) -> Bool { false }
    func onSessionChange(_ f: @escaping (UUID) -> Void) {}
}

@MainActor private final class FakeGit: WorkflowGit {
    func headCommit() async throws -> String { "abc" }
    func isDirty() async -> Bool { false }
    func setWritable(_ path: String, _ writable: Bool) async throws {}
    func changedFiles(base: String, worktree: String) async -> [WorkflowChangedFile] { [] }
    func fileVersions(base: String, worktree: String, path: String) async -> (old: String, new: String) { ("", "") }
}

@MainActor private final class FakeReviewer: WorkflowReviewer {
    struct Unused: Error {}
    func review(key: String, title: String, base: String, worktree: String, agent: ResolvedAgent, excludedPaths: [String],
                onProgress: @escaping @MainActor (String) -> Void) async throws -> StoredReview { throw Unused() }
    func storedReview(key: String) -> StoredReview? { nil }
    func removeReviews(runID: UUID) {}
}

private struct FakeCommands: WorkflowCommandRunner {
    func run(_ command: String, cwd: String, timeoutSec: Int) async -> CommandResult {
        CommandResult(exitCode: 0, output: "", timedOut: false)
    }
}

// MARK: - Tests

@MainActor
final class WorkflowsIntegrationTests: XCTestCase {
    private var root = ""
    private var storeDir: URL!
    private var record: ProjectRecord!
    private var controllers: [ProjectWindowController] = []
    private var managers: [SessionManager] = []

    override func setUp() async throws {
        root = NSTemporaryDirectory() + "idem-workflows-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        storeDir = URL(fileURLWithPath: root + "-store", isDirectory: true)
        record = ProjectRecord(name: "workflows", rootPath: root)
    }

    override func tearDown() async throws {
        for c in controllers { c.close() }
        controllers = []
        for m in managers { m.shutdown() }
        managers = []
        try? FileManager.default.removeItem(atPath: root)
        try? FileManager.default.removeItem(at: storeDir)
        let projects = AppEnvironment.shared.store.baseURL.appendingPathComponent("projects")
        for suffix in [".json", "-flows", "-workflows", "-agents", "-tasks"] {
            try? FileManager.default.removeItem(at: projects.appendingPathComponent(record.id.uuidString + suffix))
        }
    }

    private func controller() -> ProjectWindowController {
        let c = ProjectWindowController(project: record)
        controllers.append(c)
        return c
    }

    private func run(_ title: String, status: RunStatus = .completed) -> WorkflowRun {
        let recipe = WorkflowRecipe(version: 1, name: "test", description: nil, inputs: [:],
                                    steps: [.step(StepNode(id: "a", role: "coder", prompt: "do it"))])
        return WorkflowRun(title: title, slug: title.lowercased(), recipe: recipe, recipeText: "", recipeScope: .project,
                           inputs: [:], agents: [:], baseCommit: "abc", createdAt: Date(), updatedAt: Date(),
                           status: status)
    }

    private func runner(_ runs: [WorkflowRun]) throws -> WorkflowRunner {
        let store = WorkflowStore(directory: storeDir)
        for r in runs { try store.save(r) }
        return WorkflowRunner(store: store, sessions: FakeHost(), reviewer: FakeReviewer(), git: FakeGit(),
                              commands: FakeCommands(), roles: { _ in nil })
    }

    private func install(_ runner: WorkflowRunner, in c: ProjectWindowController) {
        let library = WorkflowLibrary(projectRoot: root, userDirectory: storeDir.appendingPathComponent("user"))
        c.installWorkflows(runner, library: library, git: FakeGit())
    }

    func testToolHiddenUntilPluginEnabled() throws {
        var app = AppSettings()
        var project = ProjectSettings()
        let enabled = ProjectWindowController.workflowsEnabled
        XCTAssertFalse(enabled(app, project, true), "off by default")
        app.enabledPlugins.insert(.workflows)
        XCTAssertTrue(enabled(app, project, true))
        XCTAssertFalse(enabled(app, project, false), "workflows need a git repository")
        project.disabledPlugins = [.workflows]
        XCTAssertFalse(enabled(app, project, true), "disabled in this project")
        project.disabledPlugins = [.agents]
        XCTAssertFalse(enabled(app, project, true), "workflows run agent sessions, so they need the Agents plugin")
        XCTAssertTrue(PluginID.allCases.contains(.workflows), "the Settings plugin list comes from PluginID.allCases")
        XCTAssertEqual(StatusBar.Tool.workflows.rawValue, "Workflows")
        XCTAssertEqual(StatusBar.Tool.workflows.anchor, .left)
        XCTAssertEqual(StatusBar.Tool.workflows.symbol, "point.3.connected.trianglepath.dotted")
        XCTAssertEqual(StatusBar.Tool.workflows.shortcutHint, "⌃⌥W")

        // A folder that is not a repository: no workflows, whatever the settings say.
        let c = controller()
        XCTAssertNil(c.workflowRunner)
        XCTAssertTrue(c.leftStripe.isToolHidden(.workflows))
        c.showTool(.workflows)
        XCTAssertNotEqual(c.visibleTool(at: .left), .workflows)

        // Plugin on: the tool is on the stripe, after Flows.
        install(try runner([]), in: c)
        XCTAssertFalse(c.leftStripe.isToolHidden(.workflows))
        let top = c.leftStripe.topTools
        XCTAssertEqual(Array(top.prefix(4)), [.agents, .flows, .workflows, .taskManager])
        let menuItem = try XCTUnwrap(MainMenu.build().items.lazy.compactMap { $0.submenu }
            .flatMap(\.items).first { $0.action == #selector(ProjectActions.showWorkflowsTool(_:)) })
        XCTAssertEqual(menuItem.title, "Workflows")
        XCTAssertEqual(menuItem.keyEquivalent, "w")
        XCTAssertEqual(menuItem.keyEquivalentModifierMask, [.control, .option])
        XCTAssertTrue(c.validateMenuItem(menuItem))

        // Plugin off: the tool goes away.
        c.workflowsSettingsChanged(enabled: false)
        XCTAssertNil(c.workflowRunner)
        XCTAssertTrue(c.leftStripe.isToolHidden(.workflows))
        XCTAssertFalse(c.validateMenuItem(menuItem))
    }

    func testBadgeCountsRunsNeedingUser() throws {
        let c = controller()
        let waiting = run("Waiting")
        let r = try runner([waiting, run("Done")])
        install(r, in: c)
        XCTAssertEqual(c.leftStripe.badge(.workflows), 0)
        r.update(waiting.id) { $0.status = .needsUser(.approval) }
        XCTAssertEqual(c.leftStripe.badge(.workflows), 1)
        r.update(waiting.id) { $0.status = .running }
        XCTAssertEqual(c.leftStripe.badge(.workflows), 0)
    }

    func testShowWorkflowsToolOpensPanelAsWorkspaceTool() throws {
        let c = controller()
        c.switchToWorktree(path: root)
        c.showTool(.project)
        let done = run("Done")
        install(try runner([done]), in: c)
        c.showWorkflowsTool(nil)
        XCTAssertEqual(c.visibleTool(at: .left), .workflows)
        let panel = try XCTUnwrap(c.workflowsPanel)
        let split = try XCTUnwrap(panel.superview as? NSSplitView)
        c.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(c.mainSplit.isHidden, "a workspace tool takes the place of the main split")
        XCTAssertEqual(split.arrangedSubviews.count, 1)
        XCTAssertEqual(panel.frame.width, c.mainSplit.frame.width, accuracy: 1)

        // A file opened from the panel opens in an editor beside it.
        let file = URL(fileURLWithPath: root).appendingPathComponent("notes.md")
        try "notes".write(to: file, atomically: true, encoding: .utf8)
        panel.onOpenFile?(file.path, 1)
        XCTAssertEqual(split.arrangedSubviews.count, 2)
        XCTAssertTrue(c.current.activeDocument?.editor.isDescendant(of: split) == true)

        c.focusWorkflowRun(done.id)
        XCTAssertEqual(panel.selectedRunID, done.id)

        // The shortcut toggles the tool off and brings the project back.
        c.showWorkflowsTool(nil)
        XCTAssertFalse(c.mainSplit.isHidden)
        XCTAssertEqual(c.visibleTool(at: .left), .project)
        XCTAssertNil(panel.superview)
        XCTAssertNil(split.superview)
    }

    func testFinishingTheAnchorSessionFinishesTheRun() throws {
        let anchor = UUID()
        var done = run("Done")
        done.anchorSession = anchor
        let other = run("Other")
        let r = try runner([done, other])
        ProjectWindowController.mirrorFinish(of: anchor, finish: .none, into: r)
        XCTAssertEqual(r.run(done.id)?.status, .completed, "not finished yet")
        ProjectWindowController.mirrorFinish(of: anchor, finish: .merged, into: r)
        XCTAssertEqual(r.run(done.id)?.status, .finished("Merged"))
        XCTAssertEqual(r.run(other.id)?.status, .completed, "another run's anchor")
        // A second notification changes nothing.
        ProjectWindowController.mirrorFinish(of: anchor, finish: .discarded, into: r)
        XCTAssertEqual(r.run(done.id)?.status, .finished("Merged"))

        // The panel's Finish… and delete go through the app.
        let c = controller()
        install(r, in: c)
        let panel = try XCTUnwrap(c.makeWorkflowsPanel())
        XCTAssertNotNil(panel.onFinish)
        XCTAssertNotNil(panel.onDeleteWorktree)
    }

    func testDisablingPluginSuspendsRuns() throws {
        let c = controller()
        let active = run("Active")
        let r = try runner([active])
        install(r, in: c)
        r.update(active.id) {
            $0.status = .running
            $0.executions["a"] = NodeExecution(key: "a", nodeID: "a", state: .running)
        }
        c.showTool(.workflows)
        XCTAssertNotNil(c.workflowsPanel)

        c.workflowsSettingsChanged(enabled: false)
        XCTAssertEqual(r.run(active.id)?.status, .paused("Interrupted by quit"))
        XCTAssertEqual(r.run(active.id)?.executions["a"]?.state, .interrupted)
        XCTAssertNil(c.workflowRunner)
        XCTAssertNil(c.workflowLibrary)
        XCTAssertNil(c.workflowsPanel)
        XCTAssertNotEqual(c.visibleTool(at: .left), .workflows)
        XCTAssertTrue(c.leftStripe.isToolHidden(.workflows))
        c.showTool(.workflows)
        XCTAssertNotEqual(c.visibleTool(at: .left), .workflows)
        r.update(active.id) { $0.status = .needsUser(.approval) }
        XCTAssertEqual(c.leftStripe.badge(.workflows), 0, "the window no longer observes the runner")

        // Closing the window suspends the runs too.
        let other = run("Other")
        let r2 = try runner([other])
        install(r2, in: c)
        r2.update(other.id) { $0.status = .running }
        c.shutdownWorkflows()
        XCTAssertEqual(r2.run(other.id)?.status, .paused("Interrupted by quit"))
        XCTAssertNil(c.workflowRunner)
    }

    // MARK: Step sessions in the Agents tab

    private struct StepSessions {
        let controller: ProjectWindowController
        let runner: WorkflowRunner
        let run: UUID
        let anchor: UUID
        let panel: AgentsPanel
        /// The sessions of step `a` (done) and step `b` (running), and a session started in the Agents tab.
        let a: UUID, b: UUID, direct: UUID
    }

    /// A run of steps `a` (done) and `b` (running) in `status`, its sessions in the project's Agents tab.
    private func stepSessions(_ status: RunStatus) throws -> StepSessions {
        let c = controller()
        try XCTSkipUnless(c.agentsEnabled, "the agents plugin is switched off in Settings")
        func session(_ title: String, _ origin: SessionOrigin) -> AgentSessionRecord {
            var r = AgentSessionRecord(title: title, profileID: "none", worktreePath: root + "/wt", branch: "wf/run",
                                       baseBranch: "main", status: .idle)
            r.startedFrom = origin
            return r
        }
        let anchor = session("Run", .workflow), a = session("Run · a", .workflow), b = session("Run · b", .workflow)
        let direct = session("Started here", .agents)
        let sessionStore = SessionStore(directory: storeDir.appendingPathComponent("sessions"))
        sessionStore.save([anchor, a, b, direct])
        let manager = SessionManager(projectRoot: root, store: sessionStore, settings: AppSettings(),
                                     projectSettings: ProjectSettings(), profiles: [])
        managers.append(manager)
        c.agentManager = manager

        var seeded = run("Run")
        seeded.recipe = WorkflowRecipe(version: 1, name: "test", description: nil, inputs: [:], steps: [
            .step(StepNode(id: "a", role: "coder", prompt: "do it")), .step(StepNode(id: "b", role: "coder", prompt: "do it")),
        ])
        seeded.anchorSession = anchor.id
        let r = try runner([seeded])
        install(r, in: c)
        r.update(seeded.id) { run in
            run.status = status
            run.executions["a"] = NodeExecution(key: "a", nodeID: "a", state: .done, sessionID: a.id)
            run.executions["b"] = NodeExecution(key: "b", nodeID: "b", state: .running, sessionID: b.id)
        }
        let panel = try XCTUnwrap(c.makeAgentsPanel())
        return StepSessions(controller: c, runner: r, run: seeded.id, anchor: anchor.id, panel: panel,
                            a: a.id, b: b.id, direct: direct.id)
    }

    func testComposerLockedForNonRunningStepWhileRunActive() throws {
        let s = try stepSessions(.running)
        let lock = ProjectWindowController.workflowComposerLockMessage
        XCTAssertEqual(lock, "This run is active. Pause it to talk to this step.")
        XCTAssertEqual(s.panel.composerLock(s.a), lock)
        XCTAssertEqual(s.panel.composerLock(s.anchor), lock, "the anchor works in the run's worktree too")
        XCTAssertNil(s.panel.composerLock(s.direct), "not a workflow's session")
        s.panel.select(s.a)
        XCTAssertFalse(s.panel.detailView.composerEnabledForTesting)
        XCTAssertEqual(s.panel.detailView.composerPlaceholderForTesting, lock)

        s.runner.update(s.run) { r in
            r.status = .needsUser(.sessionWaiting)
            r.executions["b"]?.state = .needsUser
            r.executions["b"]?.needs = .sessionWaiting
        }
        XCTAssertEqual(s.panel.composerLock(s.a), lock, "another step's session waits for the user")

        let open: [RunStatus] = [.paused(nil), .stopped, .failed("x"), .needsUser(.approval), .needsUser(.questions),
                                 .needsUser(.loopCap), .needsUser(.nothingToReview), .completed, .finished("Merged")]
        for status in open {
            s.runner.update(s.run) { $0.status = status }
            XCTAssertNil(s.panel.composerLock(s.a), "\(status)")
            XCTAssertNil(s.panel.composerLock(s.anchor), "\(status)")
        }
    }

    func testRunningStepSessionIsNotLocked() throws {
        let s = try stepSessions(.running)
        XCTAssertNil(s.panel.composerLock(s.b), "the user steers the running step")
        s.panel.select(s.b)
        XCTAssertTrue(s.panel.detailView.composerEnabledForTesting)

        s.runner.update(s.run) { r in
            r.status = .needsUser(.sessionWaiting)
            r.executions["b"]?.state = .needsUser
            r.executions["b"]?.needs = .sessionWaiting
        }
        XCTAssertNil(s.panel.composerLock(s.b), "the step waiting in its session")

        // Parallel branches: every running step's session is open.
        s.runner.update(s.run) { r in
            r.status = .running
            r.executions["a"]?.state = .running
            r.executions["b"]?.state = .running
            r.executions["b"]?.needs = nil
        }
        XCTAssertNil(s.panel.composerLock(s.a))
        XCTAssertNil(s.panel.composerLock(s.b))
    }

    func testComposerLockFollowsTheRunLive() throws {
        let s = try stepSessions(.running)
        s.panel.select(s.a)
        let detail = s.panel.detailView
        XCTAssertFalse(detail.composerEnabledForTesting)
        s.runner.update(s.run) { $0.status = .paused(nil) }
        XCTAssertTrue(detail.composerEnabledForTesting, "paused: the user may talk to any step")
        s.runner.update(s.run) { $0.status = .running }
        XCTAssertFalse(detail.composerEnabledForTesting, "resumed: locked again")
        XCTAssertEqual(detail.composerPlaceholderForTesting, ProjectWindowController.workflowComposerLockMessage)
    }

    func testMessagingAfterPauseMarksContinuedByUser() throws {
        let s = try stepSessions(.paused(nil))
        let detail = s.panel.detailView
        s.panel.select(s.a)
        detail.composerText = "One more thing"
        detail.send()
        XCTAssertEqual(s.runner.run(s.run)?.executions["a"]?.continuedByUser, true)

        // A step stopped mid-turn: the message steers it, the run takes its reply when it resumes.
        s.runner.update(s.run) { $0.executions["b"]?.state = .interrupted }
        s.panel.select(s.b)
        detail.composerText = "Carry on"
        detail.send()
        XCTAssertEqual(s.runner.run(s.run)?.executions["b"]?.continuedByUser, false)

        // Steering the running step marks nothing either.
        s.runner.update(s.run) { r in
            r.status = .running
            r.executions["b"]?.state = .running
        }
        detail.composerText = "Also this"
        detail.send()
        XCTAssertEqual(s.runner.run(s.run)?.executions["b"]?.continuedByUser, false)
    }

    func testReviewFeedbackFollowsTheLockAndMarksContinued() async throws {
        let s = try stepSessions(.running)
        s.panel.onReview?(s.a)
        let review = try XCTUnwrap(s.controller.agentReview)
        XCTAssertEqual(review.sessionID, s.a)
        XCTAssertEqual(review.feedbackLockForTesting, ProjectWindowController.workflowComposerLockMessage)
        await review.sendFeedback("validate the input")
        XCTAssertEqual(s.runner.run(s.run)?.executions["a"]?.continuedByUser, false, "locked: nothing was sent")

        s.runner.update(s.run) { $0.status = .completed }
        XCTAssertNil(review.feedbackLockForTesting, "the lock follows the run live")
        await review.sendFeedback("validate the input")
        XCTAssertEqual(s.runner.run(s.run)?.executions["a"]?.continuedByUser, true)

        s.runner.update(s.run) { $0.status = .running }
        XCTAssertEqual(review.feedbackLockForTesting, ProjectWindowController.workflowComposerLockMessage)
    }

    func testWorkflowSessionsListedWhileThePluginIsOn() throws {
        let s = try stepSessions(.completed)
        XCTAssertTrue(s.panel.showsWorkflowSessions)
        XCTAssertEqual(s.panel.originTitles, ["Direct sessions", "Workflow sessions"])
        XCTAssertNil(s.panel.contextMenuTitles(for: s.a).first { $0 == "Delete" || $0 == "Finish…" })
        s.controller.workflowsSettingsChanged(enabled: false)
        XCTAssertFalse(s.panel.showsWorkflowSessions)
        XCTAssertEqual(s.panel.originTitles, ["Direct sessions"])
        XCTAssertNil(s.panel.composerLock(s.a), "no runner, no lock")
    }
}
