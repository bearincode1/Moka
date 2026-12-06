import AppKit
import IDEmCore
import IDEmAgents
import IDEmCodeReview
import IDEmTasks
import IDEmFlows

// MARK: - Flows plugin (per-project integration)

extension ProjectWindowController {
    /// Flows run agent sessions, so they also need the Agents plugin.
    static func flowsEnabled(settings: AppSettings, projectSettings: ProjectSettings) -> Bool {
        settings.isEnabled(.flows) && !projectSettings.disabledPlugins.contains(.flows)
            && agentsEnabled(settings: settings, projectSettings: projectSettings)
    }

    /// Flows also need a git repository (base commit, planner and coder worktrees).
    static func flowsEnabled(settings: AppSettings, projectSettings: ProjectSettings, isRepository: Bool) -> Bool {
        isRepository && flowsEnabled(settings: settings, projectSettings: projectSettings)
    }

    /// False until `bootstrap` has found the repository.
    var flowsEnabled: Bool {
        Self.flowsEnabled(settings: settings, projectSettings: projectSettings, isRepository: repository != nil)
    }

    /// `<AppSupport>/IDEm/projects/<project-id>-flows/`, next to the review store: `flows.json`, the spec folders, and
    /// `reviews.json` for the flows' review rounds.
    var flowStoreDirectory: URL {
        reviewStoreDirectory.deletingLastPathComponent()
            .appendingPathComponent("\(project.id.uuidString)-flows", isDirectory: true)
    }

    /// `<Caches>/IDEm/flow-worktrees/<project-id>/`; planner worktrees go in its `flows/` folder. Beside the review
    /// worktrees rather than inside them, so a planner worktree is never taken for a review checkout.
    var flowWorktreeRoot: URL {
        ReviewEngine.defaultWorktreeRoot.deletingLastPathComponent()
            .appendingPathComponent("flow-worktrees", isDirectory: true)
            .appendingPathComponent(project.id.uuidString, isDirectory: true)
    }

    /// nil = not a flows action; otherwise whether the menu item is enabled.
    func flowsMenuEnabled(_ action: Selector?) -> Bool? {
        action == #selector(showFlowsTool(_:)) ? flowOrchestrator != nil : nil
    }

    @objc func showFlowsTool(_ sender: Any?) {
        guard flowOrchestrator != nil else { return }
        toggleTool(.flows)
    }

    // MARK: Lifecycle

    /// Plugin toggled in Settings, and called when the window is set up and again once the repository is known.
    /// `enabled` overrides the settings (tests).
    func flowsSettingsChanged(enabled: Bool? = nil) {
        guard !didShutdown else { return }
        if enabled ?? flowsEnabled {
            if flowOrchestrator == nil, let manager = ensureAgentManager() {
                let host = SessionManagerFlowHost(manager: manager)
                let reviews = ReviewStore(directory: flowStoreDirectory)
                let root = project.rootPath
                let excluding = Self.flowCopiedFiles(host: host, manager: manager)
                let reviewer = EngineFlowReviewer(projectRoot: root, projectID: project.id.uuidString, store: reviews,
                                                  profiles: { AppEnvironment.shared.settings.effectiveAgentProfiles },
                                                  excluding: excluding)
                let orchestrator = FlowOrchestrator(store: FlowStore(directory: flowStoreDirectory), sessions: host,
                                                    reviewer: reviewer,
                                                    workspace: GitFlowWorkspace(projectRoot: root, worktreeRoot: flowWorktreeRoot,
                                                                                excluding: excluding))
                installFlows(orchestrator, host: host, reviews: reviews)
            }
            flowsPanel?.profiles = settings.effectiveAgentProfiles
        } else if flowOrchestrator != nil {
            removeFlows(stopRunning: true)
        }
        updateFlowsStripe()
    }

    /// The credential files IDEm copied into a worktree, kept out of flow reviews and the Code tab's changes.
    static func flowCopiedFiles(host: SessionManagerFlowHost, manager: SessionManager) -> (String) -> CopiedFileSet {
        { [weak host, weak manager] worktree in
            host?.copiedFiles(worktree: worktree) ?? CopiedFileSet(paths: nil, patterns: manager?.worktreeCopyFiles ?? [])
        }
    }

