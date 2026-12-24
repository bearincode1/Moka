import AppKit
import UserNotifications
import MokaCore
import MokaAgents
import MokaGit
import MokaGitUI
import MokaIndex
import MokaTasks
import MokaWorkflows

// MARK: - App-wide: dock badge and notifications

/// Cross-window agent state: the dock badge (sum of sessions that need the user across all project
/// windows) and user notifications with Allow / Deny actions.
@MainActor
final class AgentCenter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = AgentCenter()
    static let approvalCategory = "moka.agent.approval"
    static let allowAction = "moka.agent.allow"
    static let denyAction = "moka.agent.deny"

    private var needs: [UUID: Int] = [:]
    private var controllers: [UUID: WeakController] = [:]
    private var authorization: Bool?
    private final class WeakController { weak var value: ProjectWindowController?; init(_ v: ProjectWindowController) { value = v } }

    // MARK: Pure helpers

    static func badgeLabel(total: Int) -> String { total > 0 ? String(total) : "" }

    /// A session worth interrupting the user for: it needs them, finished with changes, or failed.
    static func shouldNotify(_ status: SessionStatus, appActive: Bool, showingSession: Bool, enabled: Bool) -> Bool {
        guard enabled else { return false }
        switch status {
        case .needsApproval, .asking, .needsInput, .doneUnreviewed, .failed: return !appActive || !showingSession
        default: return false
        }
    }

    /// Name the tool call when the permission request supplies a title.
    static func notificationBody(status: SessionStatus, permissionTitle: String?) -> String {
        switch status {
        case .needsApproval:
            if let t = permissionTitle.flatMap({ SessionFormat.permissionTitle($0) }) { return "Wants to run: " + t }
            return "Waiting for your approval — open Moka to review it"
        case .asking: return "Has a question for you"
        case .needsInput: return "Waiting for your input"
        case .doneUnreviewed: return "Finished — ready for review"
        default: return "Failed"
        }
    }

    /// The first allow_* (or reject_*) option of a permission request.
    static func option(in options: [PermissionOption], allow: Bool) -> String? {
        PermissionOption.preferred(in: options, allow: allow)
    }

    // MARK: Dock badge

    /// Route notification clicks even after a relaunch (needs a bundle id; `swift run` binaries have none).
    func installDelegate() {
        guard canNotify else { return }
        UNUserNotificationCenter.current().delegate = self
    }

    func register(_ c: ProjectWindowController) { controllers[c.project.id] = WeakController(c) }

    func report(project: UUID, needsUser: Int) {
        if needsUser > 0 { needs[project] = needsUser } else { needs[project] = nil }
        NSApplication.shared.dockTile.badgeLabel = Self.badgeLabel(total: needs.values.reduce(0, +))
    }

    func forget(project: UUID) {
        controllers[project] = nil
        report(project: project, needsUser: 0)
    }

    // MARK: The next one that waits

    /// A session or a recipe run that waits for the user, in any project's window.
    struct Waiting { let id: UUID, since: Date, show: @MainActor () -> Void }
    private var lastShown: UUID?

    /// The one that waits longest; from one that is shown, the one after it.
    static func next(in list: [Waiting], after shown: UUID?) -> Waiting? {
        let list = list.sorted { ($0.since, $0.id.uuidString) < ($1.since, $1.id.uuidString) }
        guard let i = list.firstIndex(where: { $0.id == shown }) else { return list.first }
        return list[(i + 1) % list.count]
    }

    /// Those that ask for something; when none does, the sessions ready for review.
    func waiting() -> [Waiting] {
        let windows = controllers.values.compactMap(\.value)
        let asking = windows.flatMap { $0.waiting(for: \.needsUser) }
        return asking.isEmpty ? windows.flatMap { $0.waiting { $0 == .doneUnreviewed } } : asking
    }

    @discardableResult
    func goToNextWaiting() -> Bool {
        let shown = controllers.values.compactMap { $0.value }.first { $0.window?.isKeyWindow == true }?.shownConversation
        guard let next = Self.next(in: waiting(), after: shown ?? lastShown) else { return false }
        lastShown = next.id
        next.show()
        return true
    }

    // MARK: Notifications

    // `swift run` binaries and the XCTest runner are not app bundles: `UNUserNotificationCenter.current()` would crash.
    private var canNotify: Bool { Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app" }

    private func whenAuthorized(_ body: @escaping @MainActor () -> Void) {
        guard canNotify else { return }
        if authorization == true { body(); return }
        if authorization == false { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let allow = UNNotificationAction(identifier: Self.allowAction, title: "Allow", options: [])
        let deny = UNNotificationAction(identifier: Self.denyAction, title: "Deny", options: [.destructive])
        center.setNotificationCategories([UNNotificationCategory(identifier: Self.approvalCategory, actions: [allow, deny],
                                                                 intentIdentifiers: [], options: [])])
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            Task { @MainActor in
                self.authorization = granted
                if granted { body() }
            }
        }
    }

    /// Receives requests before OS authorization and delivery in integration tests.
    private let submitRequest: ((UNNotificationRequest) -> Void)?

    init(submitRequest: ((UNNotificationRequest) -> Void)? = nil) {
        self.submitRequest = submitRequest
        super.init()
    }

    func deliver(_ content: UNMutableNotificationContent, identifier: String) {
        content.sound = .default
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        if let submitRequest { submitRequest(request) }
        else { whenAuthorized { UNUserNotificationCenter.current().add(request) } }
    }

    /// A workflow run came to need the user, completed or failed; a click shows the run.
    func notify(project: ProjectWindowController, run: WorkflowRun, body: String) {
        let content = UNMutableNotificationContent()
        content.title = run.title
        content.body = body
        content.userInfo = ["project": project.project.id.uuidString, "workflowRun": run.id.uuidString]
        deliver(content, identifier: UUID().uuidString)
    }

    typealias Approval = (id: UUID, allow: String?, reject: String?, title: String)

    func notify(project: ProjectWindowController, session: AgentSessionRecord, approval: Approval?,
                run: WorkflowRun? = nil) {
        let content = UNMutableNotificationContent()
        content.title = run?.title ?? session.title
        content.body = Self.notificationBody(status: session.status, permissionTitle: approval?.title)
        var info = ["project": project.project.id.uuidString, "session": session.id.uuidString]
        if let run { info["workflowRun"] = run.id.uuidString }
        if session.status == .needsApproval, let a = approval {
            content.categoryIdentifier = Self.approvalCategory
            info["permission"] = a.id.uuidString
            info["allow"] = a.allow
            info["reject"] = a.reject
        }
        content.userInfo = info
        deliver(content, identifier: approval?.id.uuidString ?? UUID().uuidString)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo as? [String: String] ?? [:]
        let action = response.actionIdentifier
        Task { @MainActor in
            self.handle(info: info, action: action)
            completionHandler()
        }
    }

    func handle(info: [String: String], action: String) {
        guard let pid = info["project"].flatMap(UUID.init(uuidString:)), let c = controllers[pid]?.value else { return }
        let sid = info["session"].flatMap(UUID.init(uuidString:))
        let permission = info["permission"].flatMap(UUID.init(uuidString:))
        let manager = c.agentManager
        if info["permission"] != nil {
            guard let sid, let permission, manager?.transcript(sid).items.contains(where: {
                if case .permission(let id, _, nil) = $0 { return id == permission }
                return false
            }) == true else { return }
        }
        if action == Self.allowAction || action == Self.denyAction {
            if let rawRun = info["workflowRun"] {
                guard let id = UUID(uuidString: rawRun), let sid, c.workflowRun(forSession: sid)?.id == id else { return }
            }
            let opt = action == Self.allowAction ? info["allow"] : info["reject"]
            if let sid, let permission {
                manager?.answer(sid, permission: permission, optionId: opt)
            }
            return
        }
        guard action == UNNotificationDefaultActionIdentifier else { return }
        if let run = info["workflowRun"].flatMap(UUID.init(uuidString:)) {
            c.revealWorkflowRun(run)
        } else if let sid, c.agentManager?.sessions.contains(where: { $0.id == sid }) == true {
            c.focusAgentSession(sid)
        }
    }
}

