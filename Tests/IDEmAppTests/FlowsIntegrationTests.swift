import XCTest
import AppKit
import UserNotifications
@testable import IDEmApp
import IDEmCore
import IDEmAgents
import IDEmCodeReview
import IDEmGit
import IDEmTasks
@testable import IDEmFlows

// MARK: - Fakes

@MainActor private final class FakeSessions: FlowSessionHost {
    func startSession(title: String, prompt: String, choice: FlowStageChoice, worktree: FlowWorktree, readOnly: Bool,
                      taskOrigin: TaskOrigin?) async throws -> UUID { UUID() }
    func send(_ id: UUID, prompt: String) async {}
    func status(_ id: UUID) -> SessionStatus? { nil }
    func lastReply(_ id: UUID) -> String? { nil }
    func agentReplies(_ id: UUID) -> [String] { [] }
    func lastError(_ id: UUID) -> String? { nil }
    func currentSession(_ id: UUID) -> UUID { aliases[id] ?? id }
    func currentModel(_ id: UUID) -> String? { nil }
    func turnUsage(_ id: UUID) -> TokenUsage? { nil }
    var aliases: [UUID: UUID] = [:]
    func worktreePath(_ id: UUID) -> String? { nil }
    func cancel(_ id: UUID) {}
    func close(_ id: UUID) {}
    func isXal(_ profileID: String) -> Bool { false }
    func onSessionChange(_ f: @escaping (UUID) -> Void) {}
}

@MainActor private final class FakeReviewer: FlowReviewer {
    struct Unused: Error {}
    func review(key: String, title: String, base: String, worktree: String, choice: FlowStageChoice,
                onProgress: @escaping @MainActor (String) -> Void,
                onUsage: @escaping @MainActor (TokenUsage) -> Void) async throws -> StoredReview { throw Unused() }
    func removeReviews(flowID: UUID) {}
}

@MainActor private final class FakeWorkspace: FlowWorkspace {
    func makePlannerWorktree(base: String) async throws -> String { "" }
    func removePlannerWorktree(_ path: String) async {}
    func diffStat(base: String, worktree: String) async -> String { "" }
    func changedFiles(base: String, worktree: String) async -> [FlowChangedFile] { [] }
    func fileVersions(base: String, worktree: String, path: String) async -> (old: String, new: String) { ("", "") }
    func headCommit() async throws -> String { "abc" }
    func isDirty() async -> Bool { false }
}

@MainActor private final class CountingJiraProvider: TaskProvider {
    let source: TaskSource = .jira
    let displayName = "Jira"
    let task: TaskRecord
    private(set) var refreshCount = 0

    init(task: TaskRecord) { self.task = task }
    func listTasks() async throws -> [TaskRecord] { [task] }
    func refresh() async throws -> [TaskRecord] {
        refreshCount += 1
        return [task]
    }
    func create(title: String, description: String) async throws -> TaskRecord { throw TaskProviderError.notFound }
    func update(_ task: TaskRecord) async throws -> TaskRecord { throw TaskProviderError.notFound }
    func delete(_ task: TaskRecord) async throws { throw TaskProviderError.notFound }
    func move(_ task: TaskRecord, to status: TaskStatus) async throws -> TaskRecord { throw TaskProviderError.notFound }
}

// MARK: - Tests

@MainActor
final class FlowsIntegrationTests: XCTestCase {
    private var root = ""
    private var storeDir: URL!
    private var record: ProjectRecord!
    private var controllers: [ProjectWindowController] = []

    override func setUp() async throws {
        root = NSTemporaryDirectory() + "idem-flows-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        storeDir = URL(fileURLWithPath: root + "-store", isDirectory: true)
        record = ProjectRecord(name: "flows", rootPath: root)
    }

    override func tearDown() async throws {
        for c in controllers {
            if let sheet = c.window?.attachedSheet { c.window?.endSheet(sheet) }
            c.close()
        }
        controllers = []
        try? FileManager.default.removeItem(atPath: root)
        try? FileManager.default.removeItem(at: storeDir)
        let projects = AppEnvironment.shared.store.baseURL.appendingPathComponent("projects")
        for suffix in [".json", "-flows", "-agents", "-tasks"] {
            try? FileManager.default.removeItem(at: projects.appendingPathComponent(record.id.uuidString + suffix))
        }
    }

