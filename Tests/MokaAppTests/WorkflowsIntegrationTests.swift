import XCTest
import MokaReview
import AppKit
import UserNotifications
@testable import MokaApp
import MokaCore
@testable import MokaAgents
import MokaCodeReview
import MokaTasks
@testable import MokaWorkflows

// MARK: - Fakes

@MainActor final class FakeHost: WorkflowSessionHost {
    struct Unused: Error {}
    /// The workspace launches get; nil: launching fails.
    var workspace: WorkflowWorkspaceInfo?
    func createWorkspace(title: String, baseCommit: String, taskOrigin: TaskOrigin?) async throws -> WorkflowWorkspaceInfo {
        guard let workspace else { throw Unused() }
        return workspace
    }
    func startSession(title: String, prompt: String, agent: ResolvedAgent, worktree: String, readOnly: Bool,
                      taskOrigin: TaskOrigin?, contextPaths: [String]) async throws -> UUID { throw Unused() }
    func findSession(title: String, startedAfter: Date) -> UUID? { nil }
    func send(_ id: UUID, prompt: String) async {}
    func status(_ id: UUID) -> SessionStatus? { nil }
    func agentReplies(_ id: UUID) -> [String] { [] }
    func queuedTurns(_ id: UUID) -> Int { 0 }
    func lastError(_ id: UUID) -> String? { nil }
    func wasInterrupted(_ id: UUID) -> Bool { false }
    func cancel(_ id: UUID) {}
    func close(_ id: UUID) {}
    func onSessionChange(_ f: @escaping (UUID) -> Void) {}
}

@MainActor final class FakeGit: WorkflowGit {
    func headCommit() async throws -> String { "abc" }
    func isDirty() async -> Bool { false }
    func setWritable(_ path: String, _ writable: Bool) async throws {}
    func changedFiles(base: String, worktree: String) async -> [WorkflowChangedFile] { [] }
    func fileVersions(base: String, worktree: String, path: String) async -> (old: String, new: String) { ("", "") }
}

@MainActor final class FakeReviewer: WorkflowReviewer {
    struct Unused: Error {}
    func review(key: String, title: String, base: String, worktree: String, agent: ResolvedAgent, excludedPaths: [String],
                brief: ReviewBrief, level: ReviewLevel, onUsage: @escaping @MainActor (TokenUsage) -> Void,
                onProgress: @escaping @MainActor (String) -> Void) async throws -> StoredReview { throw Unused() }
    func storedReview(key: String) -> StoredReview? { nil }
    func removeReviews(runID: UUID) {}
}