// MARK: - Per-project integration

extension ProjectWindowController {
    static func agentsEnabled(settings: AppSettings, projectSettings: ProjectSettings) -> Bool {
        settings.isEnabled(.agents) && !projectSettings.disabledPlugins.contains(.agents)
    }

    /// Paths from agents are canonical; editor paths may not be.
    static func samePath(_ a: String, _ b: String) -> Bool { canonicalPath(a) == canonicalPath(b) }

    var agentsEnabled: Bool { Self.agentsEnabled(settings: settings, projectSettings: projectSettings) }

    /// `<AppSupport>/Moka/projects/<project-id>-agents/`
    var agentStoreDirectory: URL {
        environment.store.baseURL.appendingPathComponent("projects/\(project.id.uuidString)-agents", isDirectory: true)
    }

    /// nil = not an agent action; otherwise whether the menu item is enabled.
    func agentMenuEnabled(_ action: Selector?) -> Bool? {
        switch action {
        case #selector(showAgentsTool(_:)): return agentsEnabled
        case #selector(toggleSessionDetails(_:)): return agentsEnabled && agentsPanel?.selectedSessionID != nil
        case #selector(addToAgentContext(_:)): return agentsEnabled && current?.activeDocument != nil
        case #selector(newAgentSession(_:)), #selector(launchClaudeCode(_:)), #selector(launchCodex(_:)): return agentsEnabled && repository != nil
        case #selector(askAgentAboutSelection(_:)), #selector(fixWithAgent(_:)): return agentsEnabled && repository != nil && current?.activeDocument != nil
        default: return nil
        }
    }

    // MARK: Manager

    /// The project's session manager, created on first use. nil when the plugin is disabled.
    @discardableResult
    func ensureAgentManager() -> SessionManager? {
        guard agentsEnabled else { return nil }
        if let m = agentManager { return m }
        guard !didShutdown else { return nil }
        let m = SessionManager(projectRoot: project.rootPath, store: SessionStore(directory: agentStoreDirectory), settings: settings,
                               projectSettings: projectSettings, profiles: settings.effectiveAgentProfiles)
        m.mcpServers = { [weak self] in self?.agentTools(for: $0) ?? [] }
        m.fileProvider = { [weak self] path in self?.unsavedText(forAgentPath: path) }
        m.fileWritten = { [weak self] path in self?.agentWrote(path) }
        m.onProfileVerified = { id in AppEnvironment.shared.update { $0.verifiedAgentProfiles.insert(id) } }
        agentObserver = m.addObserver { [weak self] id in self?.agentSessionChanged(id) }
        agentManager = m
        installPRWatcher(for: m)
        taskManagerController?.updateActivity()
        agentCenter.register(self)
        for r in m.sessions {
            agentStatuses[r.id] = r.status
            agentMilestones.updateValue(Self.taskMilestone(r), forKey: r.id)
        }
        if settings.resumeAgentsOnOpen {
            for r in m.sessions where r.interrupted && !r.worktreeRemoved { Task { try? await m.resume(r.id) } }
        }
        updateAgentsStripe()
        return m
    }

    /// Moka's own tools for a session, in its folder.
    func agentTools(for session: AgentSessionRecord) -> [[String: Any]] {
        guard settings.agentTools else { return [] }
        func has(_ plugin: PluginID) -> Bool { settings.isEnabled(plugin) && !projectSettings.disabledPlugins.contains(plugin) }
        let c = ProjectTools.Configuration(root: session.worktreePath, cache: cacheDirectory.path,
                                           excluded: settings.excludedFolders + projectSettings.excludedFolders,
                                           symbols: has(.symbolIndex), analysis: has(.staticAnalysis))
        return ProjectTools.entry(c).map { [$0] } ?? []
    }

    /// Per-project memory of the panel: its sources filter and Recent / History.
    var agentsSourcesKey: String { "MokaAgents.sources:\(project.id.uuidString)" }
    var agentsListModeKey: String { "MokaAgents.listMode:\(project.id.uuidString)" }

    static let sessionDetailsKey = "agents.sessionDetailsVisible"
    /// The user's choice to show the details sidebar beside conversations (default on).
    var sessionDetailsPreferred: Bool {
        get { UserDefaults.standard.object(forKey: Self.sessionDetailsKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: Self.sessionDetailsKey) }
    }

    /// Shows the selected session's conversation in place of the editor (with its details beside it), or the editor
    /// again. A review open beside the conversation closes either way.
    func displayConversation(_ visible: Bool) {
        defer { updateToolbarCrumb() }
        // The centre takes the conversation back from beside the editor; showing the editor leaves it there.
        if visible { leaveConversationBeside() }
        sessionInspector?.removeFromSuperview()
        workspace.isHidden = false
        agentReview?.removeFromSuperview()
        agentReview = nil
        editorSplit.isHidden = visible && agentsPanel?.detailPane != nil
        guard let pane = agentsPanel?.detailPane else { return }
        if conversationBesideHost != nil { return }
        if visible && pane.superview !== workspace {
            pane.removeFromSuperview()
            pane.translatesAutoresizingMaskIntoConstraints = false
            workspace.addSubview(pane)
            NSLayoutConstraint.activate([pane.leadingAnchor.constraint(equalTo: workspace.leadingAnchor), pane.trailingAnchor.constraint(equalTo: workspace.trailingAnchor), pane.topAnchor.constraint(equalTo: workspace.topAnchor), pane.bottomAnchor.constraint(equalTo: workspace.bottomAnchor)])
        }
        pane.isHidden = !visible
        if visible { showSessionDetails(sessionDetailsPreferred) }
    }

    /// Whether the conversation, not the editor, is in the centre.
    var conversationVisible: Bool { agentsPanel?.detailPane.superview === workspace && agentsPanel?.detailPane.isHidden == false }

    /// Adds or removes the details sidebar beside the conversation (not while a review is open; it has its own file list).
    func showSessionDetails(_ show: Bool) {
        let id = agentsPanel?.selectedSessionID
        let canShow = show && agentReview == nil && id != nil && conversationVisible
        agentsPanel?.detailView.inspectorShown = canShow
        guard canShow, let id, let inspector = makeSessionInspector() else {
            sessionInspector?.removeFromSuperview()
            return
        }
        inspector.show(id)
        guard inspector.superview == nil else { return }
        // The conversation absorbs window resizes; the sidebar keeps its width.
        conversationReviewSplit.arrange(sideBySide: true, .init(.second(SessionInspectorView.preferredWidth),
                                                                minimums: (300, 220), name: "agents.details"))
        conversationReviewSplit.setPanes(workspace, inspector)
    }