    private func controller() -> ProjectWindowController {
        let c = ProjectWindowController(project: record)
        controllers.append(c)
        return c
    }

    private func orchestrator(_ flows: [Flow]) throws -> FlowOrchestrator {
        let store = FlowStore(directory: storeDir)
        for f in flows { try store.save(f) }
        return FlowOrchestrator(store: store, sessions: FakeSessions(), reviewer: FakeReviewer(), workspace: FakeWorkspace())
    }

    private func passedFlow(coder: UUID) -> Flow {
        let choice = FlowStageChoice(profileID: "claude")
        return Flow(title: "Add login", task: "Add a login form", baseCommit: "abc", status: .passed, maxRounds: 3,
                    pauseBetweenStages: false,
                    stages: [FlowStage(kind: .plan, choice: choice, sessionID: UUID(), state: .done),
                             FlowStage(kind: .code, choice: choice, sessionID: coder, state: .done),
                             FlowStage(kind: .review, choice: choice, state: .done)])
    }

    private func buttons(in view: NSView) -> [NSButton] {
        ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap { buttons(in: $0) }
    }

    func testFlowNotificationsTrackTransitionsAndSeedRestoredStatuses() throws {
        let c = controller()
        var restored = passedFlow(coder: UUID())
        restored.status = .needsUser(.specApproval)
        let o = try orchestrator([restored])
        let projectID = record.id.uuidString
        var delivered: [FlowStatus] = []
        c.agentCenter = AgentCenter { request in
            XCTAssertFalse(request.content.body.isEmpty)
            XCTAssertEqual(request.content.title, restored.title)
            XCTAssertEqual(request.content.userInfo["flow"] as? String, restored.id.uuidString)
            XCTAssertEqual(request.content.userInfo["project"] as? String, projectID)
            if let status = o.flows.first?.status { delivered.append(status) }
        }
        c.installFlows(o, host: nil)
        o.notify(restored.id)
        XCTAssertTrue(delivered.isEmpty)

        let triggers: [FlowStatus] = [
            .needsUser(.questions), .needsUser(.specApproval), .paused,
            .needsUser(.roundLimit), .needsUser(.nothingToReview), .needsUser(.agentWaiting),
            .passed, .finished("Merged")
        ]
        for trigger in triggers {
            o.update(restored.id) { $0.status = trigger }
            o.notify(restored.id)
        }
        o.update(restored.id) { $0.status = .coding }
        o.update(restored.id) { $0.status = .needsUser(.agentWaiting) }
        XCTAssertEqual(delivered, triggers + [.needsUser(.agentWaiting)])

        c.removeFlows(stopRunning: false)
        XCTAssertTrue(c.flowStatuses.isEmpty)
    }

    func testClickSelectsWaitingFlowAndRestoresItsStage() async throws {
        let c = controller()
        let other = passedFlow(coder: UUID())
        var waiting = passedFlow(coder: UUID())
        waiting.status = .needsUser(.specApproval)
        let o = try orchestrator([other, waiting])
        c.agentCenter = AgentCenter { _ in }
        c.installFlows(o, host: nil)
        c.showTool(.flows)
        c.flowsPanel?.select(other.id)
        c.showTool(.project)
        let info = ["project": record.id.uuidString, "flow": waiting.id.uuidString]
        c.agentCenter.handle(info: info, action: UNNotificationDefaultActionIdentifier)
        XCTAssertEqual(c.visibleTool(at: .left), .flows)
        XCTAssertEqual(c.flowsPanel?.selectedFlowID, waiting.id)
        XCTAssertEqual(c.flowsPanel?.specView.isHidden, false)
        c.flowsPanel?.showTab(3)
        c.agentCenter.handle(info: info, action: UNNotificationDefaultActionIdentifier)
        XCTAssertEqual(c.flowsPanel?.specView.isHidden, false)

        await o.delete(waiting.id)
        XCTAssertNil(c.flowStatuses[waiting.id])
        c.showTool(.project)
        c.agentCenter.handle(info: info, action: UNNotificationDefaultActionIdentifier)
        XCTAssertEqual(c.visibleTool(at: .left), .project)
    }

