import AppKit
import MokaAgents
import MokaCore
import MokaTasks
import MokaWorkflows

struct TaskActivity: Equatable, Identifiable {
    enum Kind: String { case workflow = "Recipe", session = "Session" }

    let id: UUID
    let kind: Kind
    let title: String
    let state: String
    let needsUser: Bool

    var label: String { "\(kind.rawValue) · \(state)" }

    /// `runs` are the workflow runs; `isRunSession` tells the own sessions (anchor, steps' sessions) of a listed run,
    /// which the run stands for. Sessions a flow started (Flows were removed) are not listed.
    static func summary(for task: TaskRecord, runs: [WorkflowRun] = [], sessions: [AgentSessionRecord],
                        isRunSession: (UUID) -> Bool = { _ in false }) -> [Self] {
        func matches(_ origin: TaskOrigin) -> Bool {
            origin.source == task.source && origin.key == task.key
        }

        let runActivity: [Self] = runs.compactMap { run in
            guard let origin = run.taskOrigin, matches(origin), let (state, needsUser) = runState(run.status) else { return nil }
            return Self(id: run.id, kind: .workflow, title: run.title, state: state, needsUser: needsUser)
        }
        let sessionActivity: [Self] = sessions.compactMap { session in
            guard session.finish == .none, session.startedFrom != .flow, !isRunSession(session.id),
                  session.taskOrigin.map(matches) ?? (session.id == task.linkedSessionID) else { return nil }
            let state: String
            switch session.status {
            case .starting: state = "Starting"
            case .working: state = "Working"
            case .needsApproval: state = "Needs approval"
            case .asking, .needsInput: state = "Needs input"
            case .idle, .doneUnreviewed, .done, .failed: return nil
            }
            return Self(id: session.id, kind: .session, title: session.title, state: state,
                        needsUser: session.status.needsUser)
        }
        return runActivity + sessionActivity
    }

    /// A run's state on the board and whether it needs the user; nil for runs the board does not list (completed,
    /// finished, stopped, failed). A run in review stays listed until its pull/merge request is merged or closed.
    static func runState(_ status: RunStatus) -> (String, Bool)? {
        switch status {
        case .running: return ("Running", false)
        case .paused: return ("Paused", true)
        case .needsUser(.approval): return ("Needs approval", true)
        case .needsUser(.questions): return ("Needs answers", true)
        case .needsUser: return ("Needs attention", true)
        case .inReview: return ("In review", false)
        case .completed, .finished, .stopped, .failed: return nil
        }
    }
}

@MainActor
final class TaskManagerController {
    let panel = TaskManagerPanel(frame: .zero)
    let localStore: LocalTaskStore
    private var jiraProvider: (any TaskProvider)?
    private var jiraEnabled: Bool
    private var source: TaskSource = .local
    private var tasks: [TaskRecord] = []
    private var errorText: String?
    private var isLoading = false
    var onStartSession: ((TaskRecord, @escaping (UUID) -> Void) -> Void)?
    var onOpenSession: ((UUID) -> Void)?
    var activityForTask: ((TaskRecord) -> [TaskActivity])?
    var onOpenWorkflow: ((UUID) -> Void)?
    var onStartWorkflow: ((TaskRecord) -> Void)?
    /// Whether the board offers "Run Recipe…".
    var workflowsAvailable: Bool {
        get { panel.workflowsAvailable }
        set { panel.workflowsAvailable = newValue }
    }

    init(projectID: UUID, baseURL: URL, jiraEnabled: Bool) {
        let directory = baseURL.appendingPathComponent("projects", isDirectory: true)
        let file = directory.appendingPathComponent("\(projectID.uuidString)-tasks/local-tasks.json")
        self.localStore = LocalTaskStore(fileURL: file)
        self.jiraEnabled = jiraEnabled
        wirePanel()
        Task { await refresh() }
    }

    func configureJira(provider: (any TaskProvider)?, enabled: Bool) {
        jiraProvider = provider
        jiraEnabled = enabled
        if !enabled && source == .jira { source = .local }
        if source == .jira && provider == nil {
            tasks = []
            errorText = "Save Jira credentials and select a Scrum board in Settings › Tasks & Jira."
            render()
        } else if source != .jira {
            errorText = nil
            render()
        }
    }