    private func makeSessionInspector() -> SessionInspectorView? {
        if let i = sessionInspector { return i }
        guard let m = agentManager else { return nil }
        let i = SessionInspectorView(manager: m)
        i.onReview = { [weak self] id in self?.showAgentReview(id) }
        i.onReviewFile = { [weak self] id, file in self?.showAgentReview(id, file: file) }
        i.onOpenWorktree = { [weak self] path in self?.goToWorktree(path) }
        i.onHide = { [weak self] in self?.toggleSessionDetails(nil) }
        i.onRefreshPullRequests = { [weak self] in
            guard let w = self?.prWatcher else { return }
            Task { await w.pollNow(force: true) }
        }
        i.onCleanUp = { [weak self] id in self?.cleanUpSession(id) }
        i.onSetFixMode = { [weak self] id, mode in self?.prWatcher?.fixRounds?.setMode(id, mode) }
        i.onSendFixes = { [weak self] id, items in
            guard let f = self?.prWatcher?.fixRounds else { return }
            Task { await f.send(id, itemIDs: items) }
        }
        i.onPushFixes = { [weak self] id in
            guard let f = self?.prWatcher?.fixRounds else { return }
            Task { @MainActor in
                do { try await f.pushFixes(id) } catch { self?.showAlert(NSAlert(error: error)) }
            }
        }
        i.onSendReply = { [weak self] id, comment, body in self?.sendReviewReply(id, comment: comment, body: body) }
        i.onEditReply = { [weak self] id, comment in self?.editReviewReply(id, comment: comment) }
        i.onSkipReply = { [weak self] id, comment in self?.prWatcher?.fixRounds?.skipReply(id, commentID: comment) }
        i.onOpenHistoryFile = { [weak self] id, f in self?.openSessionHistoryFile(id, f) }
        sessionInspector = i
        applyIslands()
        return i
    }

    /// Closes a session review: back to the conversation and its details.
    func closeAgentReview() {
        guard agentReview != nil else { return }
        displayConversation(true)
    }

    /// Where the bottom terminal opens while the Agents tool shows a session: that session's worktree.
    func agentTerminalPath() -> String? {
        guard leftTool == .agents, let id = agentsPanel?.selectedSessionID,
              let session = agentManager?.sessions.first(where: { $0.id == id }), !session.worktreeRemoved else { return nil }
        return session.worktreePath
    }

    /// ⌥⌘I and the header's sidebar button: shows or hides the details beside the conversation.
    @objc func toggleSessionDetails(_ sender: Any?) {
        guard agentsPanel?.selectedSessionID != nil else { return }
        if !conversationVisible, agentsEnabled { showTool(.agents) }
        guard conversationVisible else { return }
        if agentReview != nil { displayConversation(true) }   // leave the review, back to conversation + details
        let show = sessionInspector?.superview == nil
        sessionDetailsPreferred = show
        showSessionDetails(show)
    }

    func makeAgentsPanel() -> AgentsPanel? {
        if let p = agentsPanel { return p }
        guard let m = ensureAgentManager() else { return nil }
        let p = AgentsPanel(manager: m, settings: settings, hosted: true)
        p.showsTitle = false   // the tool window dock already shows "Agents"
        p.onActivate = { [weak self] _ in
            // Selecting a session shows its conversation (where it already is when beside the editor); "Switch to
            // Worktree" switches worktrees.
            guard let self else { return }
            if self.conversationBesideHost == nil { self.displayConversation(true) }
        }
        p.onActivateExternal = { [weak self] _ in self?.displayConversation(true) }
        p.onOpenFile = { [weak self] path, line in self?.openAgentFile(path, line: line) }
        p.onOpenWorktree = { [weak self] path in self?.goToWorktree(path) }
        p.currentWorktree = current?.path
        p.onNewSession = { [weak self] in self?.presentNewSession() }
        p.onRequestDraft = { [weak self] items, prompt in self?.presentNewSession(attachments: items, prompt: prompt) }
        p.onStartDraft = { [weak self] req in
            guard let self else { return }
            let created = self.draftOnCreated
            self.draftOnCreated = nil
            self.startAgentSession(req, onCreated: created)
        }
        p.onResumeExternal = { [weak self] session in self?.resumeInTerminal(session) }
        p.onReview = { [weak self] id in self?.showAgentReview(id) }
        p.onReviewFile = { [weak self] id, file in self?.showAgentReview(id, file: file) }
        p.onFinish = { [weak self] id in self?.presentFinishSession(id) }
        p.onLetGoOfRequest = { [weak self] id, close in try await self?.letGoOfRequest(id, close: close) }
        p.onOpenHistoryFile = { [weak self] id, f in self?.openSessionHistoryFile(id, f) }
        p.detailView.onToggleInspector = { [weak self] in self?.toggleSessionDetails(nil) }
        p.detailView.onOpenTerminal = { [weak self] id in self?.openAgentTerminal(id) }
        p.detailView.onToggleBeside = { [weak self] in self?.toggleConversationBeside() }
        p.detailView.onNewSession = { [weak self] in self?.presentNewSession() }
        // The panel's own memory, per project.
        let d = UserDefaults.standard
        if d.object(forKey: agentsSourcesKey) != nil { p.sources = SessionSources(rawValue: d.integer(forKey: agentsSourcesKey)) }
        if let mode = d.string(forKey: agentsListModeKey).flatMap(SessionListMode.init(rawValue:)) { p.listMode = mode }
        p.onSourcesChange = { [weak self] s in guard let self else { return }; d.set(s.rawValue, forKey: self.agentsSourcesKey) }
        p.onListModeChange = { [weak self] m in guard let self else { return }; d.set(m.rawValue, forKey: self.agentsListModeKey) }
        configureWorkflowSessions(p)
        agentsPanel = p
        p.setEditorSuggestions(editorContextSuggestions())
        applyIslands()   // the conversation pane is created with the panel, so it is styled now, not on the next theme change
        return p
    }

    /// Continues a Claude Code CLI session in the Moka terminal, in the directory it ran in.
    func resumeInTerminal(_ session: ExternalSession) {
        let dir = FileManager.default.fileExists(atPath: session.cwd) ? session.cwd : current.path
        let id = session.id.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" } ? session.id : shellQuote(session.id)
        displayConversation(false)
        setBottomTool(.terminal)
        terminalPanel.show(worktreePath: dir, createIfEmpty: false)
        terminalPanel.runInDedicatedTab(named: "Claude", command: "claude --resume \(id)", reuse: false)
    }