struct FakeCommands: WorkflowCommandRunner {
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
        root = NSTemporaryDirectory() + "moka-workflows-" + UUID().uuidString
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
    }

    private func controller() -> ProjectWindowController {
        let environment = AppEnvironment(store: ProjectStore(baseURL: storeDir.appendingPathComponent("app-data")))
        let c = ProjectWindowController(project: record, environment: environment)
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

    func testRunEntersReviewWithLaunchFixMode() throws {
        let url = "https://github.com/o/r/pull/3"
        let anchor = UUID(), other = UUID()
        var a = run("A"); a.anchorSession = anchor; a.fixMode = .auto
        var b = run("B"); b.anchorSession = other; b.fixMode = .auto
        let r = try runner([a, b])
        var set: [(UUID, FixMode)] = []
        ProjectWindowController.mirrorFinish(of: anchorRecord(anchor, .mrOpened(url), pr: .open), into: r,
                                             setFixMode: { set.append(($0, $1)) })
        XCTAssertEqual(set.map(\.0), [anchor])
        XCTAssertEqual(set.map(\.1), [.auto])
        var manual = anchorRecord(other, .mrOpened(url), pr: .open); manual.pr?.fixMode = .manual
        set = []
        ProjectWindowController.mirrorFinish(of: manual, into: r, setFixMode: { set.append(($0, $1)) })
        XCTAssertTrue(set.isEmpty, "a mode already chosen on the request stays")
        XCTAssertEqual(r.run(b.id)?.status, .inReview(url))
    }

    private func runner(_ runs: [WorkflowRun], host: FakeHost? = nil) throws -> WorkflowRunner {
        let store = WorkflowStore(directory: storeDir)
        for r in runs { try store.save(r) }
        return WorkflowRunner(store: store, sessions: host ?? FakeHost(), reviewer: FakeReviewer(), git: FakeGit(),
                              commands: FakeCommands(), roles: { _ in nil })
    }

    /// Installs `runner` once the controller's start-up is over: start-up re-checks the plugins, and with Workflows off
    /// in these settings it would remove a runner installed before it, observer and all, part-way through a test.
    private func install(_ runner: WorkflowRunner, in c: ProjectWindowController) async {
        await c.bootstrapTask?.value
        let library = WorkflowLibrary(projectRoot: root, userDirectory: storeDir.appendingPathComponent("user"))
        c.installWorkflows(runner, library: library, git: FakeGit())
    }

    func testToolHiddenUntilPluginEnabled() async throws {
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
        XCTAssertEqual(StatusBar.Tool.workflows.rawValue, "Recipes")
        XCTAssertEqual(StatusBar.Tool(savedTitle: "Workflows"), .workflows, "a title saved before the rename still finds the tool")
        XCTAssertEqual(StatusBar.Tool(savedTitle: "Pull Requests"), .review)
        XCTAssertEqual(StatusBar.Tool(savedTitle: "Recipes"), .workflows)
        XCTAssertNil(StatusBar.Tool(savedTitle: "garbage"))
        XCTAssertEqual(ProjectWindowController.initialLeftTool(saved: "Workflows", agentsAvailable: true), .workflows,
                       "the tool open when Moka last quit comes back after the rename")
        XCTAssertEqual(StatusBar.Tool.workflows.anchor, .left)
        XCTAssertEqual(StatusBar.Tool.workflows.symbol, "point.3.connected.trianglepath.dotted")
        XCTAssertEqual(StatusBar.Tool.workflows.shortcutHint, "⌃⌥W")

        // A folder that is not a repository: no workflows, whatever the settings say.
        let c = controller()
        XCTAssertNil(c.workflowRunner)
        XCTAssertTrue(c.leftStripe.isToolHidden(.workflows))
        c.showTool(.workflows)
        XCTAssertNotEqual(c.visibleTool(at: .left), .workflows)

        // Plugin on: the tool heads the Folio column, then Agents.
        await install(try runner([]), in: c)
        XCTAssertFalse(c.leftStripe.isToolHidden(.workflows))
        let top = c.leftStripe.topTools
        XCTAssertEqual(Array(top.prefix(3)), [.workflows, .agents, .taskManager], "Recipes first, then Agents; Flows were removed")
        let menuItem = try XCTUnwrap(MainMenu.build().items.lazy.compactMap { $0.submenu }
            .flatMap(\.items).first { $0.action == #selector(ProjectActions.showWorkflowsTool(_:)) })
        XCTAssertEqual(menuItem.title, "Recipes")
        XCTAssertEqual(menuItem.keyEquivalent, "w")
        XCTAssertEqual(menuItem.keyEquivalentModifierMask, [.control, .option])
        XCTAssertTrue(c.validateMenuItem(menuItem))

        // Plugin off: the tool goes away.
        c.workflowsSettingsChanged(enabled: false)
        XCTAssertNil(c.workflowRunner)
        XCTAssertTrue(c.leftStripe.isToolHidden(.workflows))
        XCTAssertFalse(c.validateMenuItem(menuItem))
    }

    func testBadgeCountsRunsNeedingUser() async throws {
        let c = controller()
        let waiting = run("Waiting")
        let r = try runner([waiting, run("Done")])
        await install(r, in: c)
        XCTAssertEqual(c.leftStripe.badge(.workflows), 0)
        r.update(waiting.id) { $0.status = .needsUser(.approval) }
        XCTAssertEqual(c.leftStripe.badge(.workflows), 1)
        r.update(waiting.id) { $0.status = .running }
        XCTAssertEqual(c.leftStripe.badge(.workflows), 0)
    }

    func testShowWorkflowsToolOpensPanelAsWorkspaceTool() async throws {
        let c = controller()
        c.switchToWorktree(path: root)
        c.showTool(.project)
        let done = run("Done")
        await install(try runner([done]), in: c)
        c.showWorkflowsTool(nil)
        XCTAssertEqual(c.visibleTool(at: .left), .workflows)
        let panel = try XCTUnwrap(c.workflowsPanel)
        let split = try XCTUnwrap(panel.superview as? PaneSplitView)
        c.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(c.mainSplit.isHidden, "a workspace tool takes the place of the main split")
        XCTAssertFalse(split.isDivided)
        XCTAssertEqual(panel.frame.width, c.mainSplit.frame.width, accuracy: 1)

        // A file opened from the panel opens in an editor beside it.
        let file = URL(fileURLWithPath: root).appendingPathComponent("notes.md")
        try "notes".write(to: file, atomically: true, encoding: .utf8)
        panel.onOpenFile?(file.path, 1)
        XCTAssertTrue(split.isDivided)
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

    func testSwitchToWorktreeFromARunStaysAfterLeavingRecipes() async throws {
        let c = controller()
        c.switchToWorktree(path: canonicalPath(root))
        c.showTool(.project)
        let worktree = canonicalPath(root) + "/wt"
        try FileManager.default.createDirectory(atPath: worktree, withIntermediateDirectories: true)
        var done = run("Done")
        done.worktree = worktree
        await install(try runner([done]), in: c)
        c.focusWorkflowRun(done.id)
        let view = try XCTUnwrap(c.workflowsPanel?.runView)
        XCTAssertEqual(view.worktreeButton.accessibilityLabel(), "Switch to Worktree")
        view.worktreeButton.performClick(nil)
        XCTAssertEqual(c.current.path, worktree)
        XCTAssertEqual(c.visibleTool(at: .left), .workflows, "the run stays on screen")
        XCTAssertEqual(view.worktreeButton.accessibilityLabel(), "Current Worktree")
        c.showTool(.project)
        XCTAssertEqual(c.current.path, worktree, "leaving Recipes keeps the worktree chosen there")
    }

    func testFinishingTheAnchorSessionFinishesTheRun() async throws {
        let anchor = UUID()
        var done = run("Done")
        done.anchorSession = anchor
        let other = run("Other")
        let r = try runner([done, other])
        ProjectWindowController.mirrorFinish(of: anchorRecord(anchor, .none), into: r)
        XCTAssertEqual(r.run(done.id)?.status, .completed, "not finished yet")
        ProjectWindowController.mirrorFinish(of: anchorRecord(anchor, .merged), into: r)
        XCTAssertEqual(r.run(done.id)?.status, .finished("Merged"))
        XCTAssertEqual(r.run(other.id)?.status, .completed, "another run's anchor")
        // A second notification changes nothing.
        ProjectWindowController.mirrorFinish(of: anchorRecord(anchor, .discarded), into: r)
        XCTAssertEqual(r.run(done.id)?.status, .finished("Merged"))

        // The panel's Finish… and delete go through the app.
        let c = controller()
        await install(r, in: c)
        let panel = try XCTUnwrap(c.makeWorkflowsPanel())
        XCTAssertNotNil(panel.onFinish)
        XCTAssertNotNil(panel.onDeleted)
    }

    private func anchorRecord(_ id: UUID, _ finish: FinishState, pr state: PullRequestStatus.State? = nil, url: String = "https://github.com/o/r/pull/3") -> AgentSessionRecord {
        var r = AgentSessionRecord(id: id, title: "Run", profileID: "none", worktreePath: root + "/wt", branch: "wf/run", baseBranch: "main",
                                   status: .idle, finish: finish)
        if let state {
            let status = PullRequestStatus(state: state, title: "T", isDraft: false, reviewDecision: nil, checksStatus: nil,
                                           hasConflicts: false, headSHA: "h", unresolvedThreads: 0)
            r.pr = SessionPullRequest(url: url, number: 3, status: status, watching: state == .open)
        } else if case .mrOpened = finish {
            r.pr = SessionPullRequest(url: url, number: 3)
        }
        return r
    }

    func testMirrorInReviewThenMerged() throws {
        let url = "https://github.com/o/r/pull/3"
        XCTAssertEqual(ProjectWindowController.workflowOutcome(anchorRecord(UUID(), .none)).inReview, nil)
        XCTAssertEqual(ProjectWindowController.workflowOutcome(anchorRecord(UUID(), .mrOpened(url))).inReview, url)
        XCTAssertNil(ProjectWindowController.workflowOutcome(anchorRecord(UUID(), .mrOpened(url))).finished)
        var legacy = anchorRecord(UUID(), .mrOpened("https://example.com/x")); legacy.pr = nil
        XCTAssertEqual(ProjectWindowController.workflowOutcome(legacy).finished, "Merge request opened", "no tracked PR: as before")

        let anchor = UUID()
        var a = run("A"); a.anchorSession = anchor
        let r = try runner([a])
        ProjectWindowController.mirrorFinish(of: anchorRecord(anchor, .mrOpened(url)), into: r)
        XCTAssertEqual(r.run(a.id)?.status, .inReview(url))
        ProjectWindowController.mirrorFinish(of: anchorRecord(anchor, .mrOpened(url), pr: .open), into: r)
        XCTAssertEqual(r.run(a.id)?.status, .inReview(url), "still in review")
        ProjectWindowController.mirrorFinish(of: anchorRecord(anchor, .mrOpened(url), pr: .merged), into: r)
        XCTAssertEqual(r.run(a.id)?.status, .finished("Merged"))

        for (finish, pr, outcome) in [(FinishState.mrOpened(url), PullRequestStatus.State?.some(.closed), "Closed"),
                                      (.discarded, nil, "Discarded"), (.merged, nil, "Merged"),
                                      (.discarded, .open, "Discarded")] {
            let id = UUID()
            var b = run("B"); b.anchorSession = id
            let rb = try runner([b])
            ProjectWindowController.mirrorFinish(of: anchorRecord(id, finish, pr: pr), into: rb)
            XCTAssertEqual(rb.run(b.id)?.status, .finished(outcome), "\(finish) \(String(describing: pr))")
        }
    }

    func testDeleteRunWithOpenPRAsks() async throws {
        let s = try await stepSessions(.inReview("https://github.com/o/r/pull/3"))
        s.manager.markFinished(s.anchor, .mrOpened("https://github.com/o/r/pull/3"))
        var asked: [[String]] = []
        s.controller.alertResponder = { alert in asked.append(alert.buttons.map(\.title)); return .alertThirdButtonReturn }
        let all = WorkflowRunDeletion(anchor: s.anchor, sessions: [s.a, s.b], removeWorktree: true)
        await s.controller.deleteWorkflowRunSessions(all)?.value
        XCTAssertEqual(asked, [["Close the PR Too", "Leave It Open", "Cancel"]])
        XCTAssertTrue(s.manager.sessions.contains { $0.id == s.anchor }, "cancel keeps the anchor and its worktree")

        asked = []
        s.controller.alertResponder = { alert in asked.append(alert.buttons.map(\.title)); return .alertSecondButtonReturn }
        await s.controller.deleteWorkflowRunSessions(all)?.value
        XCTAssertEqual(asked.count, 1)
        XCTAssertFalse(s.manager.sessions.contains { $0.id == s.anchor }, "left open: the anchor is deleted")
    }

    /// Recipes in the centre is two islands (list, detail) with the window's radius and gap.
    func testRecipesTakeTheIslandRadius() async throws {
        let c = controller()
        let r = try runner([run("Active")])
        await install(r, in: c)
        c.showTool(.workflows)
        let panel = try XCTUnwrap(c.workflowsPanel)
        let dark = c.window?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let style = ThemeRegistry.shared.resolvedStyle(dark: dark, settings: c.environment.settings)
        let radius: CGFloat = style.islands ? CGFloat(style.cornerRadius) : 0
        XCTAssertEqual(panel.sidebar.cornerRadius, radius)
        XCTAssertEqual(panel.detailCornerRadius, radius)
        if ProcessInfo.processInfo.environment["MOKA_SNAPSHOT_DIR"] != nil, let window = c.window {
            window.setFrame(NSRect(x: 0, y: 0, width: 1280, height: 716), display: true)
            for _ in 0..<6 { window.contentView?.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
            ViewSnapshot.writeWindow(window, dark: dark, name: "workspace-recipes")
        }
    }

    func testDisablingPluginSuspendsRuns() async throws {
        let c = controller()
        let active = run("Active")
        let r = try runner([active])
        await install(r, in: c)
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
        await install(r2, in: c)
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
        /// The sessions of step `a` (done) and step `b` (running), a session started in the Agents tab, and a workflow
        /// session no run owns (its run was deleted).
        let a: UUID, b: UUID, direct: UUID, orphan: UUID
        let manager: SessionManager
    }

    /// A run of steps `a` (done) and `b` (running) in `status`, its sessions in the project's Agents tab.
    private func stepSessions(_ status: RunStatus) async throws -> StepSessions {
        let c = controller()
        try XCTSkipUnless(c.agentsEnabled, "the agents plugin is switched off in Settings")
        func session(_ title: String, _ origin: SessionOrigin) -> AgentSessionRecord {
            var r = AgentSessionRecord(title: title, profileID: "none", worktreePath: root + "/wt", branch: "wf/run",
                                       baseBranch: "main", status: .idle)
            r.startedFrom = origin
            return r
        }
        let anchor = session("Run", .workflow), a = session("Run · a", .workflow), b = session("Run · b", .workflow)
        let direct = session("Started here", .agents), orphan = session("Deleted run", .workflow)
        let sessionStore = SessionStore(directory: storeDir.appendingPathComponent("sessions"))
        sessionStore.save([anchor, a, b, direct, orphan])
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
        await install(r, in: c)
        r.update(seeded.id) { run in
            run.status = status
            run.executions["a"] = NodeExecution(key: "a", nodeID: "a", state: .done, sessionID: a.id)
            run.executions["b"] = NodeExecution(key: "b", nodeID: "b", state: .running, sessionID: b.id)
        }
        let panel = try XCTUnwrap(c.makeAgentsPanel())
        return StepSessions(controller: c, runner: r, run: seeded.id, anchor: anchor.id, panel: panel,
                            a: a.id, b: b.id, direct: direct.id, orphan: orphan.id, manager: manager)
    }

    func testWorkflowSessionNoRunOwnsCanBeFinishedAndDeleted() async throws {
        let s = try await stepSessions(.completed)
        func actions(_ id: UUID) -> [String] { s.panel.contextMenuTitles(for: id).filter { ["Finish…", "Delete"].contains($0) } }
        XCTAssertEqual(actions(s.a), [], "a step's session belongs to its run")
        XCTAssertEqual(actions(s.anchor), [], "the run's anchor belongs to its run")
        XCTAssertEqual(actions(s.orphan), ["Finish…", "Delete"], "no run owns it")

        // Once the run is gone, its anchor (kept with the worktree) is the user's.
        s.runner.update(s.run) { $0.anchorSession = nil }
        XCTAssertEqual(actions(s.anchor), ["Finish…", "Delete"])

        // Without the plugin, no run is known: workflow sessions stay hidden from Finish and Delete.
        s.controller.workflowsSettingsChanged(enabled: false)
        XCTAssertEqual(actions(s.orphan), [])
    }

    func testDeletingARunDeletesItsSessions() async throws {
        let s = try await stepSessions(.completed)
        func exists(_ id: UUID) -> Bool { s.manager.sessions.contains { $0.id == id } }

        // Run only: the steps' sessions go, the anchor stays with the worktree.
        let runOnly = WorkflowRunDeletion(anchor: s.anchor, sessions: [s.a, s.b], removeWorktree: false)
        await s.controller.deleteWorkflowRunSessions(runOnly)?.value
        XCTAssertFalse(exists(s.a))
        XCTAssertFalse(exists(s.b))
        XCTAssertTrue(exists(s.anchor), "kept: the worktree stays reachable in the Agents tab")
        XCTAssertTrue(exists(s.direct))

        // Run and worktree: the anchor goes too.
        let all = WorkflowRunDeletion(anchor: s.anchor, sessions: [s.a, s.b], removeWorktree: true)
        await s.controller.deleteWorkflowRunSessions(all)?.value
        XCTAssertFalse(exists(s.anchor))
        XCTAssertTrue(exists(s.direct))
        XCTAssertTrue(exists(s.orphan))
    }

    func testComposerLockedForNonRunningStepWhileRunActive() async throws {
        let s = try await stepSessions(.running)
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
                                 .needsUser(.loopCap), .needsUser(.nothingToReview), .needsUser(.reviewIncomplete), .completed, .finished("Merged")]
        for status in open {
            s.runner.update(s.run) { $0.status = status }
            XCTAssertNil(s.panel.composerLock(s.a), "\(status)")
            XCTAssertNil(s.panel.composerLock(s.anchor), "\(status)")
        }
    }

    func testRunningStepSessionIsNotLocked() async throws {
        let s = try await stepSessions(.running)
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

    func testComposerLockFollowsTheRunLive() async throws {
        let s = try await stepSessions(.running)
        s.panel.select(s.a)
        let detail = s.panel.detailView
        XCTAssertFalse(detail.composerEnabledForTesting)
        s.runner.update(s.run) { $0.status = .paused(nil) }
        XCTAssertTrue(detail.composerEnabledForTesting, "paused: the user may talk to any step")
        s.runner.update(s.run) { $0.status = .running }
        XCTAssertFalse(detail.composerEnabledForTesting, "resumed: locked again")
        XCTAssertEqual(detail.composerPlaceholderForTesting, ProjectWindowController.workflowComposerLockMessage)
    }

    func testMessagingAfterPauseMarksContinuedByUser() async throws {
        let s = try await stepSessions(.paused(nil))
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
        let s = try await stepSessions(.running)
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

    func testWorkflowSourceOfferedWhileThePluginIsOn() async throws {
        let s = try await stepSessions(.completed)
        XCTAssertTrue(s.panel.workflowsAvailable)
        XCTAssertEqual(s.panel.sourcesMenuForTesting.items.first { $0.title == "Recipes" }?.isHidden, false)
        XCTAssertNil(s.panel.contextMenuTitles(for: s.a).first { $0 == "Delete" || $0 == "Finish…" })
        s.controller.workflowsSettingsChanged(enabled: false)
        XCTAssertFalse(s.panel.workflowsAvailable)
        XCTAssertEqual(s.panel.sourcesMenuForTesting.items.first { $0.title == "Recipes" }?.isHidden, true)
        XCTAssertNil(s.panel.composerLock(s.a), "no runner, no lock")
    }

    // MARK: Task Manager

    private let task = TaskRecord(title: "Fix the cart", description: "The cart total ignores discounts.")

    /// Starts a workflow from `task` (nil: the menu's Run Recipe…): the quick start's sheet. `recipe` (an entry id)
    /// is then chosen in its recipe menu, and the sheet for that recipe returned.
    private func launchSheet(from task: TaskRecord?, recipe: String? = nil, in c: ProjectWindowController) async throws -> LaunchSheet {
        var presented: [LaunchSheet] = []
        c.workflowLaunchPresenter = { presented.append($0) }
        if let task { c.startWorkflow(from: task) } else { c.quickStartWorkflow(nil) }
        for _ in 0..<200 where presented.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        let first = try XCTUnwrap(presented.first, "the sheet opens without a recipe chooser")
        guard let recipe, recipe != first.entryID else { return first }
        first.chooseRecipeForTesting(recipe)
        for _ in 0..<200 where presented.count < 2 { try await Task.sleep(nanoseconds: 10_000_000) }
        return try XCTUnwrap(presented.last.flatMap { $0 === first ? nil : $0 })
    }

    func testStartWorkflowFromTaskOpensTheQuickFixSheet() async throws {
        let recipes = URL(fileURLWithPath: root).appendingPathComponent(".moka/workflows")
        try FileManager.default.createDirectory(at: recipes, withIntermediateDirectories: true)
        try "{".write(to: recipes.appendingPathComponent("broken.workflow.json"), atomically: true, encoding: .utf8)
        let c = controller()
        await install(try runner([]), in: c)
        c.showTool(.project)

        let sheet = try await launchSheet(from: task, in: c)
        XCTAssertEqual(c.visibleTool(at: .left), .workflows, "the Recipes tool shows, where the run will appear")
        XCTAssertEqual(sheet.entryID, "builtIn/quick-fix", "Flows' plan → code → review is the first-time default")
        XCTAssertEqual(sheet.inputValue("task"), "Fix the cart\n\nThe cart total ignores discounts.")
        XCTAssertEqual(sheet.titleText, "Fix the cart")
        XCTAssertEqual(sheet.taskOrigin, task.origin)
        XCTAssertTrue(sheet.recipeTitles.contains("feature-pipeline"))
        XCTAssertFalse(sheet.recipeTitles.contains("broken"), "an invalid recipe cannot be chosen")

        // Another recipe keeps what came from the task.
        let pipeline = try await launchSheet(from: task, recipe: "builtIn/feature-pipeline", in: c)
        XCTAssertEqual(pipeline.entryID, "builtIn/feature-pipeline")
        XCTAssertEqual(pipeline.inputValue("task"), "Fix the cart\n\nThe cart total ignores discounts.")
        XCTAssertEqual(pipeline.taskOrigin, task.origin)

        // The Workflows tool's own Run… still offers the chooser, which lists the broken recipe disabled.
        let panel = try XCTUnwrap(c.workflowsPanel)
        panel.chooseRecipe { _ in }
        let rows = try XCTUnwrap(panel.recipeChooser).rows
        XCTAssertEqual(rows.first { $0.id == "project/broken" }?.enabled, false)
        XCTAssertEqual(rows.first { $0.id == "builtIn/feature-pipeline" }?.source, "Built-in")
    }

    func testQuickStartRemembersTheLastRecipeStarted() async throws {
        let c = controller()
        await install(try runner([]), in: c)
        defer { UserDefaults.standard.removeObject(forKey: c.workflowLastRecipeKey) }
        UserDefaults.standard.removeObject(forKey: c.workflowLastRecipeKey)
        let sheet = try await launchSheet(from: nil, recipe: "builtIn/investigate", in: c)
        sheet.setInput("brief", "Why is checkout slow?")
        XCTAssertTrue(sheet.isStartEnabled)
        sheet.tapStart()
        XCTAssertEqual(UserDefaults.standard.string(forKey: c.workflowLastRecipeKey), "builtIn/investigate")
        let next = try await launchSheet(from: nil, in: c)
        XCTAssertEqual(next.entryID, "builtIn/investigate")
        XCTAssertTrue(MainMenu.build().items.lazy.compactMap { $0.submenu }.flatMap(\.items)
            .contains { $0.action == #selector(ProjectActions.quickStartWorkflow(_:)) && $0.title == "Run Recipe…" })
    }

    func testStartWorkflowPrefillFallsBackToFirstPromptInput() async throws {
        func recipe(_ inputs: [String: WorkflowInput]) -> WorkflowRecipe {
            WorkflowRecipe(version: 1, name: "r", description: nil, inputs: inputs, steps: [])
        }
        XCTAssertEqual(LaunchSheet.taskInputName(recipe(["zeta": .init(kind: .prompt), "alpha": .init(kind: .string),
                                                         "beta": .init(kind: .prompt)])), "beta")
        XCTAssertEqual(LaunchSheet.taskInputName(recipe(["task": .init(kind: .string), "a": .init(kind: .prompt)])), "task")
        XCTAssertNil(LaunchSheet.taskInputName(recipe(["path": .init(kind: .file)])))
        XCTAssertNil(LaunchSheet.taskInputName(recipe([:])))

        // investigate's only input is the prompt `brief`; a task without a description gives its title alone.
        let c = controller()
        await install(try runner([]), in: c)
        let sheet = try await launchSheet(from: TaskRecord(title: "Why is checkout slow?"), recipe: "builtIn/investigate", in: c)
        XCTAssertEqual(sheet.entryID, "builtIn/investigate")
        XCTAssertEqual(sheet.inputValue("brief"), "Why is checkout slow?")
    }

    func testStartWorkflowHiddenWhenPluginOff() async throws {
        // The board offers Run Recipe only while workflows are available.
        let board = TaskManagerPanel(frame: NSRect(x: 0, y: 0, width: 900, height: 500))
        board.configure(tasks: [task], source: .local, jiraEnabled: false)
        var started: TaskRecord?
        board.onStartWorkflow = { started = $0 }
        board.startWorkflow(task)
        XCTAssertNil(started)
        board.workflowsAvailable = true
        board.startWorkflow(task)
        XCTAssertEqual(started?.id, task.id)

        let c = controller()
        c.showTool(.taskManager)
        let tasks = try XCTUnwrap(c.taskManagerController)
        XCTAssertFalse(tasks.workflowsAvailable, "no runner: no Run Recipe…")
        await install(try runner([]), in: c)
        XCTAssertTrue(tasks.workflowsAvailable)
        c.workflowsSettingsChanged(enabled: false)
        XCTAssertFalse(tasks.workflowsAvailable)
        c.showTool(.taskManager)
        c.startWorkflow(from: task)
        XCTAssertNotEqual(c.visibleTool(at: .left), .workflows)
        XCTAssertNil(c.workflowsPanel)
    }

    func testTaskOriginPersistedAndAnchorLinkedToTheTask() async throws {
        let c = controller()
        c.showTool(.taskManager)
        let board = try XCTUnwrap(c.taskManagerController)
        let stored = try board.localStore.insert(TaskRecord(title: "Fix the cart"))
        await board.refresh()
        let host = FakeHost()
        let anchor = UUID()
        host.workspace = WorkflowWorkspaceInfo(anchorSession: anchor, worktree: root + "/wt", branch: "wf/fix-the-cart")
        let r = try runner([], host: host)
        await install(r, in: c)
        let recipe = WorkflowRecipe(version: 1, name: "empty", description: nil, inputs: [:], steps: [])
        let launched = expectation(description: "launched")
        c.onWorkflowLaunched = { _ in launched.fulfill() }
        c.launchWorkflow(LaunchRequest(recipe: recipe, recipeText: "", scope: .project, title: "Fix the cart",
                                       inputs: [:], agents: [:], taskOrigin: stored.origin))
        await fulfillment(of: [launched], timeout: 5)
        let run = try XCTUnwrap(r.runs.first)
        XCTAssertEqual(run.taskOrigin, stored.origin)
        XCTAssertEqual(WorkflowStore(directory: storeDir).loadAll().first?.taskOrigin, stored.origin, "saved with the run")

        // As a flow links its coder's session, the run links its anchor session (the one Finish… works on).
        var linked: UUID?
        for _ in 0..<100 where linked == nil {
            linked = try await board.localStore.listTasks().first { $0.id == stored.id }?.linkedSessionID
            if linked == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        }
        XCTAssertEqual(linked, anchor)
    }

    func testRunsMoveTheirLocalTask() async throws {
        let c = controller()
        let board = try XCTUnwrap(c.ensureTaskManagerController())
        let stored = try board.localStore.insert(TaskRecord(title: "Fix the cart"))
        let host = FakeHost()
        host.workspace = WorkflowWorkspaceInfo(anchorSession: UUID(), worktree: root + "/wt", branch: "wf/fix-the-cart")
        let r = try runner([], host: host)
        await install(r, in: c)
        func status() async throws -> TaskStatus? { try await board.localStore.listTasks().first?.status }
        let recipe = WorkflowRecipe(version: 1, name: "empty", description: nil, inputs: [:], steps: [])
        let launched = expectation(description: "launched")
        c.onWorkflowLaunched = { _ in launched.fulfill() }
        c.launchWorkflow(LaunchRequest(recipe: recipe, recipeText: "", scope: .project, title: "Fix the cart",
                                       inputs: [:], agents: [:], taskOrigin: stored.origin))
        await fulfillment(of: [launched], timeout: 5)
        let id = try XCTUnwrap(r.runs.first?.id)
        r.update(id) { $0.status = .running }
        var current = try await status()
        XCTAssertNotEqual(current, .todo, "the launch moved the card")
        r.update(id) { $0.status = .completed }
        current = try await status()
        XCTAssertEqual(current, .review)
        r.markFinished(id, outcome: "Merged")
        current = try await status()
        XCTAssertEqual(current, .done)
    }

    func testTaskBoardShowsRunActivityAndOpensTheRun() async throws {
        let c = controller()
        c.showTool(.taskManager)
        let board = try XCTUnwrap(c.taskManagerController)
        let stored = try board.localStore.insert(TaskRecord(title: "Fix the cart"))
        var waiting = run("Waiting")
        waiting.taskOrigin = stored.origin
        let other = run("Other")
        let r = try runner([other, waiting])
        await install(r, in: c)
        r.update(waiting.id) { $0.status = .needsUser(.approval) }
        await board.refresh()

        let activity = try XCTUnwrap(board.panel.activity(for: stored).first)
        XCTAssertEqual(activity.label, "Recipe · Needs approval")
        board.panel.openActivity(activity)
        XCTAssertEqual(c.visibleTool(at: .left), .workflows)
        XCTAssertEqual(c.workflowsPanel?.selectedRunID, waiting.id)
        XCTAssertEqual(c.workflowsPanel?.runView?.provenanceText.hasPrefix("Task \(stored.key) · Fix the cart"), true,
                       "the run shows the task it started from in its provenance row")

        r.update(waiting.id) { $0.status = .running }
        XCTAssertEqual(board.panel.activity(for: stored).first?.label, "Recipe · Running")
        r.markFinished(waiting.id, outcome: "Merged")
        XCTAssertTrue(board.panel.activity(for: stored).isEmpty)
    }

    // MARK: Notifications

    /// The notifications `c` posts, as (title, body, run id), with notifications switched on whatever Settings say.
    private func capture(_ c: ProjectWindowController) -> () -> [(String, String, String?)] {
        c.agentNotificationsOverride = true
        final class Box { var delivered: [(String, String, String?)] = [] }
        let box = Box()
        let project = record.id.uuidString
        c.agentCenter = AgentCenter { request in
            XCTAssertEqual(request.content.userInfo["project"] as? String, project)
            box.delivered.append((request.content.title, request.content.body,
                                  request.content.userInfo["workflowRun"] as? String))
        }
        return { box.delivered }
    }

    func testNotificationWhenRunNeedsUser() async throws {
        let c = controller()
        let delivered = capture(c)
        let active = run("Fix the cart", status: .running)
        let r = try runner([active])
        r.update(active.id) { $0.status = .running }
        await install(r, in: c)
        let reasons: [(NeedsUserReason, String)] = [
            (.approval, "Review and approve to continue"),
            (.questions, "Answer the step’s questions"),
            (.loopCap, "A loop reached its pass limit. Decide how to proceed."),
            (.nothingToReview, "No changes to review. Check the coder’s work."),
            (.reviewIncomplete, "Some changes were not reviewed. Decide whether to go on."),
            (.sessionWaiting, "The agent is waiting for input or permission"),
        ]
        for (reason, _) in reasons {
            r.update(active.id) { $0.status = .needsUser(reason) }
            // Updates that leave the status as it is (events, executions, a refresh) post nothing more.
            r.update(active.id, event: ("still waiting", "info")) { _ in }
            r.notify(active.id)
        }
        XCTAssertEqual(delivered().map(\.1), reasons.map(\.1))
        XCTAssertTrue(delivered().allSatisfy { $0.0 == "Fix the cart" && $0.2 == active.id.uuidString })
    }

    func testCompletedAndFailedNotifyButPausedAndStoppedDoNot() async throws {
        let c = controller()
        let delivered = capture(c)
        let active = run("Fix the cart", status: .running)
        let r = try runner([active])
        r.update(active.id) { $0.status = .running }
        await install(r, in: c)
        r.update(active.id) { $0.status = .paused(nil) }
        r.update(active.id) { $0.status = .stopped }
        XCTAssertTrue(delivered().isEmpty, "the user paused or stopped the run")
        r.update(active.id) { $0.status = .running }
        r.update(active.id) { $0.status = .completed }
        r.update(active.id) { $0.status = .running }
        r.update(active.id) { $0.status = .failed("The tests failed") }
        r.update(active.id) { $0.status = .finished("Merged") }
        XCTAssertEqual(delivered().map(\.1), ["Completed. Ready to finish.", "Failed: The tests failed"])
    }

    func testNoRenotifyOnRelaunchOfRunNeedingUser() async throws {
        let c = controller()
        let delivered = capture(c)
        // Relaunch: the runs come back from the store; one was already waiting when the window starts observing.
        let restored = run("Restored", status: .needsUser(.approval))
        let waiting = run("Waiting", status: .running)
        let r = try runner([restored, waiting])
        r.update(waiting.id) { $0.status = .needsUser(.questions) }
        await install(r, in: c)
        r.notify(restored.id)
        r.notify(waiting.id)
        r.update(waiting.id) { $0.status = .needsUser(.questions) }
        XCTAssertTrue(delivered().isEmpty)
        XCTAssertEqual(c.workflowStatuses[waiting.id], .needsUser(.questions))
        // A real change does notify (notifications are on).
        r.update(waiting.id) { $0.status = .failed("x") }
        XCTAssertEqual(delivered().count, 1)

        // Plugin off: no notifications.
        c.workflowsSettingsChanged(enabled: false)
        XCTAssertTrue(c.workflowStatuses.isEmpty)
        r.update(waiting.id) { $0.status = .needsUser(.approval) }
        r.update(waiting.id) { $0.status = .completed }
        XCTAssertEqual(delivered().count, 1)
    }

    func testNothingPostedWhenNotificationsAreOff() async throws {
        let c = controller()
        let delivered = capture(c)
        c.agentNotificationsOverride = false
        let active = run("Fix the cart", status: .running)
        let r = try runner([active])
        r.update(active.id) { $0.status = .running }
        await install(r, in: c)
        r.update(active.id) { $0.status = .needsUser(.approval) }
        r.update(active.id) { $0.status = .completed }
        r.update(active.id) { $0.status = .failed("x") }
        XCTAssertTrue(delivered().isEmpty)
    }

    func testStepSessionBannersCarryTheRun() async throws {
        let s = try await stepSessions(.running)
        let manager = try XCTUnwrap(s.controller.agentManager)
        let delivered = capture(s.controller)
        func set(_ id: UUID, _ status: SessionStatus) {
            manager.setStatusForTesting(id, status)
            s.controller.agentSessionChanged(id)
        }
        // The running step's turn ending, or failing, moves its working run on; the run's own banner tells how it ends.
        set(s.b, .doneUnreviewed)
        set(s.b, .failed)
        XCTAssertTrue(delivered().isEmpty)
        // A session no run has keeps its banners.
        set(s.direct, .failed)
        XCTAssertEqual(delivered().count, 1)
        XCTAssertNil(delivered().last?.2)
        // The running step's session waiting for the user: its banner names the run, and a click shows the run.
        set(s.b, .needsInput)
        XCTAssertEqual(delivered().count, 2)
        XCTAssertEqual(delivered().last?.0, "Run")
        XCTAssertEqual(delivered().last?.2, s.run.uuidString)
        // The run's own "waiting" banner is left to the session's.
        s.runner.update(s.run) { $0.status = .needsUser(.sessionWaiting) }
        XCTAssertEqual(delivered().count, 2)

        // A run that is not working leaves its sessions to the user: a turn they run there keeps its banner.
        s.runner.update(s.run) { r in
            r.status = .completed
            r.executions["b"]?.state = .done
        }
        let afterCompleted = delivered().count   // the run's "Completed" banner
        set(s.a, .doneUnreviewed)
        XCTAssertEqual(delivered().count, afterCompleted + 1)
        XCTAssertEqual(delivered().last?.1, "Finished — ready for review")
        XCTAssertNil(delivered().last?.2)
    }

    func testRunWaitingBannerWhenItsSessionWaitedWhilePaused() async throws {
        let s = try await stepSessions(.paused(nil))
        let manager = try XCTUnwrap(s.controller.agentManager)
        let delivered = capture(s.controller)
        // The step's session comes to need the user while the run is paused: its own banner, at that time.
        manager.setStatusForTesting(s.b, .needsInput)
        s.controller.agentSessionChanged(s.b)
        XCTAssertEqual(delivered().count, 1)
        // Resumed, the run waits for that session: no new session banner (its status did not change), so the run posts.
        s.runner.update(s.run) { r in
            r.status = .needsUser(.sessionWaiting)
            r.executions["b"]?.state = .needsUser
            r.executions["b"]?.needs = .sessionWaiting
        }
        XCTAssertEqual(delivered().count, 2)
        XCTAssertEqual(delivered().last?.1, "The agent is waiting for input or permission")
        XCTAssertEqual(delivered().last?.2, s.run.uuidString)
    }

    func testWorkflowSessionBannersAsUsualWhenThePluginIsOff() async throws {
        let s = try await stepSessions(.running)
        let manager = try XCTUnwrap(s.controller.agentManager)
        let delivered = capture(s.controller)
        s.controller.workflowsSettingsChanged(enabled: false)
        manager.setStatusForTesting(s.b, .doneUnreviewed)
        s.controller.agentSessionChanged(s.b)
        manager.setStatusForTesting(s.a, .needsInput)
        s.controller.agentSessionChanged(s.a)
        XCTAssertEqual(delivered().map(\.0), ["Run · b", "Run · a"], "plain session banners")
        XCTAssertTrue(delivered().allSatisfy { $0.2 == nil })
    }

    func testTaskActivityListsRunsInsteadOfTheirSessions() {
        let task = TaskRecord(title: "Fix the cart")
        var waiting = run("Waiting", status: .needsUser(.questions))
        waiting.taskOrigin = task.origin
        let paused = run("Paused", status: .paused(nil))
        var step = AgentSessionRecord(title: "Waiting · a", profileID: "none", worktreePath: root, branch: "b",
                                      baseBranch: "main", status: .working)
        step.taskOrigin = task.origin
        var direct = AgentSessionRecord(title: "Direct", profileID: "none", worktreePath: root, branch: "c",
                                        baseBranch: "main", status: .working)
        direct.taskOrigin = task.origin
        let activity = TaskActivity.summary(for: task, runs: [waiting, paused], sessions: [step, direct],
                                            isRunSession: { $0 == step.id })
        XCTAssertEqual(activity.map(\.id), [waiting.id, direct.id], "a run stands for its sessions; another task's run is not listed")
        XCTAssertEqual(activity.first?.label, "Recipe · Needs answers")
        XCTAssertEqual(activity.first?.needsUser, true)
        for status: RunStatus in [.completed, .failed("x"), .stopped, .finished("Merged")] {
            waiting.status = status
            XCTAssertTrue(TaskActivity.summary(for: task, runs: [waiting], sessions: []).isEmpty, "\(status)")
        }
    }

    func testSessionsOfRunsNotListedStayInTheTaskActivity() async throws {
        let s = try await stepSessions(.running)
        let listed = ProjectWindowController.isListedRunSession
        XCTAssertTrue(listed(s.a, s.runner))
        XCTAssertTrue(listed(s.anchor, s.runner))
        XCTAssertFalse(listed(s.direct, s.runner))
        // A completed (or stopped, failed, finished) run is not on the board: its sessions the user works in are.
        for status: RunStatus in [.completed, .stopped, .failed("x"), .finished("Merged")] {
            s.runner.update(s.run) { $0.status = status }
            XCTAssertFalse(listed(s.a, s.runner), "\(status)")
            XCTAssertFalse(listed(s.anchor, s.runner), "\(status)")
        }
    }

    func testNotificationSettingAndForegroundRun() {
        let run = UUID(), other = UUID()
        let should = ProjectWindowController.shouldNotifyWorkflow
        XCTAssertFalse(should(false, false, false, nil, run), "Settings › notifications are off")
        XCTAssertFalse(should(true, true, true, run, run), "the user is looking at the run")
        XCTAssertTrue(should(true, true, true, other, run))
        XCTAssertTrue(should(true, true, false, run, run))
        XCTAssertTrue(should(true, false, true, run, run))
        XCTAssertNil(ProjectWindowController.workflowNotificationBody(.paused("Interrupted by quit")))
        XCTAssertNil(ProjectWindowController.workflowNotificationBody(.running))
        XCTAssertEqual(ProjectWindowController.workflowNotificationBody(.failed("")), "Failed")
        XCTAssertEqual(ProjectWindowController.workflowNotificationBody(.completed, unresolved: "verify did not pass"),
                       "Completed, but verify did not pass. Look at it before you finish.")
    }

    func testNotificationClickSelectsTheRun() async throws {
        let c = controller()
        let delivered = capture(c)
        let other = run("Other")
        let waiting = run("Waiting", status: .needsUser(.approval))
        let r = try runner([other, waiting])
        await install(r, in: c)
        c.showTool(.workflows)
        c.workflowsPanel?.select(run: other.id)
        c.showTool(.project)
        let info = ["project": record.id.uuidString, "workflowRun": waiting.id.uuidString]
        c.agentCenter.handle(info: info, action: UNNotificationDefaultActionIdentifier)
        XCTAssertEqual(c.visibleTool(at: .left), .workflows)
        XCTAssertEqual(c.workflowsPanel?.selectedRunID, waiting.id)

        // A deleted run: the click does nothing.
        await r.delete(waiting.id)
        XCTAssertNil(c.workflowStatuses[waiting.id])
        c.showTool(.project)
        c.agentCenter.handle(info: info, action: UNNotificationDefaultActionIdentifier)
        XCTAssertEqual(c.visibleTool(at: .left), .project)
        XCTAssertTrue(delivered().isEmpty)
    }
}