    func refresh() async {
        isLoading = true
        render()
        defer { isLoading = false; render() }
        let provider: any TaskProvider
        if source == .jira {
            guard jiraEnabled, let jiraProvider else {
                tasks = []
                errorText = "Save Jira credentials and select a Scrum board in Settings › Tasks & Jira."
                render()
                return
            }
            provider = jiraProvider
        } else { provider = localStore }
        do {
            var loaded = try await provider.refresh()
            if provider.source == .jira {
                let links = loadJiraLinks()
                for index in loaded.indices { loaded[index].linkedSessionID = links[loaded[index].key].flatMap(UUID.init(uuidString:)) }
            }
            tasks = loaded
            errorText = nil
        } catch {
            errorText = error.localizedDescription
        }
        render()
    }

    func linkSession(_ sessionID: UUID, to task: TaskRecord) {
        if task.source == .local {
            do {
                let linked = try localStore.setLinkedSession(sessionID, for: task.id)
                updateLinkedTask(linked.origin, sessionID: sessionID)
            } catch { showError(error) }
        } else {
            // Jira associations are stored in the user's Moka data and never written back to Jira.
            linkJiraSession(sessionID, origin: task.origin)
        }
    }

    /// Links a flow's coder session, or a workflow run's anchor session, to the task it started from, which the flow or
    /// run knows only by its origin.
    func linkSession(_ sessionID: UUID, origin: TaskOrigin) {
        if origin.source == .local {
            Task {
                guard let rec = try? await localStore.listTasks().first(where: { $0.key == origin.key }) else { return }
                linkSession(sessionID, to: rec)
            }
        } else {
            linkJiraSession(sessionID, origin: origin)
        }
    }

    private func linkJiraSession(_ sessionID: UUID, origin: TaskOrigin) {
        do {
            var links = loadJiraLinks()
            links[origin.key] = sessionID.uuidString
            try saveJiraLinks(links)
            updateLinkedTask(origin, sessionID: sessionID)
        } catch { showError(error) }
    }

    private func updateLinkedTask(_ origin: TaskOrigin, sessionID: UUID) {
        guard let index = tasks.firstIndex(where: { $0.source == origin.source && $0.key == origin.key }) else { return }
        tasks[index].linkedSessionID = sessionID
        render()
    }

    /// Moves a local task along the board. Jira issues are never written to.
    func advance(_ origin: TaskOrigin, _ milestone: TaskMilestone) {
        guard origin.source == .local else { return }
        do {
            if try localStore.advance(key: origin.key, milestone) { Task { await refreshLocalBoard() } }
        } catch { showError(error) }
    }

    func updateActivity() {
        let activity = tasks.reduce(into: [UUID: [TaskActivity]]()) { result, task in
            if let runs = activityForTask?(task), !runs.isEmpty { result[task.id] = runs }
        }
        panel.configureActivity(activity)
    }

    private func wirePanel() {
        panel.onRefresh = { [weak self] in
            guard let self else { return }
            if self.source == .jira && !self.jiraEnabled {
                return
            }
            Task { await self.refresh() }
        }
        panel.onSourceChange = { [weak self] source in self?.source = source }
        panel.onCreate = { [weak self] in self?.editTaskFromBoard(nil) }
        panel.onEdit = { [weak self] task in self?.editTaskFromBoard(task) }
        panel.onDelete = { [weak self] task in self?.deleteTask(task) }
        panel.onMove = { [weak self] task, status in self?.moveTask(task, to: status) }
        panel.onRequestMoves = { [weak self] task in
            guard let self else { return }
            Task { @MainActor in
                do {
                    let provider = try self.provider(for: task)
                    let options = try await provider.availableMoves(for: task)
                    if options.isEmpty { self.showError(TaskProviderError.unavailable("No valid Jira transitions are available for this issue.")) }
                    else { self.panel.showMoveOptions(for: task, statuses: options) }
                } catch { self.showError(error) }
            }
        }
        panel.onStartSession = { [weak self] task in
            guard let self else { return }
            self.onStartSession?(task, { id in self.linkSession(id, to: task) })
        }
        panel.onOpenSession = { [weak self] id in self?.onOpenSession?(id) }
        panel.onOpenWorkflow = { [weak self] id in self?.onOpenWorkflow?(id) }
        panel.onStartWorkflow = { [weak self] task in self?.onStartWorkflow?(task) }
    }

    private func render() {
        updateActivity()
        panel.configure(tasks: tasks, source: source, jiraEnabled: jiraEnabled,
                        status: errorText ?? (isLoading ? "Loading…" : ""))
        let people = source == .jira ? jiraProvider : nil
        panel.configurePeople(currentUserKey: people?.currentUserKey, avatars: people?.avatars ?? [:])
    }

    /// The board presents the shared editor in the window it lives in.
    private func editTaskFromBoard(_ task: TaskRecord?) {
        guard let window = panel.window else { return }
        editTask(task, in: window)
    }