    /// Opens the session's review beside its conversation, in place of the details sidebar.
    func showAgentReview(_ id: UUID, file: PendingReviewFile? = nil) {
        guard let manager = agentManager else { return }
        let review: ReviewChangesView
        if let current = agentReview, current.sessionID == id {
            review = current
        } else {
            if visibleTool(at: .left) != .agents { showTool(.agents) }
            if agentsPanel?.selectedSessionID != id { agentsPanel?.select(id) }
            displayConversation(true)
            sessionInspector?.removeFromSuperview()
            agentsPanel?.detailView.inspectorShown = false
            review = ReviewChangesView(manager: manager, sessionID: id, settings: settings)
            review.onEdit = { [weak self] path, line in self?.openAgentFile(path, line: line) }
            review.onClose = { [weak self] in self?.closeAgentReview() }
            // The feedback line messages the session like the composer: same lock, same "continued by you".
            if let panel = agentsPanel {
                review.composerLock = panel.composerLock
                review.onSend = panel.onSendMessage
            }
            let split = conversationReviewSplit
            // Maximize: the review takes the conversation's place too.
            review.onMaximizeChange = { [weak self, weak split] focused in
                self?.workspace.isHidden = focused
                split?.panesChanged()
            }
            split.arrange(from: 780, beside: .init(.fraction(0.4), minimums: (280, 320), name: "agents.review"),
                          stacked: .init(.fraction(0.48), minimums: (140, 180), name: "agents.review.stacked"))
            split.setPanes(workspace, review)
            agentReview = review
            applyIslands()
        }
        if let file { Task { await review.open(file) } }
    }

    /// The header's Open Terminal: the bottom terminal, in the session's worktree.
    func openAgentTerminal(_ id: UUID) {
        guard let s = agentManager?.sessions.first(where: { $0.id == id }), !s.worktreeRemoved else { return }
        setBottomTool(.terminal)
        terminalPanel.show(worktreePath: s.worktreePath, createIfEmpty: true)
    }

    func shutdownAgents() {
        leaveConversationBeside()
        if let o = agentObserver { agentManager?.removeObserver(o) }
        agentObserver = nil
        agentChangeThrottle.cancelAll()
        stopPRWatcher()
        agentManager?.shutdown()
        agentCenter.forget(project: project.id)
    }

    /// Plugin toggled or profiles edited in Settings.
    func agentSettingsChanged() {
        if !agentsEnabled, agentManager != nil {
            if leftTool == .agents { showTool(.project) }
            leaveConversationBeside()
            displayConversation(false)
            agentsPanel?.detailPane.removeFromSuperview()
            shutdownAgents()
            agentManager = nil
            taskManagerController?.updateActivity()
            agentsPanel = nil
            agentStatuses = [:]
            agentMilestones = [:]
            notifiedAgentPermissions = [:]
        } else if agentsEnabled {
            agentManager?.updateConfiguration(settings: settings, profiles: settings.effectiveAgentProfiles)
        }
        updateAgentsStripe()
    }

    func updateAgentsStripe() {
        leftStripe.setHidden(.agents, !agentsEnabled)
        syncNewSessionToolbarItem()
        fileTree.onAddToAgentContext = agentsEnabled ? { [weak self] paths in self?.addFilesToAgentContext(paths) } : nil
        let n = agentManager?.counts.needsUser ?? 0
        leftStripe.setBadge(.agents, n)
        agentCenter.report(project: project.id, needsUser: n)
    }

    // MARK: Editor bridging

    /// Unsaved text of an open document for that path in any worktree (nil: read from disk).
    func unsavedText(forAgentPath path: String) -> String? {
        let p = canonicalPath(path)
        for ctx in contexts.values {
            if let d = ctx.documents.first(where: { Self.samePath($0.path, p) }), d.isDirty { return d.text }
        }
        return nil
    }

    /// The agent wrote a file: refresh the open buffer unless it has unsaved edits.
    func agentWrote(_ path: String) {
        let p = canonicalPath(path)
        var conflicted = false
        for ctx in contexts.values {
            guard let d = ctx.documents.first(where: { Self.samePath($0.path, p) }) else { continue }
            if d.reloadFromDiskIfClean() { documentReloaded(d) }
            else if d.noteAgentWriteIfDirty(by: likelyWriter(of: p)) { conflicted = true }
        }
        if conflicted { refreshEditorArea() }
    }

    /// The session most likely to have written `path`: one working in a checkout that contains it, busy ones first,
    /// then the most recently active; `otherwise` when none is known.
    func likelyWriter(of path: String, otherwise: String = "an agent") -> String {
        let candidates = (agentManager?.sessions ?? []).filter { !$0.worktreeRemoved && path.hasPrefix(canonicalPath($0.worktreePath) + "/") }
        let busy: (AgentSessionRecord) -> Bool = { [.needsYou, .working].contains(SessionGroup.group(of: $0.status)) }
        return candidates.max { a, b in busy(a) != busy(b) ? !busy(a) : a.lastActivity < b.lastActivity }?.title ?? otherwise
    }

    /// The bar above `area`'s editor for `doc`'s conflict, wired to that document.
    func showDiskConflict(_ doc: Document?, in area: EditorArea) {
        area.setConflict(doc?.diskConflict)
        guard let doc, doc.diskConflict != nil else { return }
        area.conflictBar.onReload = { [weak self, weak doc] in
            guard let self, let doc else { return }
            doc.reloadFromDisk()
            self.documentReloaded(doc)
            self.refreshEditorArea()
        }
        area.conflictBar.onKeepMine = { [weak self, weak doc] in
            doc?.keepMine()
            self?.refreshEditorArea()
        }
        area.conflictBar.onCompare = { [weak self, weak doc] in
            guard let self, let doc else { return }
            self.compareWithDisk(doc)
        }
    }