    /// Makes `orchestrator` the project's flows and starts observing it (badge, deleted flows) and the agent sessions
    /// (finishing the coder's session finishes its flow).
    func installFlows(_ orchestrator: FlowOrchestrator, host: SessionManagerFlowHost?, reviews: ReviewStore? = nil) {
        if flowOrchestrator != nil { removeFlows(stopRunning: false) }
        flowOrchestrator = orchestrator
        flowHost = host
        flowReviews = reviews
        flowSessionIDs = Dictionary(uniqueKeysWithValues: orchestrator.flows.map { ($0.id, Self.sessionIDs(of: $0)) })
        flowStatuses = Dictionary(uniqueKeysWithValues: orchestrator.flows.map { ($0.id, $0.status) })
        agentCenter.register(self)
        flowObserver = orchestrator.addObserver { [weak self] id in self?.flowChanged(id) }
        if let manager = agentManager {
            flowSessionObserver = manager.addObserver { [weak self] id in self?.flowSessionChanged(id) }
            // A coder session finished while the plugin was off.
            for flow in orchestrator.flows {
                if let coder = flow.stage(.code)?.sessionID { flowSessionChanged(coder) }
            }
        }
        taskManagerController?.updateActivity()
        taskManagerController?.flowsAvailable = true
        updateFlowsStripe()
    }

    /// Drops the flows. Turning the plugin off stops running stages; closing the window leaves them to be marked
    /// interrupted on the next launch. Either way the orchestrator is suspended, so work still in flight (a review,
    /// a session turn) can never write to the store after this window let go of it.
    func removeFlows(stopRunning: Bool) {
        guard let orchestrator = flowOrchestrator else { return }
        if stopRunning { for flow in orchestrator.flows { orchestrator.stop(flow.id) } }
        orchestrator.suspend()
        if let token = flowObserver { orchestrator.removeObserver(token) }
        if let token = flowSessionObserver { agentManager?.removeObserver(token) }
        flowObserver = nil
        flowSessionObserver = nil
        flowOrchestrator = nil
        flowHost = nil
        flowReviews = nil
        flowSessionIDs = [:]
        flowStatuses = [:]
        if visibleTool(at: .left) == .flows { hideDock(.left) }
        flowsPanel?.removeFromSuperview()
        flowsPanel = nil
        taskManagerController?.updateActivity()
        taskManagerController?.flowsAvailable = false
        updateFlowsStripe()
    }

    func shutdownFlows() { removeFlows(stopRunning: false) }

    func updateFlowsStripe() {
        agentsPanel?.flowsAvailable = flowOrchestrator != nil
        leftStripe.setHidden(.flows, flowOrchestrator == nil)
        leftStripe.setBadge(.flows, flowOrchestrator.map { Self.flowsNeedingUser($0.flows) } ?? 0)
    }

    static func flowsNeedingUser(_ flows: [Flow]) -> Int {
        flows.filter { if case .needsUser = $0.status { return true }; return false }.count
    }

    static func sessionIDs(of flow: Flow) -> [UUID] { flow.stages.compactMap(\.sessionID) }

    // MARK: Changes

    private func flowChanged(_ id: UUID) {
        guard let orchestrator = flowOrchestrator else { return }
        if let flow = orchestrator.flows.first(where: { $0.id == id }) {
            let previousStatus = flowStatuses.updateValue(flow.status, forKey: id)
            if previousStatus != flow.status { notifyFlowTransition(flow) }
            let before = flowSessionIDs[id]
            flowSessionIDs[id] = Self.sessionIDs(of: flow)
            // The coder's session just started: link it to the task the flow came from.
            if before != nil, let origin = flow.taskOrigin, let coder = flow.stage(.code)?.sessionID, before?.contains(coder) == false {
                taskManagerController?.linkSession(coder, origin: origin)
            }
        } else {
            flowStatuses[id] = nil
            if let gone = flowSessionIDs.removeValue(forKey: id) { flowHost?.forget(sessionIDs: gone) }
        }
        taskManagerController?.updateActivity()
        updateFlowsStripe()
    }