    func testFlowNotificationPreferenceAndForegroundSelection() {
        let flow = UUID()
        let other = UUID()
        let shouldNotify = ProjectWindowController.shouldNotifyFlow
        XCTAssertFalse(shouldNotify(false, false, false, nil, flow))
        XCTAssertFalse(shouldNotify(true, true, true, flow, flow))
        XCTAssertTrue(shouldNotify(true, true, true, other, flow))
        XCTAssertTrue(shouldNotify(true, true, false, flow, flow))
        XCTAssertTrue(shouldNotify(true, false, true, flow, flow))
    }

    func testFlowsToolHiddenWhenPluginOff() throws {
        var app = AppSettings()
        var project = ProjectSettings()
        XCTAssertFalse(ProjectWindowController.flowsEnabled(settings: app, projectSettings: project), "off by default")
        app.enabledPlugins.insert(.flows)
        XCTAssertTrue(ProjectWindowController.flowsEnabled(settings: app, projectSettings: project))
        project.disabledPlugins = [.flows]
        XCTAssertFalse(ProjectWindowController.flowsEnabled(settings: app, projectSettings: project))
        project.disabledPlugins = [.agents]
        XCTAssertFalse(ProjectWindowController.flowsEnabled(settings: app, projectSettings: project),
                       "flows run agent sessions, so they need the Agents plugin")
        XCTAssertFalse(ProjectWindowController.flowsEnabled(settings: app, projectSettings: ProjectSettings(),
                                                            isRepository: false), "flows need a git repository")
        XCTAssertTrue(ProjectWindowController.flowsEnabled(settings: app, projectSettings: ProjectSettings(),
                                                           isRepository: true))
        XCTAssertTrue(PluginID.flows.summary.hasSuffix(" Requires the Agents plugin."))
        XCTAssertEqual(StatusBar.Tool.flows.rawValue, "Flows")
        XCTAssertEqual(StatusBar.Tool.flows.anchor, .left)

        // Plugin on: the tool is on the stripe and its badge counts the flows waiting on the user.
        let c = controller()
        var waiting = passedFlow(coder: UUID())
        waiting.status = .needsUser(.specApproval)
        c.installFlows(try orchestrator([waiting, passedFlow(coder: UUID())]), host: nil)
        XCTAssertFalse(c.leftStripe.isToolHidden(.flows))
        XCTAssertEqual(c.leftStripe.badge(.flows), 1)
        c.showTool(.flows)
        XCTAssertEqual(c.visibleTool(at: .left), .flows)
        XCTAssertNotNil(c.flowsPanel)

        // Plugin off: the tool goes away and cannot be shown.
        c.flowsSettingsChanged(enabled: false)
        XCTAssertNil(c.flowOrchestrator)
        XCTAssertNil(c.flowsPanel)
        XCTAssertTrue(c.leftStripe.isToolHidden(.flows))
        XCTAssertNotEqual(c.visibleTool(at: .left), .flows)
        c.showTool(.flows)
        XCTAssertNotEqual(c.visibleTool(at: .left), .flows)
    }

