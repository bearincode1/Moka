import AppKit
import IDEmCore
import IDEmTasks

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
    var onStartFlow: ((TaskRecord) -> Void)?
    /// Whether the board offers "Start Flow…".
    var flowsAvailable: Bool {
        get { panel.flowsAvailable }
        set { panel.flowsAvailable = newValue }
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
                _ = try localStore.setLinkedSession(sessionID, for: task.id)
                Task { await refresh() }
            } catch { showError(error) }
        } else {
            // Jira associations are stored in the user's IDEm data and never written back to Jira.
            var links = loadJiraLinks()
            links[task.key] = sessionID.uuidString
            saveJiraLinks(links)
            Task { await refresh() }
        }
    }

    /// Links a flow's coder session to the task the flow started from, which the flow knows only by its origin.
    func linkSession(_ sessionID: UUID, origin: TaskOrigin) {
        if origin.source == .local {
            Task {
                guard let rec = try? await localStore.refresh().first(where: { $0.key == origin.key }) else { return }
                linkSession(sessionID, to: rec)
            }
        } else {
            var links = loadJiraLinks()
            links[origin.key] = sessionID.uuidString
            saveJiraLinks(links)
            Task { await refresh() }
        }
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
        panel.onCreate = { [weak self] in self?.editTask(nil) }
        panel.onEdit = { [weak self] task in self?.editTask(task) }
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
        panel.onStartFlow = { [weak self] task in self?.onStartFlow?(task) }
    }

    private func render() {
        panel.configure(tasks: tasks, source: source, jiraEnabled: jiraEnabled,
                        status: errorText ?? (isLoading ? "Loading…" : ""))
    }

    private func editTask(_ task: TaskRecord?) {
        guard let window = panel.window else { return }
        let sheet = TaskEditorSheet(task: task) { [weak self] title, description, status in
            guard let self else { return }
            Task { @MainActor in
                do {
                    if var task {
                        task.title = title
                        task.description = description
                        task.status = status
                        _ = try await self.localStore.update(task)
                    } else {
                        let created = try await self.localStore.create(title: title, description: description)
                        if status != .todo { _ = try await self.localStore.move(created, to: status) }
                    }
                    await self.refresh()
                } catch { self.showError(error) }
            }
        }
        sheet.present(in: window)
    }

    private func deleteTask(_ task: TaskRecord) {
        let alert = NSAlert()
        alert.messageText = "Delete \(task.title)?"
        alert.informativeText = "Any agent session linked to this task will remain available."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        guard let window = panel.window else { return }
        alert.beginSheetModal(for: window) { [weak self] response in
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
    private func saveJiraLinks(_ links: [String: String]) {
        do {
            try FileManager.default.createDirectory(at: linksURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(links).write(to: linksURL, options: .atomic)
        } catch { showError(error) }
    }
}

extension ProjectWindowController {
    @objc func showTaskManagerTool(_ sender: Any?) {
        guard taskManagerEnabled else { return }
        toggleTool(.taskManager)
    }

    func taskManagerSettingsChanged() {
        leftStripe.setHidden(.taskManager, !taskManagerEnabled)
        if !taskManagerEnabled && leftTool == .taskManager { showTool(.project) }

        var provider: JiraTaskProvider?
        let jiraEnabled = settings.isEnabled(.jiraIntegration) && !projectSettings.disabledPlugins.contains(.jiraIntegration)
        if jiraEnabled, let boardID = settings.jiraBoardID, let configuration = try? JiraConfiguration(settings: settings),
           let token = try? JiraCredentialStore.load(site: settings.jiraSiteURL, account: settings.jiraAccountEmail), !token.isEmpty {
            provider = JiraTaskProvider(configuration: configuration, token: token, boardID: boardID)
        }
        jiraTaskProvider = provider
        taskManagerController?.configureJira(provider: provider,
                                             enabled: jiraEnabled)
        if leftTool == .taskManager { Task { await taskManagerController?.refresh() } }
    }
}