    /// Compare: the unsaved buffer against the agent's version, in a sheet.
    private func compareWithDisk(_ doc: Document) {
        guard let window, let disk = Document.read(doc.path) else { return }
        let diff = FileDiffView(title: doc.name, leftTitle: "Your edits", left: doc.text, rightTitle: "On disk", right: disk,
                                language: doc.language, settings: settings)
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        sheet.title = "\(doc.name): your edits and the agent's"
        let close = FlatButton(title: "Done", style: .primary, target: self, action: #selector(endDiskCompare(_:)))
        close.keyEquivalent = "\u{1b}"
        let host = NSView()
        for v in [diff, close] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; host.addSubview(v) }
        NSLayoutConstraint.activate([
            diff.topAnchor.constraint(equalTo: host.topAnchor), diff.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            diff.trailingAnchor.constraint(equalTo: host.trailingAnchor), diff.bottomAnchor.constraint(equalTo: close.topAnchor, constant: -10),
            close.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -14), close.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -12),
        ])
        sheet.contentView = host
        window.beginSheet(sheet)
    }

    @objc private func endDiskCompare(_ sender: NSButton) {
        guard let sheet = sender.window else { return }
        sheet.sheetParent?.endSheet(sheet)
    }

    /// An editor save: rescan the review of the session whose worktree contains the file.
    func agentFileSaved(_ rawPath: String) {
        guard let m = agentManager else { return }
        let path = canonicalPath(rawPath)
        for r in m.sessions where !r.worktreeRemoved && path.hasPrefix(canonicalPath(r.worktreePath) + "/") {
            let id = r.id
            Task { await m.refreshReview(id) }
        }
    }

    /// What this window shows: a session, or the run of a recipe.
    var shownConversation: UUID? {
        if let run = displayedWorkflowRunID { return run }
        return conversationVisible || conversationBesideShown ? agentsPanel?.selectedSessionID : nil
    }

    /// The sessions here with such a status, and the runs that wait. A step's session is its run's.
    func waiting(for status: (SessionStatus) -> Bool) -> [AgentCenter.Waiting] {
        guard agentsEnabled else { return [] }
        var runs = Set<UUID>(), out: [AgentCenter.Waiting] = []
        func add(_ run: WorkflowRun) {
            guard runs.insert(run.id).inserted else { return }
            out.append(.init(id: run.id, since: run.updatedAt) { [weak self] in self?.revealWorkflowRun(run.id) })
        }
        if status(.needsInput) { for run in workflowRunner?.runs ?? [] { if case .needsUser = run.status { add(run) } } }
        for s in agentManager?.sessions ?? [] where status(s.status) {
            if let run = workflowRun(forSession: s.id) { if s.status.needsUser { add(run) }; continue }
            out.append(.init(id: s.id, since: s.lastActivity) { [weak self] in self?.focusAgentSession(s.id) })
        }
        return out
    }

    func focusAgentSession(_ id: UUID) {
        guard agentsEnabled else { return }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        showTool(.agents)
        agentsPanel?.select(id)
    }

    // MARK: Status changes (badge, notifications)

    func agentSessionChanged(_ id: UUID) {
        guard let m = agentManager else { return }
        leaveRemovedWorktree()
        guard let rec = m.sessions.first(where: { $0.id == id }) else {
            agentChangeThrottle.cancel(id)
            agentStatuses[id] = nil
            agentMilestones.removeValue(forKey: id)
            notifiedAgentPermissions[id] = nil
            refreshAgentActivity(id)
            return
        }
        let previous = agentStatuses.updateValue(rec.status, forKey: id)
        // A run's own sessions start as it walks its steps: the run's start is what moves the task.
        if previous == nil, rec.origin == .agents { advanceTask(rec.taskOrigin, .started) }
        let milestone = Self.taskMilestone(rec)
        if agentMilestones.updateValue(milestone, forKey: id) != .some(milestone) {
            advanceTask(rec.taskOrigin, milestone)
        }
        guard previous != rec.status || rec.status == .needsApproval else {
            agentChangeThrottle.submit(id)
            return
        }
        agentChangeThrottle.cancel(id)
        refreshAgentActivity(id)
        // No banner for a step's turn ending, or failing, while its run drives the session (the run's own banner tells
        // how it goes on). A turn the user runs in the session of a run that is not working keeps its banner.
        let run = workflowRun(forSession: id)
        noteWorkflowSessionWait(id, status: rec.status, run: run)
        if let run, rec.status == .doneUnreviewed || rec.status == .failed, isDrivenByWorkflow(id, run: run) { return }
        let showingAgent = (leftTool == .agents && conversationVisible || conversationBesideShown) && !mainSplit.isHidden
            && window?.isKeyWindow == true && agentsPanel?.selectedSessionID == id
        let showingRun = run.map { window?.isKeyWindow == true && displayedWorkflowRunID == $0.id } ?? false
        let showing = showingAgent || showingRun
        let deliver = AgentCenter.shouldNotify(rec.status, appActive: NSApp.isActive, showingSession: showing,
                                               enabled: agentNotificationsEnabled)
        if rec.status == .needsApproval {
            var pending: Set<UUID> = []
            for case .permission(let pid, let req, nil) in m.transcript(id).items {
                pending.insert(pid)
                guard deliver, notifiedAgentPermissions[id]?.contains(pid) != true else { continue }
                let approval: AgentCenter.Approval = (
                    pid, AgentCenter.option(in: req.options, allow: true),
                    AgentCenter.option(in: req.options, allow: false), req.toolCall.title
                )
                agentCenter.notify(project: self, session: rec, approval: approval, run: run)
            }
            notifiedAgentPermissions[id] = pending
        } else {
            notifiedAgentPermissions[id] = nil
            if deliver {
                agentCenter.notify(project: self, session: rec, approval: nil,
                                   run: rec.status.needsUser ? run : nil)
            }
        }
    }

    func refreshAgentActivity(_ id: UUID) {
        taskManagerController?.updateActivity()
        updateAgentsStripe()
        if let inspector = sessionInspector, inspector.superview != nil, inspector.sessionID == id { inspector.update() }
    }

    // MARK: New session draft

    /// Opens a new-session draft in the Agents panel (the sheet's replacement): the agent, prefill and Where default
    /// as the request came; Send starts the session.
    func presentNewSession(profileID: String? = nil, attachments: [Attachment] = [], prompt: String = "",
                           initialTitle: String? = nil, branchTitle: String? = nil, taskOrigin: TaskOrigin? = nil,
                           onCreated: ((UUID) -> Void)? = nil) {
        guard ensureAgentManager() != nil, let window else { return }
        guard repository != nil else {
            let a = NSAlert()
            a.messageText = "Agent sessions need a git repository"
            a.informativeText = "\(project.name) is not a git repository."
            a.beginInStyle(for: window)
            return
        }
        let prefill = DraftPrefill(prompt: prompt, attachments: attachments, initialTitle: initialTitle, branchTitle: branchTitle,
                                   taskOrigin: taskOrigin, profileID: profileID)
        guard let draft = makeNewSessionDraft(prefill, root: current.path) else { return }
        showAgents()
        if agentsPanel?.hasDraft != true { draftOnCreated = onCreated }
        agentsPanel?.showDraft(draft)
    }

    /// A draft with the current agent profiles; Where defaults to the current checkout unless another session is busy
    /// there, and to a new worktree for a task.
    func makeNewSessionDraft(_ prefill: DraftPrefill, root: String) -> NewSessionDraftView? {
        guard let m = ensureAgentManager() else { return nil }
        let profiles = settings.effectiveAgentProfiles
        let wanted = prefill.profileID ?? settings.defaultAgentProfileID
        let isolation = prefill.taskOrigin != nil ? (isolate: true, busyTitle: nil)
            : AgentListModel.defaultIsolation(sessions: m.sessions, currentRoot: root, isInPlace: { [weak m] in m?.isInPlace($0) ?? false })
        let draft = NewSessionDraftView(profiles: profiles, defaultProfileID: profiles.contains { $0.id == wanted } ? wanted : (profiles.first?.id ?? ""),
                                        isolationDefault: isolation, prefill: prefill)
        draft.projectRoot = root
        draft.loadModels = { [weak m] profile in await m?.discoverModels(profileID: profile.id) ?? [] }
        return draft
    }

    /// Presents the toolbar's draft in a popover under its button, without changing the selected editor or tool: the
    /// editor's suggestions are offered as chips and the composer takes the cursor. Cancel or ⎋ drops it without
    /// starting anything; Send closes it and starts the session once, through the existing launch flow. One popover
    /// per window: picking another agent replaces it.
    func presentToolbarSessionDraft(profileID: String, anchor: NSView?) {
        guard let anchor, repository != nil else { return }
        toolbarSessionPopover?.close()
        guard let draft = makeNewSessionDraft(DraftPrefill(profileID: profileID), root: current.path) else { return }
        draft.suggestions = editorContextSuggestions()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentSize = NSSize(width: 440, height: 440)
        let host = NSViewController()
        host.view = draft
        popover.contentViewController = host
        var started = false
        draft.onCancel = { [weak popover] in popover?.close() }
        // macOS's permission prompt takes the focus; a transient popover would close under it.
        draft.onDictationStarting = { [weak popover] starting in popover?.behavior = starting ? .applicationDefined : .transient }
        draft.onStart = { [weak self, weak popover] request in
            guard !started else { return }
            started = true
            popover?.close()
            self?.startAgentSession(request)
        }
        // A closed popover keeps its views in its window, so the microphone would stay live behind it.
        nonisolated(unsafe) var closeObserver: NSObjectProtocol?
        closeObserver = NotificationCenter.default.addObserver(forName: NSPopover.willCloseNotification, object: popover,
                                                               queue: nil) { [weak draft] _ in
            MainActor.assumeIsolated {
                draft?.stopDictation()
                if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
            }
        }
        toolbarSessionPopover = popover
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
        draft.focus()
    }

    // MARK: Editor suggestions

    /// What the composers offer from the editor: the selection (unless it is the whole file), then the open file.
    func editorContextSuggestions() -> [Attachment] {
        guard let ctx = current, let doc = ctx.activeDocument, !doc.path.isEmpty else { return [] }
        let file = Attachment.file(path: doc.path, root: ctx.path)
        let r = doc.editor.selectedRange
        guard r.length > 0, r.length < (doc.text as NSString).length, let selection = selectionAttachment() else { return [file] }
        return [selection, file]
    }

    /// Pushes the suggestions to the Agents composers: at once on a tab or worktree change, after a short pause on a
    /// selection change (so dragging a selection does not rebuild the chips on every move).
    func scheduleAgentSuggestions(immediate: Bool = false) {
        agentSuggestionsWork?.cancel()
        agentSuggestionsWork = nil
        guard agentsPanel != nil else { return }
        let push = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.agentSuggestionsWork = nil
            self.agentsPanel?.setEditorSuggestions(self.editorContextSuggestions())
        }
        if immediate { push.perform() } else {
            agentSuggestionsWork = push
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: push)
        }
    }

    /// The current editor selection as an attachment (nil when nothing is selected).
    func selectionAttachment() -> Attachment? {
        guard let doc = current?.activeDocument else { return nil }
        let r = doc.editor.selectedRange
        guard r.length > 0 else { return nil }
        let text = (doc.text as NSString).substring(with: r)
        let start = doc.text.position(ofUTF16Offset: r.location).line + 1
        // A selection of whole lines ends at the start of the next one; that line is not part of it.
        let last = doc.text.position(ofUTF16Offset: NSMaxRange(r))
        let end = max(start, last.character == 0 ? last.line : last.line + 1)
        return .selection(path: doc.path, root: current.path, text: text, startLine: start, endLine: end)
    }

    func startAgentSession(_ req: NewSessionRequest, onCreated: ((UUID) -> Void)? = nil) {
        if startRequestsForTesting != nil { startRequestsForTesting?.append(req); return }
        guard let m = ensureAgentManager() else { return }
        Task { @MainActor in
            do {
                // A message sends at once; without one the session opens with the attachments in its composer.
                let sendsNow = !req.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let id = try await m.start(title: req.initialTitle, prompt: sendsNow ? req.prompt : "",
                                           attachments: sendsNow ? req.attachments.map(\.block) : [],
                                           profileID: req.profileID, isolate: req.isolate, inPlaceRoot: req.root ?? current?.path,
                                           taskOrigin: req.taskOrigin, branchTitle: req.branchTitle,
                                           acpModel: req.model,
                                           initialDraft: sendsNow ? nil : .init(text: "", attachments: req.attachments.map { ($0.label, $0.block) }))
                onCreated?(id)
                if let repo = repository { worktrees = (await loadWorktrees(repo)) ?? worktrees }
                showTool(.agents)
                agentsPanel?.select(id, focusComposer: true)
            } catch {
                guard let window else { return }
                let a = NSAlert(error: error)
                a.beginInStyle(for: window)
            }
        }
    }

    // MARK: Finish sheet

    func presentFinishSession(_ id: UUID) {
        guard let m = agentManager, let window else { return }
        let sheet = FinishSessionSheet(manager: m, sessionID: id, mainWorktree: project.rootPath,
                                     defaultAction: settings.defaultFinishAction)
        // A run's anchor: Review fixes starts on the mode chosen when the run was launched.
        sheet.initialFixMode = workflowRunner?.runs.first { $0.anchorSession == id }?.fixMode
        sheet.onFinished = { [weak self] _ in
            guard let self, let repo = self.repository else { return }
            Task { @MainActor in self.worktrees = (await self.loadWorktrees(repo)) ?? self.worktrees }
        }
        // A fresh writer agent per draft (Regenerate asks again); the sheet stops it when it closes.
        sheet.describe = { [weak self] id in
            guard let self else { return (PRContext(agentName: "agent"), nil) }
            let context = await self.pullRequestContext(for: id)
            return (context, self.pullRequestWriterAgent())
        }
        sheet.present(in: window)
    }

    // MARK: Menu actions

    @objc func showAgentsTool(_ sender: Any?) {
        guard agentsEnabled else { return }
        toggleTool(.agents)
    }

    @objc func newAgentSession(_ sender: Any?) { presentNewSession() }
    @objc func launchClaudeCode(_ sender: Any?) { presentNewSession(profileID: "claude") }
    @objc func launchCodex(_ sender: Any?) { presentNewSession(profileID: "codex") }

    /// ⌥⌘K: the selection, or the file, to the selected session's composer (or a draft), without a popover.
    @objc func addToAgentContext(_ sender: Any?) {
        guard agentsEnabled else { return }
        if let a = askAttachment() { addAgentContext([a]) }
    }

    /// The project tree's "Add to Agent Context".
    func addFilesToAgentContext(_ paths: [String]) {
        addAgentContext(paths.map { Attachment.file(path: $0, root: current?.path) })
    }

    private func addAgentContext(_ items: [Attachment]) {
        guard !items.isEmpty else { return }
        showAgents()
        agentsPanel?.addContext(items, to: agentsPanel?.contextSessionID)
    }

    /// What Ask Agent and Add to Agent Context pass: the selection, or the whole file when nothing is selected.
    func askAttachment() -> Attachment? {
        if let a = selectionAttachment() { return a }
        guard let doc = current?.activeDocument else { return nil }
        return .file(path: doc.path, root: current.path)
    }

    /// ⌃⌘K: Agents opens with the selection (or the file) in the composer; nothing is sent.
    @objc func askAgentAboutSelection(_ sender: Any?) { askAgent(prefill: "") }
    /// Fix with Agent…: the same, the message starting "Fix ".
    @objc func fixWithAgent(_ sender: Any?) { askAgent(prefill: "Fix ") }

    func askAgent(prefill: String) {
        guard agentsEnabled, let attachment = askAttachment(), makeAgentsPanel() != nil else { return }
        showAgents()
        agentsPanel?.ask(attachment, prefill: prefill)
    }

    /// Shows the Agents tool with the conversation in the centre.
    func showAgents() {
        if visibleTool(at: .left) != .agents { showTool(.agents) } else if !conversationVisible { displayConversation(true) }
    }

    /// The editor's context menu: Ask Agent…, Fix with Agent…, Add to Agent Context (while Agents is on).
    func extendEditorMenu(_ menu: NSMenu) {
        guard agentsEnabled else { return }
        for (title, sel) in [("Ask Agent…", #selector(askAgentAboutSelection(_:))), ("Fix with Agent…", #selector(fixWithAgent(_:))),
                             ("Add to Agent Context", #selector(addToAgentContext(_:)))] {
            let it = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            it.target = self
            menu.addItem(it)
        }
    }

    // MARK: Automation harness

    /// `agents <sub>`: open | new-fake <scenario> | snapshot <dir>
    func runAgentsAutomation(_ arg: String, dir: URL) {
        let parts = arg.split(separator: " ", maxSplits: 1).map(String.init)
        switch parts.first ?? "" {
        case "open":
            showAgents()
        case "new-fake":
            guard let fixture = ProcessInfo.processInfo.environment["MOKA_FAKE_AGENT"], let m = ensureAgentManager() else { return }
            let scenario = parts.count > 1 ? parts[1] : "basic"
            let id = "fake-\(scenario)"
            m.addProfile(AgentProfile(id: id, name: "Fake (\(scenario))", icon: "sparkles", command: "python3", args: [fixture, scenario]))
            showAgents()
            Task { @MainActor in
                if let sid = try? await m.start(title: nil, prompt: "Fake agent task (\(scenario))", attachments: [], profileID: id) {
                    if let repo = self.repository { self.worktrees = (await self.loadWorktrees(repo)) ?? self.worktrees }
                    self.agentsPanel?.select(sid)
                }
            }
        case "new":
            // new <profileID> <prompt…>: starts a real session with a built-in/configured profile (automation only).
            let rest = parts.count > 1 ? parts[1].split(separator: " ", maxSplits: 1).map(String.init) : []
            guard rest.count == 2, let m = ensureAgentManager() else { return }
            showAgents()
            Task { @MainActor in
                do {
                    let sid = try await m.start(title: nil, prompt: rest[1], attachments: [], profileID: rest[0])
                    if let repo = self.repository { self.worktrees = (await self.loadWorktrees(repo)) ?? self.worktrees }
                    self.agentsPanel?.select(sid)
                } catch {
                    try? "error: \(error.localizedDescription)".write(to: dir.appendingPathComponent("agents-new-error.txt"), atomically: true, encoding: .utf8)
                }
            }
        case "watch":
            // watch [allow]: records status changes to agents-timeline.txt; with "allow" answers permissions with allow_once.
            guard let m = agentManager else { return }
            let allow = parts.count > 1 && parts[1] == "allow"
            let url = dir.appendingPathComponent("agents-timeline.txt")
            var last: [UUID: String] = [:]
            let t0 = Date()
            Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
                MainActor.assumeIsolated {
                    for r in m.sessions {
                        let st = "\(r.status)"
                        if last[r.id] != st {
                            last[r.id] = st
                            let line = String(format: "%6.1fs %@ %@\n", Date().timeIntervalSince(t0), String(r.id.uuidString.prefix(8)), st)
                            if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
                            else { try? line.write(to: url, atomically: true, encoding: .utf8) }
                        }
                        guard allow else { continue }
                        for case .permission(let pid, let req, nil) in m.transcript(r.id).items {
                            if let o = req.options.first(where: { $0.kind == "allow_once" }) { m.answer(r.id, permission: pid, optionId: o.id) }
                        }
                    }
                }
            }
        case "dump":
            guard let m = agentManager else { return }
            var out = ""
            for r in m.sessions {
                out += "session \(r.id) profile=\(r.profileID) status=\(r.status) branch=\(r.branch) worktree=\(r.worktreePath)\n"
                for item in m.transcript(r.id).items {
                    switch item {
                    case .user(_, let t, _): out += "  user: \(t.prefix(200))\n"
                    case .agent(_, let t): out += "  agent: \(t.prefix(300))\n"
                    case .thought(_, let t): out += "  thought: \(t.prefix(80))\n"
                    case .tool(let i): out += "  tool[\(i.kind.rawValue)/\(i.status.rawValue)]: \(i.title)\n"
                    case .plan(_, let e): out += "  plan: \(e.count) entries\n"
                    case .permission(_, let q, let a): out += "  permission: \(q.toolCall.title) options=\(q.options.map { $0.kind }) answer=\(a ?? "-")\n"
                    case .question(_, let f, let o): out += "  question: \(f.questions.map(\.text)) outcome=\(o.map { "\($0)" } ?? "-")\n"
                    case .error(_, let t): out += "  error: \(t)\n"
                    case .note(_, let t): out += "  note: \(t)\n"
                    case .instructions(_, _, let f): out += "  instructions: \(f.joined(separator: ", "))\n"
                    }
                }
            }
            try? out.write(to: dir.appendingPathComponent("agents-dump.txt"), atomically: true, encoding: .utf8)
        case "review":
            if let m = agentManager, let id = agentsPanel?.selectedSessionID ?? m.sessions.first?.id {
                showAgentReview(id)
            }
        case "finish-sheet":
            if let id = agentsPanel?.selectedSessionID ?? agentManager?.sessions.first?.id { presentFinishSession(id) }
        case "finish-merge":
            guard let m = agentManager, let id = agentsPanel?.selectedSessionID ?? m.sessions.first?.id else { return }
            let f = Finisher(manager: m, mainWorktree: project.rootPath)
            Task { @MainActor in
                var result = "ok"
                do {
                    try await f.commitPending(id, message: m.sessions.first { $0.id == id }?.title ?? "agent")
                    result = "\(try await f.run(id, .mergeLocally(strategy: .merge), removeWorktree: true))"
                } catch { result = "error: \(error.localizedDescription)" }
                try? result.write(to: dir.appendingPathComponent("finish-merge.txt"), atomically: true, encoding: .utf8)
                if let repo = self.repository { self.worktrees = (await self.loadWorktrees(repo)) ?? self.worktrees }
            }
        case "snapshot-sheets":
            if let v = agentReview, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                v.cacheDisplay(in: v.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("review.png"))
            }
            try? FinishSessionSheet.snapshotPNG()?.write(to: dir.appendingPathComponent("finish.png"))
        case "snapshot":
            guard let v = agentsPanel, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("agents.png"))
        default: break
        }
    }
}