    func testFlowsWorkspaceResizesClosesAndRestoresProject() throws {
        let c = controller()
        c.switchToWorktree(path: root)
        c.showTool(.project)
        let projectFile = URL(fileURLWithPath: root).appendingPathComponent("source.txt")
        let spec = URL(fileURLWithPath: root).appendingPathComponent("spec.md")
        for file in [projectFile, spec] { try "content".write(to: file, atomically: true, encoding: .utf8) }
        c.openFile(projectFile.path)
        let original = c.current.activeDocument
        let flow = passedFlow(coder: UUID())
        c.installFlows(try orchestrator([passedFlow(coder: UUID()), flow]), host: nil)
        c.showTool(.flows)
        let panel = try XCTUnwrap(c.flowsPanel)
        panel.select(flow.id)
        let split = try XCTUnwrap(panel.superview as? NSSplitView)
        func layout() { c.window?.contentView?.layoutSubtreeIfNeeded() }
        func checkFullWidth() {
            layout()
            XCTAssertTrue(c.mainSplit.isHidden)
            XCTAssertTrue(panel.superview === split)
            XCTAssertEqual(split.arrangedSubviews.count, 1)
            XCTAssertEqual(panel.frame.width, c.mainSplit.frame.width, accuracy: 1)
            XCTAssertEqual(panel.selectedFlowID, flow.id)
        }
        checkFullWidth()
        panel.onEditSpec?(spec)
        layout()
        XCTAssertEqual(split.arrangedSubviews.count, 2)
        let right = try XCTUnwrap(split.arrangedSubviews.last)
        XCTAssertTrue(c.current.activeDocument?.editor.isDescendant(of: right) == true)
        let width = right.frame.width
        split.setPosition(panel.frame.width + 40, ofDividerAt: 0)
        layout()
        XCTAssertLessThan(right.frame.width, width)
        try XCTUnwrap(buttons(in: right).first { $0.title == "Close Editor" }).performClick(nil)
        checkFullWidth()
        panel.onEditSpec?(spec)
        c.closeTab(nil)
        checkFullWidth()
        panel.onEditSpec?(spec)
        XCTAssertEqual(split.arrangedSubviews.count, 2)
        c.hideDock(.left)
        XCTAssertFalse(c.mainSplit.isHidden)
        XCTAssertEqual(c.visibleTool(at: .left), .project)
        XCTAssertTrue(c.current.activeDocument === original)
    }

    func testFlowsWorkspacePanelsGetTheIslandRadius() throws {
        let c = controller()
        let registry = ThemeRegistry.shared
        let savedThemes = registry.userThemes
        defer { registry.userThemes = savedThemes }
        // Islands on: shadow the active theme of this window's appearance with one that has rounded surfaces.
        let dark = try XCTUnwrap(c.window).effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        var style = ThemeStyle()
        style.islands = true
        style.cornerRadius = 8
        registry.userThemes = [Theme(id: registry.resolvedTheme(dark: dark).id, name: "Islands", isDark: dark, style: style)]
        let resolved = registry.resolvedStyle(dark: dark, settings: AppEnvironment.shared.settings)
        try XCTSkipUnless(resolved.islands, "islands are switched off in Settings")
        let radius = CGFloat(resolved.cornerRadius)

        c.switchToWorktree(path: root)
        c.installFlows(try orchestrator([passedFlow(coder: UUID())]), host: nil)
        c.showTool(.flows)
        let panel = try XCTUnwrap(c.flowsPanel)
        XCTAssertEqual(panel.cornerRadius, radius, "the panel is styled as it is created, not on the next theme change")
        let split = try XCTUnwrap(panel.superview as? NSSplitView)
        XCTAssertEqual(split.dividerThickness, CGFloat(resolved.gap), "the flow editor is an island of its own")

        let spec = URL(fileURLWithPath: root).appendingPathComponent("spec.md")
        try "content".write(to: spec, atomically: true, encoding: .utf8)
        panel.onEditSpec?(spec)
        let editor = try XCTUnwrap(split.arrangedSubviews.last?.subviews.compactMap { $0 as? EditorArea }.first)
        XCTAssertEqual(editor.cornerRadius, radius)
    }

    func testStartFlowFromTaskPrefillsTheSheet() throws {
        // The Task Manager offers Start Flow only while flows are available.
        let board = TaskManagerPanel(frame: NSRect(x: 0, y: 0, width: 900, height: 500))
        let task = TaskRecord(title: "Fix the cart", description: "The cart total ignores discounts.")
        board.configure(tasks: [task], source: .local, jiraEnabled: false)
        var started: TaskRecord?
        board.onStartFlow = { started = $0 }
        board.startFlow(task)
        XCTAssertNil(started)
        board.flowsAvailable = true
        board.startFlow(task)
        XCTAssertEqual(started?.id, task.id)

        // Starting it opens the Flows tool with the New Flow sheet prefilled from the task.
        let c = controller()
        c.installFlows(try orchestrator([]), host: nil)
        c.startFlow(from: task)
        XCTAssertEqual(c.visibleTool(at: .left), .flows)
        let sheet = try XCTUnwrap(c.flowsPanel?.newFlowSheet)
        XCTAssertEqual(sheet.titleText, "Fix the cart")
        XCTAssertEqual(sheet.taskText, "The cart total ignores discounts.")
    }

