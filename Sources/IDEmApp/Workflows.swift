import AppKit
import IDEmCore
import IDEmAgents
import IDEmCodeReview
import IDEmWorkflows

// MARK: - Workflows plugin (per-project integration)

extension ProjectWindowController {
    /// Workflows run agent sessions in a worktree of the repository, so they need the Agents plugin and a repository.
    static func workflowsEnabled(settings: AppSettings, projectSettings: ProjectSettings, isRepository: Bool) -> Bool {
        isRepository && settings.isEnabled(.workflows) && !projectSettings.disabledPlugins.contains(.workflows)
            && agentsEnabled(settings: settings, projectSettings: projectSettings)
    }

    /// False until `bootstrap` has found the repository.
    var workflowsEnabled: Bool {
        Self.workflowsEnabled(settings: settings, projectSettings: projectSettings, isRepository: repository != nil)
    }

    /// `<AppSupport>/IDEm/projects/<project-id>-workflows/`, beside the flows' store: the runs and `reviews.json` for
    /// the runs' review nodes.
    var workflowStoreDirectory: URL {
        flowStoreDirectory.deletingLastPathComponent()
            .appendingPathComponent("\(project.id.uuidString)-workflows", isDirectory: true)
    }

    /// `<AppSupport>/IDEm/workflows/`: the user's own recipes (and `roles/`).
    static var workflowUserDirectory: URL {
        AppEnvironment.shared.store.baseURL.appendingPathComponent("workflows", isDirectory: true)
    }

    /// nil = not a workflows action; otherwise whether the menu item is enabled.
    func workflowsMenuEnabled(_ action: Selector?) -> Bool? {
        action == #selector(showWorkflowsTool(_:)) ? workflowRunner != nil : nil
    }

    @objc func showWorkflowsTool(_ sender: Any?) {
        guard workflowRunner != nil else { return }
        toggleTool(.workflows)
    }

    // MARK: Lifecycle

    /// Plugin toggled in Settings, and called when the window is set up and again once the repository is known.
    /// `enabled` overrides the settings (tests).
    func workflowsSettingsChanged(enabled: Bool? = nil) {
        guard !didShutdown else { return }
        if enabled ?? workflowsEnabled {
            if workflowRunner == nil, let manager = ensureAgentManager() {
                let root = project.rootPath
                let host = SessionManagerWorkflowHost(manager: manager, defaultProfile: {
                    Self.workflowDefaultProfile(AppEnvironment.shared.settings)
                })
                let excluding = Self.workflowCopiedFiles(host: host, manager: manager)
                let reviewer = EngineWorkflowReviewer(projectRoot: root, projectID: project.id.uuidString,
                                                      store: ReviewStore(directory: workflowStoreDirectory),
                                                      profiles: { AppEnvironment.shared.settings.effectiveAgentProfiles },
                                                      excluding: excluding)
                let git = GitWorkflowWorkspace(projectRoot: root, excluding: excluding)
                let library = WorkflowLibrary(projectRoot: root, userDirectory: Self.workflowUserDirectory)
                let runner = WorkflowRunner(store: WorkflowStore(directory: workflowStoreDirectory), sessions: host,
                                            reviewer: reviewer, git: git, commands: ShellCommandRunner(),
                                            roles: { [weak library] id in library?.role(id) })
                installWorkflows(runner, library: library, git: git)
            }
        } else if workflowRunner != nil {
            removeWorkflows()
        }
        updateWorkflowsStripe()
    }

    // MARK: Role settings

    /// The project window nearest the front (Settings › Workflows edits its project).
    static var frontmost: ProjectWindowController? {
        NSApp.orderedWindows.lazy.compactMap { $0.windowController as? ProjectWindowController }.first
    }

    /// Settings › Workflows for this project. The roles are the project's library roles (project and user roles
    /// included) while the plugin runs here, else the built-in roles.
    func workflowRoleSettings() -> WorkflowRoleSettingsModel {
        let roles = workflowLibrary?.roles ?? ((try? BuiltInResources.roles()) ?? [])
        let file = (project.rootPath as NSString).appendingPathComponent(".idem/project.json")
        return WorkflowRoleSettingsModel(
            projectName: project.name, settingsFile: file, roles: roles, profiles: settings.effectiveAgentProfiles,
            choices: projectSettings.workflowRoleAgents,
            advertisedModels: { AgentModelCatalog.advertised(profileID: $0).map(\.value) },
            save: { [weak self] choices in
                guard let self, !self.didShutdown else { throw WorkflowRoleSettingsModel.ProjectClosed() }
                try self.saveWorkflowRoleAgents(choices)
            })
    }