// MARK: - The conversation beside the editor

extension ProjectWindowController {
    /// The host of the conversation beside the editor while it is there (it lives in the main surface, next to the
    /// editor and terminal split).
    var conversationBesideHost: ConversationBesideHost? {
        rightSplit.superview?.subviews.lazy.compactMap { $0 as? ConversationBesideHost }.first
    }

    /// Whether the conversation shows beside the editor now (for notifications: the user can see it).
    var conversationBesideShown: Bool { conversationBesideHost.map { !$0.isHiddenOrHasHiddenAncestor } ?? false }

    /// Moves the selected session's conversation (the same view: session, draft, focus and scroll stay) from the
    /// centre into a resizable column beside the editor and terminal. The editor comes back and absorbs width
    /// changes; the left tool stays as it is. `focusAgentSession` (or the header's button) returns it to the centre.
    func showConversationBesideEditor() {
        guard agentsEnabled, conversationBesideHost == nil, let panel = agentsPanel ?? makeAgentsPanel(),
              panel.selectedSessionID != nil, let surface = rightSplit.superview else { return }
        let pane = panel.detailPane
        let responder = Self.responder(in: pane, of: window)
        sessionInspector?.removeFromSuperview()
        agentReview?.removeFromSuperview()
        agentReview = nil
        panel.detailView.inspectorShown = false
        workspace.isHidden = false
        pane.removeFromSuperview()
        editorSplit.isHidden = false
        let host = ConversationBesideHost(pane: pane)
        host.onHidden = { [weak self] in self?.leaveConversationBeside() }
        host.install(in: surface, beside: rightSplit)
        pane.isHidden = false
        panel.detailView.besideShown = true
        applyIslands()
        if let responder { window?.makeFirstResponder(responder) }
    }