    /// Opens the shared editor in `window`, so the board and the project toolbar can both present it. A new record is
    /// saved through the local store; the sheet stays open with its draft when saving fails.
    func editTask(_ task: TaskRecord?, in window: NSWindow) {
        let sheet = TaskEditorSheet(task: task) { [weak self] edited in
            guard let self else { return }
            if task == nil {
                _ = try self.localStore.insert(edited)
            } else {
                _ = try await self.localStore.update(edited)
            }
            await self.refreshLocalBoard()
        }
        sheet.present(in: window)
    }

    /// Reloads the Local board after a save. A board showing Jira keeps its own issues and its source selection.
    private func refreshLocalBoard() async {
        guard source == .local else { return }
        await refresh()
    }

    private func deleteTask(_ task: TaskRecord) {
        let alert = NSAlert()
        alert.messageText = "Delete \(task.title)?"
        alert.informativeText = "Any agent session linked to this task will remain available."
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        guard let window = panel.window else { return }
        alert.beginInStyle(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            Task { @MainActor in
                do { try await self.localStore.delete(task); await self.refresh() }
                catch { self.showError(error) }
            }
        }
    }

    private func moveTask(_ task: TaskRecord, to status: TaskStatus) {
        Task { @MainActor in
            do {
                let taskProvider = try provider(for: task)
                _ = try await taskProvider.move(task, to: status)
                await refresh()
            }
            catch { showError(error) }
        }
    }

    private func showError(_ error: Error) {
        errorText = error.localizedDescription
        render()
    }

    private func provider(for task: TaskRecord) throws -> any TaskProvider {
        if task.source == .jira {
            guard jiraEnabled, let jiraProvider else {
                throw TaskProviderError.unavailable("Save Jira credentials and select a Scrum board in Settings › Tasks & Jira.")
            }
            return jiraProvider
        }
        return localStore
    }

    private var linksURL: URL { localStore.fileURL.deletingLastPathComponent().appendingPathComponent("jira-session-links.json") }
    private func loadJiraLinks() -> [String: String] {
        guard let data = try? Data(contentsOf: linksURL) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }
    private func saveJiraLinks(_ links: [String: String]) throws {
        try FileManager.default.createDirectory(at: linksURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(links).write(to: linksURL, options: .atomic)
    }

}

extension ProjectWindowController {
    /// Moves the local task a session or run came from. Does nothing while the Task Manager plugin is off.
    func advanceTask(_ origin: TaskOrigin?, _ milestone: TaskMilestone?) {
        guard let origin, origin.source == .local, let milestone else { return }
        ensureTaskManagerController()?.advance(origin, milestone)
    }

    /// Where a session's task goes: ready for review while its request is open, done once it is merged (locally, or
    /// on the server); a closed request or a discard leaves the task where it is.
    static func taskMilestone(_ rec: AgentSessionRecord) -> TaskMilestone? {
        switch rec.finish {
        case .merged: .merged
        case .mrOpened:
            switch rec.reviewPhase {
            case .merged: .merged
            case .closed: nil
            case .inReview, nil: .readyForReview
            }
        case .none, .discarded: nil
        }
    }

    static func taskMilestone(_ status: RunStatus) -> TaskMilestone? {
        switch status {
        case .completed, .inReview: .readyForReview
        case .finished("Merged"): .merged
        case .finished("Merge request opened"): .readyForReview   // a request Moka could not follow
        default: nil
        }
    }

    @objc func showTaskManagerTool(_ sender: Any?) {
        guard taskManagerEnabled else { return }
        toggleTool(.taskManager)
    }

    func taskManagerSettingsChanged() {
        leftStripe.setHidden(.taskManager, !taskManagerEnabled)
        syncNewTaskToolbarItem()
        if !taskManagerEnabled && visibleTool(at: .left) == .taskManager { showTool(.project) }

        var provider: JiraTaskProvider?
        let jiraEnabled = settings.isEnabled(.jiraIntegration) && !projectSettings.disabledPlugins.contains(.jiraIntegration)
        if jiraEnabled, let boardID = settings.jiraBoardID, let configuration = try? JiraConfiguration(settings: settings),
           let token = try? JiraCredentialStore.load(site: settings.jiraSiteURL, account: settings.jiraAccountEmail), !token.isEmpty {
            provider = JiraTaskProvider(configuration: configuration, token: token, boardID: boardID)
        }
        jiraTaskProvider = provider
        taskManagerController?.configureJira(provider: provider,
                                             enabled: jiraEnabled)
        if visibleTool(at: .left) == .taskManager { Task { await taskManagerController?.refresh() } }
    }
}