    static func flowNotificationBody(_ flow: Flow) -> String? {
        switch flow.status {
        case .needsUser(.questions): return "Answer the planner’s questions"
        case .needsUser(.specApproval): return "Review and approve the spec"
        case .needsUser(.roundLimit): return "Review reached its round limit. Decide how to proceed."
        case .needsUser(.nothingToReview): return "No changes to review. Check the coder’s work."
        case .needsUser(.agentWaiting): return "The agent is waiting for input or permission"
        case .paused:
            return flow.stage(.code)?.state == .done ? "Continue to Review" : "Continue to Code"
        case .passed: return "Review passed. Ready to finish."
        case .finished(let outcome): return outcome
        default: return nil
        }
    }

    static func shouldNotifyFlow(enabled: Bool, appActive: Bool, windowActive: Bool, selected: UUID?, flow: UUID) -> Bool {
        enabled && !(appActive && windowActive && selected == flow)
    }

    var displayedFlowID: UUID? {
        guard visibleTool(at: .left) == .flows else { return nil }
        return flowsPanel?.selectedFlowID
    }

    func requestingSession(in flow: Flow) -> UUID? {
        guard let id = flow.stages.first(where: { $0.state == .running && $0.sessionID != nil })?.sessionID else { return nil }
        return flowOrchestrator?.currentSession(id)
    }

    private func notifyFlowTransition(_ flow: Flow) {
        guard let body = Self.flowNotificationBody(flow),
              Self.shouldNotifyFlow(enabled: settings.agentNotifications, appActive: NSApp.isActive,
                                    windowActive: window?.isKeyWindow == true, selected: displayedFlowID,
                                    flow: flow.id) else { return }
        let session = flow.status == .needsUser(.agentWaiting) ? requestingSession(in: flow) : nil
        if let session, let status = agentManager?.sessions.first(where: { $0.id == session })?.status,
           status.needsUser {
            // The session observer supplies the same Flow destination and any permission actions.
            return
        }
        agentCenter.notify(project: self, flow: flow, body: body, session: session)
    }