    /// Takes the conversation out of the beside column and back to the centre, hidden (the caller shows it, or
    /// leaves the editor there). Nothing happens when it is not beside the editor.
    func leaveConversationBeside() {
        guard let host = conversationBesideHost else { return }
        let pane = host.pane
        let responder = Self.responder(in: pane, of: window)
        host.uninstall()
        agentsPanel?.detailView.besideShown = false
        guard agentsPanel?.detailPane === pane else { return }   // the panel went with the plugin
        pane.translatesAutoresizingMaskIntoConstraints = false
        workspace.addSubview(pane)
        NSLayoutConstraint.activate([pane.leadingAnchor.constraint(equalTo: workspace.leadingAnchor), pane.trailingAnchor.constraint(equalTo: workspace.trailingAnchor), pane.topAnchor.constraint(equalTo: workspace.topAnchor), pane.bottomAnchor.constraint(equalTo: workspace.bottomAnchor)])
        pane.isHidden = true
        if let responder { DispatchQueue.main.async { [weak self] in if !pane.isHiddenOrHasHiddenAncestor { self?.window?.makeFirstResponder(responder) } } }
    }

    /// The conversation header's button: beside the editor, or back in the centre with the session list.
    func toggleConversationBeside() {
        if conversationBesideHost != nil {
            guard let id = agentsPanel?.selectedSessionID else { leaveConversationBeside(); return }
            showTool(.agents)
            if agentsPanel?.selectedSessionID != id { agentsPanel?.select(id) }
        } else {
            showConversationBesideEditor()
        }
    }

