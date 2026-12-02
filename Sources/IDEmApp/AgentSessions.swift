import AppKit
import UserNotifications
import IDEmCore
import IDEmAgents
import IDEmGit
import IDEmGitUI
import IDEmIndex

// MARK: - App-wide: dock badge and notifications

/// Cross-window agent state: the dock badge (sum of sessions that need the user across all project
/// windows) and user notifications with Allow / Deny actions.
@MainActor
final class AgentCenter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = AgentCenter()
    static let approvalCategory = "idem.agent.approval"
    static let allowAction = "idem.agent.allow"
    static let denyAction = "idem.agent.deny"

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
        case .needsApproval, .needsInput, .doneUnreviewed, .failed: return !appActive || !showingSession
        default: return false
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

    // MARK: Notifications

    private var canNotify: Bool { Bundle.main.bundleIdentifier != nil }   // `swift run` binaries have none and would crash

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

    func notify(project: ProjectWindowController, session: AgentSessionRecord, approval: (id: UUID, allow: String?, reject: String?)?) {
        whenAuthorized {
            let content = UNMutableNotificationContent()
            content.title = session.title
            switch session.status {
            case .needsApproval: content.body = "Waiting for your approval"
            case .needsInput: content.body = "Waiting for your input"
            case .doneUnreviewed: content.body = "Finished — ready for review"
            default: content.body = "Failed"
            }
            content.sound = .default
            var info: [String: String] = ["project": project.project.id.uuidString, "session": session.id.uuidString]
            if session.status == .needsApproval, let a = approval {
                content.categoryIdentifier = Self.approvalCategory
                info["permission"] = a.id.uuidString
                if let x = a.allow { info["allow"] = x }
                if let x = a.reject { info["reject"] = x }
            }
            content.userInfo = info
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "agent-\(session.id.uuidString)-\(session.status.rawValue)",
                                                                         content: content, trigger: nil))
        }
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
        guard let pid = info["project"].flatMap(UUID.init(uuidString:)), let c = controllers[pid]?.value,
              let sid = info["session"].flatMap(UUID.init(uuidString:)) else { return }
        if action == Self.allowAction || action == Self.denyAction {
            let opt = action == Self.allowAction ? info["allow"] : info["reject"]
            if let perm = info["permission"].flatMap(UUID.init(uuidString:)) {
                c.agentManager?.answer(sid, permission: perm, optionId: opt)
            }
            return
        }
        c.focusAgentSession(sid)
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

    /// `<AppSupport>/IDEm/projects/<project-id>-agents/`
    var agentStoreDirectory: URL {
        AppEnvironment.shared.store.baseURL.appendingPathComponent("projects/\(project.id.uuidString)-agents", isDirectory: true)
    }

    /// nil = not an agent action; otherwise whether the menu item is enabled.
    func agentMenuEnabled(_ action: Selector?) -> Bool? {
        switch action {
        case #selector(showAgentsTool(_:)): return agentsEnabled
        case #selector(newAgentSession(_:)), #selector(launchClaudeCode(_:)), #selector(launchCodex(_:)): return agentsEnabled && repository != nil
        case #selector(askAgentAboutSelection(_:)): return agentsEnabled && repository != nil && current?.activeDocument != nil
        default: return nil
        }
    }

    // MARK: Manager

    /// The project's session manager, created on first use. nil when the plugin is disabled.
    @discardableResult
    func ensureAgentManager() -> SessionManager? {
        guard agentsEnabled else { return nil }
        if let m = agentManager { return m }
        let m = SessionManager(projectRoot: project.rootPath, store: SessionStore(directory: agentStoreDirectory), settings: settings,
                               projectSettings: projectSettings, profiles: settings.effectiveAgentProfiles)
        m.fileProvider = { [weak self] path in self?.unsavedText(forAgentPath: path) }
        m.fileWritten = { [weak self] path in self?.agentWrote(path) }
        agentObserver = m.addObserver { [weak self] id in self?.agentSessionChanged(id) }
        agentManager = m
        AgentCenter.shared.register(self)
        for r in m.sessions { agentStatuses[r.id] = r.status }
        if settings.resumeAgentsOnOpen {
            for r in m.sessions where r.interrupted && !r.worktreeRemoved { Task { try? await m.resume(r.id) } }
        }
        updateAgentsStripe()
        return m
    }

    func makeAgentsPanel() -> AgentsPanel? {
        if let p = agentsPanel { return p }
        guard let m = ensureAgentManager() else { return nil }
        let p = AgentsPanel(manager: m, settings: settings)
        p.showsTitle = false   // the tool window dock already shows "Agents"
        p.onOpenFile = { [weak self] path, line in self?.openAgentFile(path, line: line) }
        p.onOpenWorktree = { [weak self] path in self?.switchToWorktree(path: canonicalPath(path)) }
        p.onNewSession = { [weak self] in self?.presentNewSession() }
        p.onReview = { [weak self] id in
            guard let self, let m = self.agentManager else { return }
            ReviewChangesWindow.show(manager: m, sessionID: id, settings: self.settings)
        }
        p.onFinish = { [weak self] id in self?.presentFinishSession(id) }
        agentsPanel = p
        return p
    }

    func shutdownAgents() {
        if let o = agentObserver { agentManager?.removeObserver(o) }
        agentObserver = nil
        agentManager?.shutdown()
        AgentCenter.shared.forget(project: project.id)
    }

    /// Plugin toggled or profiles edited in Settings.
    func agentSettingsChanged() {
        if !agentsEnabled, agentManager != nil {
            if rightTool == .agents { hideDock(.right) }
            shutdownAgents()
            agentManager = nil
            agentsPanel = nil
            agentStatuses = [:]
        } else if agentsEnabled {
            agentManager?.updateConfiguration(settings: settings, profiles: settings.effectiveAgentProfiles)
        }
        updateAgentsStripe()
    }

    func updateAgentsStripe() {
        rightStripe.setHidden(.agents, !agentsEnabled)
        let n = agentManager?.counts.needsUser ?? 0
        rightStripe.setBadge(.agents, n)
        AgentCenter.shared.report(project: project.id, needsUser: n)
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
        for ctx in contexts.values {
            if let d = ctx.documents.first(where: { Self.samePath($0.path, p) }), d.reloadFromDiskIfClean() { documentReloaded(d) }
        }
    }

    /// Opens a file (1-based line) from an agent, switching to the worktree that contains it.
    func openAgentFile(_ rawPath: String, line: Int) {
        let path = canonicalPath(rawPath)
        let roots = (worktrees.map(\.path) + (agentManager?.sessions.map(\.worktreePath) ?? [])).map(canonicalPath)
        if let wt = roots.filter({ path.hasPrefix($0 + "/") }).max(by: { $0.count < $1.count }), wt != canonicalPath(current.path) {
            switchToWorktree(path: wt)
        }
        openFile(path, line: max(0, line - 1))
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
        updateAgentsStripe()
        guard let rec = m.sessions.first(where: { $0.id == id }) else { agentStatuses[id] = nil; return }
        let previous = agentStatuses[id]
        agentStatuses[id] = rec.status
        guard previous != rec.status else { return }
        let showing = rightTool == .agents && (window?.isKeyWindow ?? false) && agentsPanel?.selectedSessionID == id
        guard AgentCenter.shouldNotify(rec.status, appActive: NSApp.isActive, showingSession: showing, enabled: settings.agentNotifications) else { return }
        var approval: (id: UUID, allow: String?, reject: String?)?
        if rec.status == .needsApproval {
            for item in m.transcript(id).items.reversed() {
                if case .permission(let pid, let req, nil) = item {
                    approval = (pid, AgentCenter.option(in: req.options, allow: true), AgentCenter.option(in: req.options, allow: false))
                    break
                }
            }
        }
        AgentCenter.shared.notify(project: self, session: rec, approval: approval)
    }

    // MARK: New session sheet

    func presentNewSession(profileID: String? = nil, attachments: [Attachment] = [], prompt: String = "") {
        guard let m = ensureAgentManager(), let window else { return }
        _ = m
        guard repository != nil else {
            let a = NSAlert()
            a.messageText = "Agent sessions need a git repository"
            a.informativeText = "\(project.name) is not a git repository."
            a.beginSheetModal(for: window) { _ in }
            return
        }
        let profiles = settings.effectiveAgentProfiles
        let wanted = profileID ?? settings.defaultAgentProfileID
        let sheet = NewSessionSheet(profiles: profiles, defaultProfileID: profiles.contains { $0.id == wanted } ? wanted : (profiles.first?.id ?? ""),
                                    initialAttachments: attachments, initialPrompt: prompt)
        sheet.projectRoot = current.path
        sheet.selectionProvider = { [weak self] in self?.selectionAttachment() }
        sheet.symbolPicker = { [weak self] done in self?.pickSymbolForAgent(done) }
        sheet.onStart = { [weak self] req in self?.startAgentSession(req) }
        sheet.present(in: window)
    }

    /// The current editor selection as an attachment (nil when nothing is selected).
    func selectionAttachment() -> Attachment? {
        guard let doc = current?.activeDocument else { return nil }
        let r = doc.editor.selectedRange
        guard r.length > 0 else { return nil }
        let text = (doc.text as NSString).substring(with: r)
        let start = doc.text.position(ofUTF16Offset: r.location).line + 1
        let end = doc.text.position(ofUTF16Offset: NSMaxRange(r)).line + 1
        return .selection(path: doc.path, root: current.path, text: text, startLine: start, endLine: end)
    }

    private func pickSymbolForAgent(_ done: @escaping (Attachment) -> Void) {
        let ctx = current!
        palette.show(over: window, title: "Attach Symbol", placeholder: "Symbol (e.g. save, User::find)") { q in
            guard !q.isEmpty, let index = ctx.index else { return [] }
            let syms = await index.search(q, kinds: nil, limit: 50)
            return syms.map { s in
                PaletteItem(title: s.name, subtitle: "\(s.qualifiedName)  ·  \(s.location.path)", icon: "f.circle") {
                    done(.symbol(name: s.name, path: s.location.path, line: s.location.range.start.line + 1))
                }
            }
        }
    }

    func startAgentSession(_ req: NewSessionRequest) {
        guard let m = ensureAgentManager() else { return }
        Task { @MainActor in
            do {
                let id = try await m.start(title: nil, prompt: req.prompt, attachments: req.attachments.map(\.block),
                                           profileID: req.profileID, isolate: req.isolate)
                if let repo = repository { worktrees = (await loadWorktrees(repo)) ?? worktrees }
                showTool(.agents)
                agentsPanel?.select(id)
            } catch {
                guard let window else { return }
                let a = NSAlert(error: error)
                a.beginSheetModal(for: window) { _ in }
            }
        }
    }

    // MARK: Finish sheet

    func presentFinishSession(_ id: UUID) {
        guard let m = agentManager, let window else { return }
        let sheet = FinishSessionSheet(manager: m, sessionID: id, mainWorktree: project.rootPath,
                                     defaultAction: settings.defaultFinishAction)
        sheet.onFinished = { [weak self] _ in
            guard let self, let repo = self.repository else { return }
            Task { @MainActor in self.worktrees = (await self.loadWorktrees(repo)) ?? self.worktrees }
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

    /// Opens the sheet with the current selection (or the file) attached.
    @objc func askAgentAboutSelection(_ sender: Any?) {
        var attachments: [Attachment] = []
        if let a = selectionAttachment() { attachments = [a] }
        else if let doc = current?.activeDocument { attachments = [.file(path: doc.path, root: current.path)] }
        presentNewSession(attachments: attachments)
    }

    // MARK: Automation harness

    /// `agents <sub>`: open | new-fake <scenario> | snapshot <dir>
    func runAgentsAutomation(_ arg: String, dir: URL) {
        let parts = arg.split(separator: " ", maxSplits: 1).map(String.init)
        switch parts.first ?? "" {
        case "open":
            if rightTool != .agents { showTool(.agents) }
        case "new-fake":
            guard let fixture = ProcessInfo.processInfo.environment["IDEM_FAKE_AGENT"], let m = ensureAgentManager() else { return }
            let scenario = parts.count > 1 ? parts[1] : "basic"
            let id = "fake-\(scenario)"
            m.addProfile(AgentProfile(id: id, name: "Fake (\(scenario))", icon: "sparkles", command: "python3", args: [fixture, scenario]))
            if rightTool != .agents { showTool(.agents) }
            Task { @MainActor in
                if let sid = try? await m.start(title: nil, prompt: "Fake agent task (\(scenario))", attachments: [], profileID: id, isolate: true) {
                    if let repo = self.repository { self.worktrees = (await self.loadWorktrees(repo)) ?? self.worktrees }
                    self.agentsPanel?.select(sid)
                }
            }
        case "review":
            if let m = agentManager, let id = agentsPanel?.selectedSessionID ?? m.sessions.first?.id {
                ReviewChangesWindow.show(manager: m, sessionID: id, settings: settings)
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
            try? ReviewChangesWindow.snapshotPNG()?.write(to: dir.appendingPathComponent("review.png"))
            try? FinishSessionSheet.snapshotPNG()?.write(to: dir.appendingPathComponent("finish.png"))
        case "snapshot":
            guard let v = agentsPanel, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("agents.png"))
        default: break
        }
    }
}
