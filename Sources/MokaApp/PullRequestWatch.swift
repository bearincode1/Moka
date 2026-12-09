import AppKit
import UserNotifications
import MokaCore
import MokaAgents
import MokaReview
import MokaGitUI

/// Follows the project's pull/merge requests while its window is open: polls on start, on a timer (faster while the
/// app is active), on window focus and on wake; notifies when something happens on one.
extension ProjectWindowController {
    func installPRWatcher(for m: SessionManager) {
        prWatcher?.stop()
        let w = PRWatcher(manager: m, backend: { [weak self] in await self?.pullRequestBackend() })
        w.onEvent = { [weak self] id, e in self?.pullRequestEvent(id, e) }
        w.onPolled = { [weak self] id, status, backend in await self?.checkSpecGate(anchor: id, status: status, backend: backend) }
        let fixes = FixRounds(manager: m, mainWorktree: project.rootPath)
        fixes.onNotice = { [weak self] id, notice in
            switch notice {
            case .fixesReady(let s): self?.pullRequestEvent(id, .fixesReady(s))
            case .pushed(let sha): self?.pullRequestEvent(id, .fixesPushed(sha))
            case .needsYou(let why): self?.pullRequestEvent(id, .needsYou(why))
            }
        }
        fixes.runs = { [weak self] in self?.workflowRunner }
        w.fixRounds = fixes
        prWatcher = w
        removePRObservers()
        let nc = NotificationCenter.default
        prObservers.append(nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.prWatcher?.setActive(true)
                self?.pullRequestsNeedRefresh()
            }
        })
        prObservers.append(nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.prWatcher?.setActive(false) }
        })
        prObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.pullRequestsNeedRefresh() }
        })
        w.setActive(NSApp?.isActive ?? true)
        w.start()
    }

    func stopPRWatcher() {
        prWatcher?.stop()
        prWatcher = nil
        removePRObservers()
    }

    private func removePRObservers() {
        for o in prObservers {
            NotificationCenter.default.removeObserver(o)
            NSWorkspace.shared.notificationCenter.removeObserver(o)
        }
        prObservers = []
    }

    /// Window focus, app activation, wake: poll now (no-op while a poll runs or polling is paused).
    func pullRequestsNeedRefresh() {
        guard let w = prWatcher else { return }
        Task { await w.pollNow() }
    }

    func pullRequestBackend() async -> ReviewBackend? {
        if let o = prBackendOverride { return o }
        return await ReviewBackendFactory.detect(worktree: project.rootPath, gitlabHost: settings.gitlabHost)
    }

    /// A poll of session `anchor`'s request: when it is the draft holding a workflow run's spec, its reviews may answer
    /// the run's approval gate.
    func checkSpecGate(anchor: UUID, status: PullRequestStatus, backend: ReviewBackend) async {
        await workflowRunner?.checkSpecGate(anchor: anchor, status: status, backend: backend)
    }

    func pullRequestEvent(_ id: UUID, _ e: PREvent) {
        guard agentNotificationsEnabled, let rec = prWatcher?.manager.sessions.first(where: { $0.id == id }) else { return }
        agentCenter.notify(project: self, session: rec, event: e)
    }
}

extension AgentCenter {
    /// What a notification about a pull/merge request says; nil when the event is not announced (an approval shows on
    /// the session only).
    static func pullRequestBody(_ e: PREvent, number: Int, base: String) -> String? {
        switch e {
        case .changesRequested: return "Changes requested on #\(number)"
        case .checksFailed: return "Checks failed on #\(number)"
        case .conflict: return "#\(number) conflicts with \(base)"
        case .newComments(let n): return "\(n) new comment\(n == 1 ? "" : "s") on #\(number)"
        case .merged: return "#\(number) was merged"
        case .closed: return "#\(number) was closed"
        case .approved: return nil
        case .fixesReady(let what): return "Fixes ready on #\(number) · \(what)"
        case .fixesPushed(let sha): return "Pushed review fixes to #\(number) (\(sha))"
        case .needsYou(let why): return "#\(number) needs you: \(why)"
        }
    }

    func notify(project: ProjectWindowController, session: AgentSessionRecord, event: PREvent) {
        guard let pr = session.pr, let body = Self.pullRequestBody(event, number: pr.number, base: session.baseBranch) else { return }
        let content = UNMutableNotificationContent()
        content.title = session.title
        content.body = body
        content.userInfo = ["project": project.project.id.uuidString, "session": session.id.uuidString]
        deliver(content, identifier: UUID().uuidString)
    }
}