    /// The first responder when it sits inside `view` (the composer, a question's field), to give it focus back.
    private static func responder(in view: NSView, of window: NSWindow?) -> NSResponder? {
        guard let r = window?.firstResponder as? NSView, r.isDescendant(of: view) else { return nil }
        return r
    }
}

/// The column beside the editor that holds the conversation: a hairline divider the user drags to resize it, and
/// the conversation pane filling the rest. It starts 326 pt wide; the editor and terminal take every other change
/// in width. Hidden with its surface (Recipes, the task board), it hands the conversation back.
@MainActor final class ConversationBesideHost: NSView {
    static let minWidth: CGFloat = 260
    static let editorMinWidth: CGFloat = 320
    let pane: NSView
    var onHidden: (() -> Void)?
    private let handle = BesideDividerView()
    private var width: NSLayoutConstraint!
    /// The editor split's trailing pin to the surface, set aside while the column is in.
    private var editorTrailing: [NSLayoutConstraint] = []
    private var own: [NSLayoutConstraint] = []

    init(pane: NSView) {
        self.pane = pane
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        pane.translatesAutoresizingMaskIntoConstraints = false
        addSubview(pane)
        addSubview(handle)
        handle.onDrag = { [weak self] dx in self?.resize(by: dx) }
        NSLayoutConstraint.activate([
            handle.leadingAnchor.constraint(equalTo: leadingAnchor), handle.topAnchor.constraint(equalTo: topAnchor),
            handle.bottomAnchor.constraint(equalTo: bottomAnchor), handle.widthAnchor.constraint(equalToConstant: 1),
            pane.leadingAnchor.constraint(equalTo: handle.trailingAnchor), pane.trailingAnchor.constraint(equalTo: trailingAnchor),
            pane.topAnchor.constraint(equalTo: topAnchor), pane.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Conversation beside the editor")
    }
    required init?(coder: NSCoder) { fatalError() }

    var widthForTesting: CGFloat { width.constant }

    /// Pins the column to the right of `editor` (its sibling in `surface`), with the editor's old trailing edge.
    func install(in surface: NSView, beside editor: NSView) {
        editorTrailing = surface.constraints.filter { c in
            c.isActive && ((c.firstItem === editor && c.firstAttribute == .trailing) || (c.secondItem === editor && c.secondAttribute == .trailing))
        }
        NSLayoutConstraint.deactivate(editorTrailing)
        surface.addSubview(self)
        width = widthAnchor.constraint(equalToConstant: SessionDetailView.besideWidth)
        width.priority = .init(740)
        let room = editor.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.editorMinWidth)
        room.priority = .init(730)
        own = [
            leadingAnchor.constraint(equalTo: editor.trailingAnchor), trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            topAnchor.constraint(equalTo: editor.topAnchor), bottomAnchor.constraint(equalTo: editor.bottomAnchor),
            widthAnchor.constraint(greaterThanOrEqualToConstant: Self.minWidth), width, room,
        ]
        NSLayoutConstraint.activate(own)
        surface.layoutSubtreeIfNeeded()
    }

    func uninstall() {
        NSLayoutConstraint.deactivate(own)
        own = []
        pane.removeFromSuperview()
        removeFromSuperview()
        NSLayoutConstraint.activate(editorTrailing)
        editorTrailing = []
        onHidden = nil
    }

    private func resize(by dx: CGFloat) {
        let limit = max(Self.minWidth, (superview?.bounds.width ?? 0) - Self.editorMinWidth)
        width.constant = min(limit, max(Self.minWidth, width.constant - dx))
    }

    override func viewDidHide() {
        super.viewDidHide()
        // An ancestor hid (Recipes or the task board covering the main surface): hand the conversation back after
        // this pass, if it is still hidden then.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.superview != nil, self.isHiddenOrHasHiddenAncestor else { return }
            self.onHidden?()
        }
    }
}

/// The 1-pt hairline at the column's leading edge; a 7-pt band around it resizes the column.
@MainActor private final class BesideDividerView: NSView {
    var onDrag: ((CGFloat) -> Void)?
    private var last: CGFloat?
    override func draw(_ dirtyRect: NSRect) { ChromeTheme.current(for: self).hairline.setFill(); bounds.fill() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    private var hitBand: NSRect { bounds.insetBy(dx: -3, dy: 0) }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let s = superview else { return nil }
        return hitBand.contains(convert(point, from: s)) ? self : nil
    }
    override func resetCursorRects() { addCursorRect(hitBand, cursor: .resizeLeftRight) }
    override func mouseDown(with event: NSEvent) { last = event.locationInWindow.x }
    override func mouseDragged(with event: NSEvent) {
        guard let l = last else { return }
        onDrag?(event.locationInWindow.x - l)
        last = event.locationInWindow.x
    }
    override func mouseUp(with event: NSEvent) { last = nil }
}