    /// Writes `.idem/project.json`; the in-memory settings change only once the file is written.
    private func saveWorkflowRoleAgents(_ choices: [String: FlowStageChoice]) throws {
        guard projectSettings.workflowRoleAgents != choices else { return }
        var next = projectSettings
        next.workflowRoleAgents = choices
        try AppEnvironment.shared.store.saveProjectSettings(next, root: project.rootPath)
        projectSettings = next
    }

    /// The app's default agent profile, or the first profile when that one is gone.
    static func workflowDefaultProfile(_ s: AppSettings) -> String {
        let profiles = s.effectiveAgentProfiles
        return profiles.contains { $0.id == s.defaultAgentProfileID } ? s.defaultAgentProfileID : (profiles.first?.id ?? "")
    }

    /// The credential files IDEm copied into a worktree, kept out of review diffs and the changed files.
    static func workflowCopiedFiles(host: SessionManagerWorkflowHost, manager: SessionManager) -> (String) -> CopiedFileSet {
        { [weak host, weak manager] worktree in
            host?.copiedFiles(worktree: worktree) ?? CopiedFileSet(paths: nil, patterns: manager?.worktreeCopyFiles ?? [])
        }
    }

    /// Makes `runner` the project's workflows: observes it for the badge and watches the recipe folders.
    func installWorkflows(_ runner: WorkflowRunner, library: WorkflowLibrary, git: WorkflowGit) {
        if workflowRunner != nil { removeWorkflows() }
        workflowRunner = runner
        workflowLibrary = library
        workflowGit = git
        workflowObserver = runner.addObserver { [weak self] _ in
            self?.updateWorkflowsStripe()
            self?.refreshWorkflowLocks()   // a run paused or resumed: its step sessions open or lock
        }
        if let manager = agentManager {
            workflowSessionObserver = manager.addObserver { [weak self] id in self?.workflowSessionChanged(id) }
            // An anchor session finished while the plugin was off.
            for run in runner.runs { if let anchor = run.anchorSession { workflowSessionChanged(anchor) } }
        }
        library.startWatching { [weak self] in self?.workflowsPanel?.reloadRecipes() }
        updateWorkflowsStripe()
        updateWorkflowSessions()
    }

    private func workflowSessionChanged(_ id: UUID) {
        guard let runner = workflowRunner,
              let record = agentManager?.sessions.first(where: { $0.id == id }) else { return }
        Self.mirrorFinish(of: id, finish: record.finish, into: runner)
    }

    /// Finishes the runs anchored by `session` once that session is finished (merged, merge request, discarded).
    static func mirrorFinish(of session: UUID, finish: FinishState, into runner: WorkflowRunner) {
        guard let outcome = flowOutcome(finish) else { return }
        for run in runner.runs where run.anchorSession == session {
            if case .finished = run.status { continue }
            runner.markFinished(run.id, outcome: outcome)
        }
    }

    /// After a run is deleted: removes its worktree and branch by deleting its anchor session, as the Agents tab does.
    private func deleteWorkflowWorktree(anchor: UUID) {
        guard let manager = agentManager, manager.sessions.contains(where: { $0.id == anchor }) else { return }
        Task { @MainActor [weak self] in
            do {
                let warnings = try await manager.delete(anchor, removeWorktree: true)
                if !warnings.isEmpty {
                    let alert = NSAlert()
                    alert.messageText = "Run deleted with warnings"
                    alert.informativeText = warnings.joined(separator: "\n")
                    self?.presentWorkflowAlert(alert)
                }
            } catch {
                self?.presentWorkflowAlert(NSAlert(error: error))
            }
        }
    }

    private func presentWorkflowAlert(_ alert: NSAlert) {
        if let window { alert.beginSheetModal(for: window, completionHandler: nil) } else { alert.runModal() }
    }