extension ProjectWindowController {
    /// Clean Up on a merged or closed session: asks (remote branch too?), then removes the worktree and branches.
    func cleanUpSession(_ id: UUID) {
        guard let m = agentManager, let r = m.sessions.first(where: { $0.id == id }) else { return }
        let (alert, box) = PullRequestAlerts.cleanUp(r)
        let run: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
            guard resp == .alertFirstButtonReturn, let self else { return }
            let deleteRemote = box.state == .on
            Task { @MainActor in
                do {
                    let warnings = try await Finisher(manager: m, mainWorktree: self.project.rootPath)
                        .cleanUp(id, deleteRemoteBranch: deleteRemote)
                    if let repo = self.repository { self.worktrees = (await self.loadWorktrees(repo)) ?? self.worktrees }
                    if !warnings.isEmpty {
                        let w = NSAlert()
                        w.messageText = "Cleaned up with warnings"
                        w.informativeText = warnings.joined(separator: "\n")
                        self.showAlert(w)
                    }
                } catch {
                    self.showAlert(NSAlert(error: error))
                }
            }
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: run) } else { run(alert.runModal()) }
    }

    /// Before deleting a session whose request is open: close it (or not) and stop following it.
    func letGoOfRequest(_ id: UUID, close: Bool) async throws {
        guard let m = agentManager else { return }
        let backend = close ? await pullRequestBackend() : nil
        try await Finisher(manager: m, mainWorktree: project.rootPath, backend: backend).letGoOfOpenRequest(id, close: close)
    }

    /// Posts a reply the agent drafted, as the user, on the session's request.
    func sendReviewReply(_ id: UUID, comment: String, body: String) {
        guard let f = prWatcher?.fixRounds else { return }
        Task { @MainActor in
            guard let backend = await self.pullRequestBackend() else {
                let a = NSAlert(); a.messageText = "No GitHub or GitLab remote to post the reply to"
                self.showAlert(a); return
            }
            do { try await f.sendReply(id, commentID: comment, body: body, backend: backend) }
            catch { self.showAlert(NSAlert(error: error)) }
        }
    }

    /// Edit… on a drafted reply: shows the text to change, then sends it.
    func editReviewReply(_ id: UUID, comment: String) {
        guard let body = agentManager?.sessions.first(where: { $0.id == id })?.pr?.replies?
            .first(where: { $0.comment.id == comment })?.body else { return }
        let (alert, text) = PullRequestAlerts.editReply(body)
        let done: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
            guard resp == .alertFirstButtonReturn else { return }
            let edited = text.string.trimmingCharacters(in: .whitespacesAndNewlines)
            if !edited.isEmpty { self?.sendReviewReply(id, comment: comment, body: edited) }
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: done) } else { done(alert.runModal()) }
    }

    func showAlert(_ a: NSAlert) {
        if let window { a.beginSheetModal(for: window) { _ in } } else { a.runModal() }
    }
}

extension ProjectWindowController {
    /// A changed file of a session whose worktree is gone: before and after the session, read from its kept history.
    func openSessionHistoryFile(_ id: UUID, _ file: HistoryFile) {
        guard let m = agentManager else { return }
        Task { @MainActor in
            guard let c = await m.historyContents(id, path: file.path, oldPath: file.oldPath) else {
                let a = NSAlert()
                a.messageText = "\((file.path as NSString).lastPathComponent) can't be shown"
                a.informativeText = "The commits this session's history points to are no longer in the repository."
                self.showAlert(a)
                return
            }
            DiffWindow.show(title: "\(file.path): session changes", leftTitle: "\(file.oldPath ?? file.path) — before session", left: c.old,
                            rightTitle: "after session", right: c.new, language: Language.detect(path: file.path), settings: self.settings)
        }
    }
}

extension ProjectWindowController {
    /// At window setup: a project with a pull/merge request to follow starts its session manager (and so the watcher)
    /// now, so the first poll and its notifications don't wait for the Agents tool to be opened.
    func startFollowingPullRequests() {
        guard agentsEnabled, agentManager == nil,
              SessionStore(directory: agentStoreDirectory).load().contains(where: { $0.pr?.watching == true }) else { return }
        _ = ensureAgentManager()
    }
}