    func testTaskBoardReopensWithFlowActivityAndOpensTheMatchingRun() async throws {
        let c = controller()
        c.showTool(.taskManager)
        let board = try XCTUnwrap(c.taskManagerController)
        let task = try board.localStore.insert(TaskRecord(title: "Fix the cart"))
        var waiting = passedFlow(coder: UUID())
        waiting.taskOrigin = task.origin
        waiting.status = .needsUser(.specApproval)
        let other = passedFlow(coder: UUID())
        let restored = try orchestrator([other, waiting])
        c.installFlows(restored, host: nil)
        await board.refresh()

        c.showTool(.flows)
        c.flowsPanel?.select(other.id)
        c.showTool(.taskManager)
        let activity = try XCTUnwrap(board.panel.activity(for: task).first)
        XCTAssertEqual(activity.label, "Flow · Needs approval")
        board.panel.openActivity(activity)
        XCTAssertEqual(c.flowsPanel?.selectedFlowID, waiting.id)

        c.showTool(.taskManager)
        await board.refresh()
        // The live flow notification updates the currently displayed card synchronously.
        restored.markFinished(waiting.id, outcome: "Merged")
        XCTAssertTrue(board.panel.activity(for: task).isEmpty)
    }

    func testJiraFlowActivityUpdatesWithoutRefreshingTheProvider() async throws {
        let c = controller()
        c.showTool(.taskManager)
        let board = try XCTUnwrap(c.taskManagerController)
        await Task.yield()
        let task = TaskRecord(key: "TEST-1", title: "Jira task", source: .jira)
        let provider = CountingJiraProvider(task: task)
        board.configureJira(provider: provider, enabled: true)
        board.panel.onSourceChange?(.jira)
        await board.refresh()
        await Task.yield()
        let refreshCount = provider.refreshCount

        var waiting = passedFlow(coder: UUID())
        waiting.taskOrigin = task.origin
        waiting.status = .needsUser(.specApproval)
        let restored = try orchestrator([waiting])
        c.installFlows(restored, host: nil)
        XCTAssertEqual(board.panel.activity(for: task).first?.id, waiting.id)
        let coder = UUID()
        restored.update(waiting.id) {
            $0.status = .coding
            $0.update(.code) { $0.sessionID = coder }
        }
        XCTAssertEqual(board.panel.activity(for: task).first?.label, "Flow · Coding")
        restored.markFinished(waiting.id, outcome: "Merged")
        await Task.yield()
        XCTAssertTrue(board.panel.activity(for: task).isEmpty)
        XCTAssertEqual(provider.refreshCount, refreshCount)
    }

    func testFinishOpensTheCoderSessionFinishSheet() throws {
        let coder = UUID()
        let c = controller()
        var opened: UUID?
        c.flowFinishPresenter = { opened = $0 }
        c.installFlows(try orchestrator([passedFlow(coder: coder)]), host: nil)
        c.showTool(.flows)
        let panel = try XCTUnwrap(c.flowsPanel)
        let finish = try XCTUnwrap(buttons(in: panel).first { $0.title == "Finish…" && !$0.isHidden })
        finish.performClick(nil)
        XCTAssertEqual(opened, coder)
    }

    func testClosingTheWindowSuspendsTheFlows() throws {
        let c = controller()
        let o = try orchestrator([passedFlow(coder: UUID())])
        c.installFlows(o, host: nil)
        c.shutdownFlows()
        XCTAssertTrue(o.isSuspended, "a review still running must not write to the store after the window closed")
        XCTAssertNil(c.flowOrchestrator)
        XCTAssertEqual(o.flows.first?.status, .passed, "closing does not change the flows")
    }