    /// Drops the workflows. The runner is suspended: walkers let go and running steps become interrupted (their
    /// sessions keep going), so nothing in flight writes to the store after this window let go of it.
    func removeWorkflows() {
        guard let runner = workflowRunner else { return }
        runner.suspend()
        if let token = workflowObserver { runner.removeObserver(token) }
        if let token = workflowSessionObserver { agentManager?.removeObserver(token) }
        workflowLibrary?.stopWatching()
        workflowObserver = nil
        workflowSessionObserver = nil
        workflowRunner = nil
        workflowLibrary = nil
        workflowGit = nil
        if visibleTool(at: .left) == .workflows { hideDock(.left) }
        workflowsPanel?.removeFromSuperview()
        workflowsPanel = nil
        updateWorkflowsStripe()
        updateWorkflowSessions()
    }

    func shutdownWorkflows() { removeWorkflows() }

    func updateWorkflowsStripe() {
        leftStripe.setHidden(.workflows, workflowRunner == nil)
        leftStripe.setBadge(.workflows, workflowRunner.map { Self.workflowsNeedingUser($0.runs) } ?? 0)
    }

    static func workflowsNeedingUser(_ runs: [WorkflowRun]) -> Int {
        runs.filter { if case .needsUser = $0.status { return true }; return false }.count
    }

    // MARK: Step sessions in the Agents tab

    static let workflowComposerLockMessage = "This run is active. Pause it to talk to this step."

    /// The Agents tab's rules for the sessions workflows start: listed while the plugin is on, their composer locked
    /// while their run is active (`workflowComposerLock`), "continued by you" when the user talks to a finished step.
    /// Finish and Delete are the panel's own rule (never for a workflow's session).
    func configureWorkflowSessions(_ panel: AgentsPanel) {
        panel.composerLock = { [weak self] id in
            guard let self, let runner = self.workflowRunner,
                  self.agentManager?.sessions.first(where: { $0.id == id })?.origin == .workflow else { return nil }
            return Self.workflowComposerLock(session: id, runner: runner)
        }
        panel.onSendMessage = { [weak self] id in self?.workflowRunner?.markContinuedByUser(session: id) }
        panel.showsWorkflowSessions = workflowRunner != nil
    }

    /// The plugin came or went: the Agents tab lists the workflows' sessions or not, and re-reads their locks.
    private func updateWorkflowSessions() {
        agentsPanel?.showsWorkflowSessions = workflowRunner != nil
        refreshWorkflowLocks()
    }

    /// Every place the user can message a session re-reads its lock: the conversations and an open review.
    private func refreshWorkflowLocks() {
        agentsPanel?.refreshComposerLock()
        agentReview?.refreshComposerLock()
    }

    /// A session of a run that is working (running, or waiting in a step's session) takes no messages unless a step's
    /// turn goes to it now (`isLiveSession`; parallel steps are all live): another step's session, or the run's anchor,
    /// shares the run's worktree. Any session of a paused, stopped, failed or completed run, or of one waiting for the
    /// user's answer in the run view, is open. Nil for sessions no run knows.
    static func workflowComposerLock(session: UUID, runner: WorkflowRunner) -> String? {
        let runID = runner.runAndKey(forSession: session)?.0 ?? runner.runs.first { $0.anchorSession == session }?.id
        guard let run = runID.flatMap(runner.run) else { return nil }
        switch run.status {
        case .running, .needsUser(.sessionWaiting): return runner.isLiveSession(session) ? nil : workflowComposerLockMessage
        default: return nil
        }
    }

    // MARK: Tool window

    func makeWorkflowsPanel() -> WorkflowsPanel? {
        if let panel = workflowsPanel { return panel }
        guard let runner = workflowRunner, let library = workflowLibrary, let git = workflowGit else { return nil }
        let panel = WorkflowsPanel(runner: runner, library: library, git: git)
        panel.onOpenSession = { [weak self] id in self?.focusAgentSession(id) }
        panel.onOpenFile = { [weak self] path, line in self?.openAgentFile(path, line: line) }
        // The sheet's outcome comes back through the anchor session's `finish` (see `mirrorFinish`).
        panel.onFinish = { [weak self] anchor in self?.presentFinishSession(anchor) }
        panel.onDeleteWorktree = { [weak self] anchor in self?.deleteWorkflowWorktree(anchor: anchor) }
        panel.onLaunch = { [weak self] entry in self?.presentWorkflowLaunch(entry) }
        panel.onOpenJSON = { [weak self] url in self?.openFile(url.path) }
        panel.onEditRoles = { [weak self] in self?.presentWorkflowRoles() }
        panel.agents = workflowInspectorAgents(library: library)
        panel.makeSessionView = { [weak self] id in
            guard let manager = self?.agentManager else { return nil }
            return SessionTranscriptPane(manager: manager, sessionID: id)
        }
        workflowsPanel = panel
        applyIslands()   // the panel is styled as it is created, not on the next theme change
        return panel
    }