    func focusFlow(_ id: UUID, session: UUID?) {
        guard let flow = flowOrchestrator?.flows.first(where: { $0.id == id }), let window else { return }
        if let session {
            guard requestingSession(in: flow) == session,
                  let record = agentManager?.sessions.first(where: { $0.id == session }),
                  record.status.needsUser else { return }
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        showTool(.flows)
        flowsPanel?.select(id, showCurrentStage: true)
        if let session { focusAgentSession(session) }
    }

    private func flowSessionChanged(_ id: UUID) {
        guard let orchestrator = flowOrchestrator,
              let record = agentManager?.sessions.first(where: { $0.id == id }) else { return }
        Self.mirrorFinish(of: id, finish: record.finish, into: orchestrator)
    }

    /// The flow outcome for a finished session; nil while it is not finished.
    static func flowOutcome(_ finish: FinishState) -> String? {
        switch finish {
        case .none: return nil
        case .merged: return "Merged"
        case .mrOpened: return "Merge request opened"
        case .discarded: return "Discarded"
        }
    }

    /// Finishes the flows whose coder is `session` once that session is finished (merged, merge request, discarded).
    static func mirrorFinish(of session: UUID, finish: FinishState, into orchestrator: FlowOrchestrator) {
        guard let outcome = flowOutcome(finish) else { return }
        for flow in orchestrator.flows {
            guard let coder = flow.stage(.code)?.sessionID,
                  coder == session || orchestrator.currentSession(coder) == session else { continue }
            if case .finished = flow.status { continue }
            orchestrator.markFinished(flow.id, outcome: outcome)
        }
    }

    // MARK: Tool window

    func makeFlowsPanel() -> FlowsPanel? {
        if let panel = flowsPanel { return panel }
        guard let orchestrator = flowOrchestrator else { return nil }
        let manager = agentManager
        let workspace = GitFlowWorkspace(projectRoot: project.rootPath, worktreeRoot: flowWorktreeRoot,
                                         excluding: flowHost.flatMap { h in manager.map { Self.flowCopiedFiles(host: h, manager: $0) } }
                                             ?? { _ in .none })
        let panel = FlowsPanel(orchestrator: orchestrator, profiles: settings.effectiveAgentProfiles,
                               defaults: projectSettings.flowDefaults, maxRounds: projectSettings.flowMaxRounds,
                               advertisedModels: { [weak manager] profileID in
                                   manager?.advertisedModels(profileID: profileID).map(\.value) ?? []
                               },
                               discoverModels: { [weak manager] profileID in
                                   await manager?.discoverModels(profileID: profileID).map(\.value) ?? []
                               },
                               reviews: flowReviews,
                               isDirty: { await workspace.isDirty() })
        panel.onOpenSession = { [weak self] id in self?.focusAgentSession(id) }
        panel.onEditSpec = { [weak self] url in self?.openFile(url.path) }
        panel.onFinish = { [weak self] coder in self?.finishFlow(coderSession: coder) }
        panel.onDefaultsChange = { [weak self] defaults in self?.saveFlowDefaults(defaults) }
        panel.onMaxRoundsChange = { [weak self] rounds in self?.saveFlowMaxRounds(rounds) }
        panel.onOpenChangedFile = { [weak self] session, path, line in
            guard let worktree = self?.flowHost?.worktreePath(session)
                    ?? self?.agentManager?.sessions.first(where: { $0.id == session })?.worktreePath else { return }
            self?.openAgentFile((worktree as NSString).appendingPathComponent(path), line: max(1, line))
        }
        panel.onOpenFinding = { [weak self] finding in self?.openFlowFinding(finding) }
        panel.makeSessionView = { [weak self] id in
            guard let manager = self?.agentManager else { return nil }
            return SessionTranscriptPane(manager: manager, sessionID: id)
        }
        flowsPanel = panel
        applyIslands()   // the panel is styled as it is created, not on the next theme change
        return panel
    }

    func focusFlow(_ id: UUID) {
        guard flowOrchestrator?.flows.contains(where: { $0.id == id }) == true else { return }
        showTool(.flows)
        flowsPanel?.select(id)
    }

    /// "Start Flow" from a Task Manager task: the Flows tool with the New Flow sheet prefilled from the task.
    func startFlow(from task: TaskRecord) {
        guard flowOrchestrator != nil else { return }
        showTool(.flows)
        flowsPanel?.showNewFlow(task: task)
    }

    /// Opens the existing finish sheet for the flow's coder session; its outcome comes back through the session's
    /// `finish` (see `mirrorFinish`).
    func finishFlow(coderSession id: UUID) {
        if let presenter = flowFinishPresenter { presenter(id) } else { presentFinishSession(id) }
    }

    private func saveFlowDefaults(_ defaults: [String: FlowStageChoice]) {
        guard projectSettings.flowDefaults != defaults else { return }
        projectSettings.flowDefaults = defaults
        try? AppEnvironment.shared.store.saveProjectSettings(projectSettings, root: project.rootPath)
    }

    private func saveFlowMaxRounds(_ rounds: Int) {
        guard projectSettings.flowMaxRounds != rounds else { return }
        projectSettings.flowMaxRounds = rounds
        try? AppEnvironment.shared.store.saveProjectSettings(projectSettings, root: project.rootPath)
    }

    /// A finding's path is relative to the coder's worktree of the selected flow.
    private func openFlowFinding(_ finding: ReviewFinding) {
        guard let flowID = flowsPanel?.selectedFlowID,
              let first = flowOrchestrator?.flows.first(where: { $0.id == flowID })?.stage(.code)?.sessionID,
              let coder = flowOrchestrator?.currentSession(first),
              let worktree = flowHost?.worktreePath(coder) ?? agentManager?.sessions.first(where: { $0.id == coder })?.worktreePath
        else { return }
        openAgentFile((worktree as NSString).appendingPathComponent(finding.file), line: max(1, finding.line))
    }
}
