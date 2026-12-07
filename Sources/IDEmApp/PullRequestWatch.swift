import AppKit
import UserNotifications
import IDEmCore
import IDEmAgents
import IDEmReview

/// Follows the project's pull/merge requests while its window is open: polls on start, on a timer (faster while the
/// app is active), on window focus and on wake; notifies when something happens on one.
extension ProjectWindowController {
    func installPRWatcher(for m: SessionManager) {
        prWatcher?.stop()
        let w = PRWatcher(manager: m, backend: { [weak self] in await self?.pullRequestBackend() })
        w.onEvent = { [weak self] id, e in self?.pullRequestEvent(id, e) }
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
