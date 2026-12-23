import AppKit
import MokaCore
import MokaAgents
import MokaCodeReview
import MokaTasks
import MokaWorkflows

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

    /// `<AppSupport>/Moka/projects/<project-id>-workflows/`: the runs and `reviews.json` for the runs' review nodes.
    var workflowStoreDirectory: URL {
        reviewStoreDirectory.deletingLastPathComponent()
            .appendingPathComponent("\(project.id.uuidString)-workflows", isDirectory: true)
    }

    /// `<AppSupport>/Moka/workflows/`: the user's own recipes (and `roles/`).
    var workflowUserDirectory: URL {
        environment.store.baseURL.appendingPathComponent("workflows", isDirectory: true)
    }

    /// nil = not a workflows action; otherwise whether the menu item is enabled.
    func workflowsMenuEnabled(_ action: Selector?) -> Bool? {
        action == #selector(showWorkflowsTool(_:)) || action == #selector(quickStartWorkflow(_:)) ? workflowRunner != nil : nil
    }

    /// The recipe the quick start opens with: the one last started in this project.
    var workflowLastRecipeKey: String { "MokaWorkflows.lastRecipe:\(project.id.uuidString)" }

    /// Code › Run Recipe…: the quick start without a task.
    @objc func quickStartWorkflow(_ sender: Any?) { quickStart(task: nil) }

    /// The recipe the quick start opens: the last one started, else `quick-fix` (Flows' plan → code → review), else
    /// the first that can run.
    func quickStartEntry() -> RecipeEntry? {
        guard let library = workflowLibrary else { return nil }
        let runnable = library.recipes.filter { $0.recipe != nil && !$0.isShadowed }
        let last = UserDefaults.standard.string(forKey: workflowLastRecipeKey)
        return runnable.first { $0.id == last } ?? runnable.first { $0.name == "quick-fix" } ?? runnable.first
    }

    /// The Workflows tool, where the run will show, and the quick start's launch sheet.
    private func quickStart(task: TaskRecord?) {
        guard workflowRunner != nil, let entry = quickStartEntry() else { return }
        showTool(.workflows)
        presentWorkflowLaunch(entry, task: task)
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
                let host = SessionManagerWorkflowHost(manager: manager, projectID: project.id.uuidString, defaultProfile: { [environment] in
                    Self.workflowDefaultProfile(environment.settings)
                })
                let excluding = Self.workflowCopiedFiles(host: host, manager: manager)
                let reviewer = EngineWorkflowReviewer(projectRoot: root, projectID: project.id.uuidString,
                                                      store: ReviewStore(directory: workflowStoreDirectory),
                                                      profiles: { [environment] in environment.settings.effectiveAgentProfiles },
                                                      excluding: excluding, tickets: reviewTicketSource,
                                                      projectInstructions: { [weak self] in
                                                          self?.projectSettings.projectInstructions ?? true
                                                      },
                                                      toolsExecutable: Bundle.main.executablePath)
                let git = GitWorkflowWorkspace(projectRoot: root, excluding: excluding)
                let library = WorkflowLibrary(projectRoot: root, userDirectory: workflowUserDirectory)
                let runner = WorkflowRunner(store: WorkflowStore(directory: workflowStoreDirectory), sessions: host,
                                            reviewer: reviewer, git: git, commands: ShellCommandRunner(),
                                            roles: { [weak library] id in library?.role(id) })
                runner.reviewLevel = { [weak self] in self?.projectSettings.reviewLevel ?? .balanced }
                runner.projectValues = { [weak self] in ["testCommand": self?.projectSettings.testCommand ?? ""] }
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
        let file = (project.rootPath as NSString).appendingPathComponent(".moka/project.json")
        return WorkflowRoleSettingsModel(
            projectName: project.name, settingsFile: file, roles: roles, profiles: settings.effectiveAgentProfiles,
            choices: projectSettings.workflowRoleAgents,
            advertisedModels: { AgentModelCatalog.advertised(profileID: $0).map(\.value) },
            save: { [weak self] choices in
                guard let self, !self.didShutdown else { throw WorkflowRoleSettingsModel.ProjectClosed() }
                try self.saveWorkflowRoleAgents(choices)
            })
    }

    /// Settings › Recipes › Tests for this project.
    func testCommandSettings() -> TestCommandSettingsModel {
        TestCommandSettingsModel(projectName: project.name, root: project.rootPath,
                                 command: projectSettings.testCommand) { [weak self] command in
            guard let self, !self.didShutdown else { throw TestCommandSettingsModel.ProjectClosed() }
            guard self.projectSettings.testCommand != command else { return }
            var next = self.projectSettings
            next.testCommand = command
            try self.environment.store.saveProjectSettings(next, root: self.project.rootPath)
            self.projectSettings = next
        }
    }

    /// Settings › Agents › Project instructions for this project.
    func projectInstructionsSettings() -> ProjectInstructionsSettingsModel {
        ProjectInstructionsSettingsModel(projectName: project.name, root: project.rootPath,
                                         enabled: projectSettings.projectInstructions, save: { [weak self] on in
            guard let self, !self.didShutdown else { throw ProjectInstructionsSettingsModel.ProjectClosed() }
            guard self.projectSettings.projectInstructions != on else { return }
            var next = self.projectSettings
            next.projectInstructions = on
            try AppEnvironment.shared.store.saveProjectSettings(next, root: self.project.rootPath)
            self.projectSettings = next
            self.agentManager?.setProjectInstructions(on)
            if let panel = self.reviewPanel { self.applyReviewProjectSettings(to: panel) }
        })
    }

    /// Writes `.moka/project.json`; the in-memory settings change only once the file is written.
    private func saveWorkflowRoleAgents(_ choices: [String: FlowStageChoice]) throws {
        guard projectSettings.workflowRoleAgents != choices else { return }
        var next = projectSettings
        next.workflowRoleAgents = choices
        try environment.store.saveProjectSettings(next, root: project.rootPath)
        projectSettings = next
    }

    /// The app's default agent profile, or the first profile when that one is gone.
    static func workflowDefaultProfile(_ s: AppSettings) -> String {
        let profiles = s.effectiveAgentProfiles
        return profiles.contains { $0.id == s.defaultAgentProfileID } ? s.defaultAgentProfileID : (profiles.first?.id ?? "")
    }

    /// The credential files Moka copied into a worktree, kept out of review diffs and the changed files.
    static func workflowCopiedFiles(host: SessionManagerWorkflowHost, manager: SessionManager) -> (String) -> CopiedFileSet {
        { [weak host, weak manager] worktree in
            host?.copiedFiles(worktree: worktree) ?? CopiedFileSet(paths: nil, patterns: manager?.worktreeCopyFiles ?? [])
        }
    }

    /// Makes `runner` the project's workflows: observes it (badge, composer locks, notifications, the task board) and
    /// watches the recipe folders. The runs' statuses as they are now are taken as seen: only later changes notify.
    func installWorkflows(_ runner: WorkflowRunner, library: WorkflowLibrary, git: WorkflowGit) {
        if workflowRunner != nil { removeWorkflows() }
        workflowRunner = runner
        // A run reviewed in a draft PR opens it on its anchor session, as Finish would (same forge detection).
        if runner.specPublisher == nil {
            runner.specPublisher = FinisherSpecPublisher { [weak self] in
                guard let self, let m = self.agentManager else { return nil }
                return Finisher(manager: m, mainWorktree: self.project.rootPath, backend: self.prBackendOverride)
            }
        }
        workflowLibrary = library
        workflowGit = git
        workflowStatuses = Dictionary(uniqueKeysWithValues: runner.runs.map { ($0.id, $0.status) })
        agentCenter.register(self)
        workflowObserver = runner.addObserver { [weak self] id in self?.workflowChanged(id) }
        if let manager = agentManager {
            workflowSessionObserver = manager.addObserver { [weak self] id in self?.workflowSessionChanged(id) }
            // An anchor session finished while the plugin was off.
            for run in runner.runs { if let anchor = run.anchorSession { workflowSessionChanged(anchor) } }
        }
        library.startWatching { [weak self] in self?.workflowsPanel?.reloadRecipes() }
        taskManagerController?.workflowsAvailable = true
        taskManagerController?.updateActivity()
        updateWorkflowsStripe()
        updateWorkflowSessions()
    }

    private func workflowChanged(_ id: UUID) {
        updateWorkflowsStripe()
        refreshWorkflowLocks()   // a run paused or resumed: its step sessions open or lock
        if let runner = workflowRunner, let run = runner.run(id) {
            let previous = workflowStatuses.updateValue(run.status, forKey: id)
            if previous != run.status {
                advanceTask(run.taskOrigin, previous == nil ? .started : Self.taskMilestone(run.status))
                notifyWorkflowTransition(run)
                workflowAnnouncedWaits = workflowAnnouncedWaits.filter { runner.runAndKey(forSession: $0)?.0 != id }
            }
        } else {
            workflowStatuses[id] = nil
        }
        taskManagerController?.updateActivity()
    }

    /// Whether `session` is one of the own sessions (its anchor, or a step's session)
    /// of a run the task board lists, which stands for them. Sessions of other runs are listed as sessions.
    static func isListedRunSession(_ session: UUID, runner: WorkflowRunner) -> Bool {
        let id = runner.runAndKey(forSession: session)?.0 ?? runner.runs.first { $0.anchorSession == session }?.id
        guard let run = id.flatMap(runner.run) else { return false }
        return TaskActivity.runState(run.status) != nil
    }

    private func workflowSessionChanged(_ id: UUID) {
        guard let runner = workflowRunner,
              let record = agentManager?.sessions.first(where: { $0.id == id }) else { return }
        Self.mirrorFinish(of: record, into: runner, setFixMode: { [weak self] in self?.agentManager?.setFixMode($0, $1) })
    }

    /// Where a run stands for its anchor session: in review (the PR's URL) while the PR it opened is open, finished
    /// (the outcome) once it is merged, closed, merged locally or discarded; both nil while it is not finished. A
    /// request opened before Moka followed PRs (or one it can't follow) finishes the run as before.
    static func workflowOutcome(_ record: AgentSessionRecord) -> (inReview: String?, finished: String?) {
        switch record.finish {
        case .none: return (nil, nil)
        case .merged: return (nil, "Merged")
        case .discarded: return (nil, "Discarded")
        case .mrOpened:
            switch record.reviewPhase {
            case .inReview: return (record.pr?.url, nil)
            case .merged: return (nil, "Merged")
            case .closed: return (nil, "Closed")
            case nil: return (nil, "Merge request opened")
            }
        }
    }

    /// Moves the runs anchored by the session along with it: in review while its PR is open, finished once it is done.
    /// Entering review, the anchor's request takes the fix mode chosen at launch unless it already has one.
    static func mirrorFinish(of record: AgentSessionRecord, into runner: WorkflowRunner,
                             setFixMode: ((UUID, FixMode) -> Void)? = nil) {
        let outcome = workflowOutcome(record)
        for run in runner.runs where run.anchorSession == record.id {
            if case .finished = run.status { continue }
            if let finished = outcome.finished { runner.markFinished(run.id, outcome: finished) }
            else if let url = outcome.inReview {
                runner.markInReview(run.id, url: url)
                if record.pr?.fixMode == nil, let mode = run.fixMode { setFixMode?(record.id, mode) }
            }
        }
    }

    /// After a run is deleted: deletes the sessions its steps worked in (records only: they work in place in the run's
    /// worktree), then, when the user chose to remove the worktree, its anchor session with the worktree and branch, as
    /// the Agents tab does. A run deleted on its own keeps its anchor: the worktree stays reachable in the Agents tab,
    /// which finishes or deletes a session no run owns. Returns once everything is deleted (tests).
    @discardableResult
    func deleteWorkflowRunSessions(_ deletion: WorkflowRunDeletion) -> Task<Void, Never>? {
        guard let manager = agentManager else { return nil }
        return Task { @MainActor [weak self] in
            var warnings: [String] = []
            for id in deletion.sessions where manager.sessions.contains(where: { $0.id == id }) {
                do { _ = try await manager.delete(id, removeWorktree: false) } catch {
                    warnings.append(error.localizedDescription)
                }
            }
            if deletion.removeWorktree, let anchor = deletion.anchor, let rec = manager.sessions.first(where: { $0.id == anchor }) {
                // Its PR is still open: close it too, or leave it open; either way stop following it. Cancel keeps the
                // anchor and its worktree (reachable in the Agents tab).
                if let ask = PullRequestAlerts.openRequest(rec, verb: "Removing the worktree of") {
                    guard let self else { return }
                    let resp = await self.answer(ask)
                    if resp == .alertThirdButtonReturn { return }
                    do { try await self.letGoOfRequest(anchor, close: resp == .alertFirstButtonReturn) } catch {
                        self.presentWorkflowAlert(NSAlert(error: error))
                        return
                    }
                }
                do { warnings += try await manager.delete(anchor, removeWorktree: true) } catch {
                    self?.presentWorkflowAlert(NSAlert(error: error))
                    return
                }
            }
            if !warnings.isEmpty {
                let alert = NSAlert()
                alert.messageText = "Run deleted with warnings"
                alert.informativeText = warnings.joined(separator: "\n")
                self?.presentWorkflowAlert(alert)
            }
        }
    }

    /// Shows a question and waits for the answer (`alertResponder` answers it in tests).
    private func answer(_ alert: NSAlert) async -> NSApplication.ModalResponse {
        if let alertResponder { return alertResponder(alert) }
        guard let window else { return alert.runInStyle() }
        return await withCheckedContinuation { c in alert.beginInStyle(for: window) { c.resume(returning: $0) } }
    }

    private func presentWorkflowAlert(_ alert: NSAlert) {
        alert.beginInStyle(for: window)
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
        workflowStatuses = [:]
        workflowAnnouncedWaits = []
        if visibleTool(at: .left) == .workflows { hideDock(.left) }
        workflowsPanel?.removeFromSuperview()
        workflowsPanel = nil
        taskManagerController?.workflowsAvailable = false
        taskManagerController?.updateActivity()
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
    /// while their run is active (`workflowComposerLock`), "continued by you" when the user talks to a finished step,
    /// Finish and Delete only for one no run owns (`isWorkflowRunSession`).
    func configureWorkflowSessions(_ panel: AgentsPanel) {
        panel.composerLock = { [weak self] id in
            guard let self, let runner = self.workflowRunner,
                  self.agentManager?.sessions.first(where: { $0.id == id })?.origin == .workflow else { return nil }
            return Self.workflowComposerLock(session: id, runner: runner)
        }
        // Without the plugin no run is known: every workflow session stays the runs'.
        panel.workflowSessionOwned = { [weak self] id in
            guard let runner = self?.workflowRunner else { return true }
            return Self.isWorkflowRunSession(id, runner: runner)
        }
        panel.onSendMessage = { [weak self] id in self?.workflowRunner?.markContinuedByUser(session: id) }
        panel.workflowsAvailable = workflowRunner != nil
    }

    /// The plugin came or went: the Agents filter offers the workflows' sessions or not, and re-reads their locks.
    private func updateWorkflowSessions() {
        agentsPanel?.workflowsAvailable = workflowRunner != nil
        refreshWorkflowLocks()
    }

    /// Every place the user can message a session re-reads its lock: the conversations and an open review.
    private func refreshWorkflowLocks() {
        agentsPanel?.refreshComposerLock()
        agentReview?.refreshComposerLock()
    }

    /// Whether a run owns `session`: one of its steps' sessions or its anchor.
    static func isWorkflowRunSession(_ session: UUID, runner: WorkflowRunner) -> Bool {
        runner.runAndKey(forSession: session) != nil
            || runner.runs.contains { $0.anchorSession == session || $0.stepSessions.values.contains(session) }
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
        panel.onSwitchWorktree = { [weak self] path in self?.goToWorktree(path) }
        panel.currentWorktree = current?.path
        panel.onDeleted = { [weak self] deletion in _ = self?.deleteWorkflowRunSessions(deletion) }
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
    /// right away, as it does the panel's own, without waiting for the library's watcher.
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
    /// From a task, the sheet is prefilled from it and the run keeps its origin.
    private func presentWorkflowLaunch(_ entry: RecipeEntry, task: TaskRecord? = nil, carry: LaunchCarry? = nil) {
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
            let sheet = LaunchSheet(entry: entry, recipes: library.recipes, planner: { inputs, choices in
                LaunchPlanner.plan(recipe: recipe, inputs: inputs, role: role,
                                   projectSettings: roleSettings.merging(choices) { $1 }, defaultProfile: defaultProfile,
                                   profileExists: { id in profiles.contains { $0.id == id } },
                                   profileName: { id in profiles.first { $0.id == id }?.name ?? id })
            }, role: role, profiles: profiles, advertisedModels: advertisedModels, isDirty: { await git.isDirty() },
               baseCommit: base, suggestReviewers: AppEnvironment.shared.settings.suggestReviewerModel,
               verifiedProfiles: AppEnvironment.shared.settings.verifiedAgentProfiles,
               testCommand: self.projectSettings.testCommand ?? "",
               onSetTestCommand: { (NSApp.delegate as? AppDelegate)?.showSettings(at: .workflows) })
            if let task { sheet.prefill(from: task) }
            if let carry { sheet.apply(carry) }
            sheet.onSwitchRecipe = { [weak self] next, carried in self?.presentWorkflowLaunch(next, carry: carried) }
            sheet.onStart = { [weak self] request in
                guard let self else { return }
                UserDefaults.standard.set(entry.id, forKey: self.workflowLastRecipeKey)
                self.launchWorkflow(request)
            }
            if let present = self.workflowLaunchPresenter { present(sheet) } else { sheet.present(in: window) }
        }
    }

    /// Starts the run and selects it. A run started from a task links its anchor session to the task, as a flow links
    /// its coder's session.
    func launchWorkflow(_ request: LaunchRequest) {
        guard let runner = workflowRunner else { return }
        Task { @MainActor [weak self] in
            do {
                let id = try await runner.launch(request)
                if let origin = request.taskOrigin, let anchor = runner.run(id)?.anchorSession {
                    self?.taskManagerController?.linkSession(anchor, origin: origin)
                }
                self?.focusWorkflowRun(id)
                self?.onWorkflowLaunched?(id)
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

    /// "Run Recipe…" from a Task Manager task: the quick start's launch sheet, prefilled from the task.
    func startWorkflow(from task: TaskRecord) { quickStart(task: task) }

    // MARK: Notifications

    /// A run's banner for its status: when it comes to need the user, completes or fails. Nil for the others (running,
    /// and paused, stopped or finished, which the user did).
    static func workflowNotificationBody(_ status: RunStatus, unresolved: String? = nil) -> String? {
        switch status {
        case .needsUser(.approval): return "Review and approve to continue"
        case .needsUser(.questions): return "Answer the step’s questions"
        case .needsUser(.loopCap): return "A loop reached its pass limit. Decide how to proceed."
        case .needsUser(.nothingToReview): return "No changes to review. Check the coder’s work."
        case .needsUser(.reviewIncomplete): return "Some changes were not reviewed. Decide whether to go on."
        case .needsUser(.sessionWaiting): return "The agent is waiting for input or permission"
        case .completed: return unresolved.map { "Completed, but \($0). Look at it before you finish." } ?? "Completed. Ready to finish."
        case .failed(let message): return message.isEmpty ? "Failed" : "Failed: \(message)"
        case .running, .paused, .stopped, .finished, .inReview: return nil
        }
    }

    /// Notifications on (Settings), unless the user is looking at the run (the app and this window active, the
    /// Workflows tool showing it).
    static func shouldNotifyWorkflow(enabled: Bool, appActive: Bool, windowActive: Bool, selected: UUID?, run: UUID) -> Bool {
        enabled && !(appActive && windowActive && selected == run)
    }

    /// Settings › notifications (or the tests' override).
    var agentNotificationsEnabled: Bool { agentNotificationsOverride ?? settings.agentNotifications }

    /// A run that is working: running, or waiting for the user. A paused, stopped, failed, completed or finished run
    /// leaves its sessions to the user.
    static func isWorkflowRunActive(_ status: RunStatus) -> Bool {
        switch status {
        case .running, .needsUser: return true
        default: return false
        }
    }

    /// Whether `run` drives `session` now: the run is working and a step's turn goes to the session.
    func isDrivenByWorkflow(_ session: UUID, run: WorkflowRun) -> Bool {
        Self.isWorkflowRunActive(run.status) && workflowRunner?.isLiveSession(session) == true
    }

    /// Records a step session coming to need the user while its run drives it (its banner announces the run's waiting
    /// state), and forgets it once it no longer needs the user.
    func noteWorkflowSessionWait(_ session: UUID, status: SessionStatus, run: WorkflowRun?) {
        if !status.needsUser {
            workflowAnnouncedWaits.remove(session)
        } else if let run, isDrivenByWorkflow(session, run: run) {
            workflowAnnouncedWaits.insert(session)
        }
    }

    /// The run the Workflows tool shows; nil while the tool is hidden.
    var displayedWorkflowRunID: UUID? {
        guard visibleTool(at: .left) == .workflows else { return nil }
        return workflowsPanel?.selectedRunID
    }

    private func notifyWorkflowTransition(_ run: WorkflowRun) {
        guard let body = Self.workflowNotificationBody(run.status, unresolved: run.unresolvedText),
              Self.shouldNotifyWorkflow(enabled: agentNotificationsEnabled, appActive: NSApp.isActive,
                                        windowActive: window?.isKeyWindow == true, selected: displayedWorkflowRunID,
                                        run: run.id) else { return }
        // A step's session that came to need the user while the run drove it has its own banner, with the run and any
        // permission actions (as Flows): announced already, or about to be (its observer has not seen the change yet).
        // A session that was already waiting (it came to while the run was paused) has had its banner: the run posts.
        if run.status == .needsUser(.sessionWaiting), let runner = workflowRunner,
           agentManager?.sessions.contains(where: { rec in
               rec.status.needsUser && runner.runAndKey(forSession: rec.id)?.0 == run.id
                   && (workflowAnnouncedWaits.contains(rec.id) || agentStatuses[rec.id] != rec.status)
           }) == true {
            return
        }
        agentCenter.notify(project: self, run: run, body: body)
    }

    /// The run of a step's session, for that session's banners; nil for other sessions.
    func workflowRun(forSession session: UUID) -> WorkflowRun? {
        guard let runner = workflowRunner, let (id, _) = runner.runAndKey(forSession: session) else { return nil }
        return runner.run(id)
    }

    /// A notification's click: the window in front, the Workflows tool showing the run (the run view selects the node
    /// that needs the user).
    func revealWorkflowRun(_ id: UUID) {
        guard workflowRunner?.run(id) != nil, let window else { return }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        focusWorkflowRun(id)
    }
}
