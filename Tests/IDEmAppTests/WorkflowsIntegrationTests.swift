import XCTest
import AppKit
@testable import IDEmApp
import IDEmCore
import IDEmAgents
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

    override func setUp() async throws {
        root = NSTemporaryDirectory() + "idem-workflows-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        storeDir = URL(fileURLWithPath: root + "-store", isDirectory: true)
        record = ProjectRecord(name: "workflows", rootPath: root)
    }

    override func tearDown() async throws {
        for c in controllers { c.close() }
        controllers = []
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
}