    /// The recipe editor's agents: the installed profiles, a profile's advertised models, and the agent a role runs with
    /// here, resolved as a launch does (this project's role settings, the role file, the default profile), read live.
    private func workflowInspectorAgents(library: WorkflowLibrary) -> InspectorAgents {
        InspectorAgents(
            profiles: { [weak self] in self?.settings.effectiveAgentProfiles ?? [] },
            advertisedModels: { [weak self] id in self?.agentManager?.advertisedModels(profileID: id).map(\.value) ?? [] },
            roleAgent: { [weak self, weak library] id in
                guard let self, let role = library?.role(id) else { return nil }
                let profiles = self.settings.effectiveAgentProfiles
                return RoleResolver.resolve(role: role, stepProfile: nil, stepModel: nil,
                                            projectSetting: self.projectSettings.workflowRoleAgents[id],
                                            defaultProfile: Self.workflowDefaultProfile(self.settings),
                                            profileExists: { p in profiles.contains { $0.id == p } },
                                            profileName: { p in profiles.first { $0.id == p }?.name ?? p })
            })
    }

    /// Roles… : the roles sheet, with this project's role settings for its override note. The panel follows its writes
    /// as it does the panel's own (a folder that did not exist yet when the watcher started is not watched).
    private func presentWorkflowRoles() {
        guard let library = workflowLibrary, let window else { return }
        let sheet = RolesSheet(library: library, profiles: settings.effectiveAgentProfiles,
                               advertisedModels: { [weak manager = agentManager] id in
                                   manager?.advertisedModels(profileID: id).map(\.value) ?? []
                               },
                               roleSetting: { [weak self] id in self?.projectSettings.workflowRoleAgents[id] })
        sheet.onChange = { [weak self] in self?.workflowsPanel?.reloadRecipes() }
        sheet.present(in: window)
    }

    /// ▶ on a recipe: the launch sheet, planned with this project's role settings; Start launches the run and selects it.
    private func presentWorkflowLaunch(_ entry: RecipeEntry) {
        guard let recipe = entry.recipe, let library = workflowLibrary, let git = workflowGit else { return }
        let profiles = settings.effectiveAgentProfiles
        let defaultProfile = Self.workflowDefaultProfile(settings)
        let roleSettings = projectSettings.workflowRoleAgents
        let role: (String) -> WorkflowRole? = { [weak library] id in library?.role(id) }
        let advertisedModels: (String) -> [String] = { [weak manager = agentManager] profileID in
            manager?.advertisedModels(profileID: profileID).map(\.value) ?? []
        }
        Task { @MainActor [weak self] in
            let base = (try? await git.headCommit()) ?? ""
            guard let self, let window = self.window else { return }
            let sheet = LaunchSheet(entry: entry, planner: { inputs, choices in
                LaunchPlanner.plan(recipe: recipe, inputs: inputs, role: role,
                                   projectSettings: roleSettings.merging(choices) { $1 }, defaultProfile: defaultProfile,
                                   profileExists: { id in profiles.contains { $0.id == id } },
                                   profileName: { id in profiles.first { $0.id == id }?.name ?? id })
            }, role: role, profiles: profiles, advertisedModels: advertisedModels, isDirty: { await git.isDirty() },
               baseCommit: base)
            sheet.onStart = { [weak self] request in self?.launchWorkflow(request) }
            sheet.present(in: window)
        }
    }

    private func launchWorkflow(_ request: LaunchRequest) {
        guard let runner = workflowRunner else { return }
        Task { @MainActor [weak self] in
            do {
                let id = try await runner.launch(request)
                self?.focusWorkflowRun(id)
            } catch {
                self?.presentWorkflowAlert(NSAlert(error: error))
            }
        }
    }

    func focusWorkflowRun(_ id: UUID) {
        guard workflowRunner?.run(id) != nil else { return }
        showTool(.workflows)
        workflowsPanel?.select(run: id)
    }
}