    func testFinishingTheCoderSessionFinishesTheFlow() throws {
        let coder = UUID()
        let flow = passedFlow(coder: coder)
        XCTAssertNil(ProjectWindowController.flowOutcome(.none))
        XCTAssertEqual(ProjectWindowController.flowOutcome(.merged), "Merged")
        XCTAssertEqual(ProjectWindowController.flowOutcome(.discarded), "Discarded")
        XCTAssertEqual(ProjectWindowController.flowOutcome(.mrOpened("https://x/mr/1")), "Merge request opened")

        let o = try orchestrator([flow])
        ProjectWindowController.mirrorFinish(of: coder, finish: .merged, into: o)
        XCTAssertEqual(o.flows.first?.status, .finished("Merged"))
        // Another session's finish, or a second notification, changes nothing.
        ProjectWindowController.mirrorFinish(of: UUID(), finish: .discarded, into: o)
        ProjectWindowController.mirrorFinish(of: coder, finish: .discarded, into: o)
        XCTAssertEqual(o.flows.first?.status, .finished("Merged"))
    }

    func testFinishingAXalFixRoundSessionFinishesTheFlow() throws {
        let coder = UUID(), round2 = UUID()
        let o = try orchestrator([passedFlow(coder: coder)])
        (o.sessions as? FakeSessions)?.aliases[coder] = round2
        ProjectWindowController.mirrorFinish(of: round2, finish: .merged, into: o)
        XCTAssertEqual(o.flows.first?.status, .finished("Merged"))
    }

    func testAClosedWindowStartsNoFlows() {
        let c = controller()
        c.shutdown()
        c.flowsSettingsChanged(enabled: true)
        XCTAssertNil(c.flowOrchestrator)
        XCTAssertNil(c.ensureAgentManager())
    }

    func testPlannerWorktreesAreLeftOutOfTheWorktreeSwitcher() async throws {
        func git(_ args: String...) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = ["git", "-C", root] + args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run(); p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, args.joined(separator: " "))
        }
        try git("init", "-q")
        try git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "init")
        let c = controller()
        let planner = c.flowWorktreeRoot.appendingPathComponent("flows/p1").path
        let other = root + "-wt"
        addTeardownBlock {
            try? FileManager.default.removeItem(atPath: other)
            try? FileManager.default.removeItem(atPath: planner)
        }
        try git("worktree", "add", "-q", "--detach", planner)
        try git("worktree", "add", "-q", "--detach", other)
        let found = await GitRepository.discover(path: root)
        let repo = try XCTUnwrap(found)
        let listed = await c.loadWorktrees(repo)
        let paths = try XCTUnwrap(listed).map(\.path)
        XCTAssertTrue(paths.contains(canonicalPath(other)), "\(paths)")
        XCTAssertFalse(paths.contains { $0.hasPrefix(canonicalPath(c.flowWorktreeRoot.path)) }, "\(paths)")
    }

    func testDeletingAFlowForgetsItsSessionAliases() async throws {
        let coder = UUID(), fix = UUID(), other = UUID()
        let suite = "flows-integration-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set([coder.uuidString: fix.uuidString, other.uuidString: UUID().uuidString],
                     forKey: SessionManagerFlowHost.aliasesKey)
        defaults.set([coder.uuidString: "m1", other.uuidString: "m2"], forKey: SessionManagerFlowHost.modelsKey)
        let manager = SessionManager(projectRoot: root, store: SessionStore(directory: storeDir.appendingPathComponent("s")),
                                     settings: AppSettings(), projectSettings: ProjectSettings(), profiles: [])
        defer { manager.shutdown() }
        let host = SessionManagerFlowHost(manager: manager, defaults: defaults)

        let c = controller()
        let flow = passedFlow(coder: coder)
        let o = try orchestrator([flow])
        c.installFlows(o, host: host)
        await o.delete(flow.id)
        let aliases = defaults.dictionary(forKey: SessionManagerFlowHost.aliasesKey) as? [String: String]
        let models = defaults.dictionary(forKey: SessionManagerFlowHost.modelsKey) as? [String: String]
        XCTAssertEqual(aliases.map { Set($0.keys) }, [other.uuidString])
        XCTAssertEqual(models.map { Set($0.keys) }, [other.uuidString])
    }
}
