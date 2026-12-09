import Foundation
import MokaCore
import MokaReview

/// Something that changed on a watched pull/merge request since the last poll.
public enum PREvent: Equatable, Sendable {
    case changesRequested, approved, checksFailed, conflict, newComments(Int), merged, closed
    /// Review fix rounds: fixes wait for the user's push (with what they fix), were pushed (short sha), or a round
    /// stopped and needs the user (why).
    case fixesReady(String), fixesPushed(String), needsYou(String)
}

/// Polls the pull/merge requests of a project's sessions while the project is open, one after another, and records
/// what it sees on the sessions. There are no webhooks: Moka is a desktop app.
@MainActor
public final class PRWatcher {
    public static let activeInterval: TimeInterval = 90
    public static let inactiveInterval: TimeInterval = 300

    public let manager: SessionManager
    private let backend: @MainActor () async -> ReviewBackend?
    private let now: () -> Date
    public var onEvent: ((UUID, PREvent) -> Void)?
    /// After each successful poll of a session's request, with what it saw and the backend that saw it (a workflow
    /// run's spec gate is answered from the request's reviews). Awaited before the next request is polled.
    public var onPolled: ((UUID, PullRequestStatus, ReviewBackend) async -> Void)?
    /// Told every successful poll after `onPolled`: collects review feedback and starts fix rounds.
    public var fixRounds: FixRounds?
    /// Why polling is paused (the CLI is missing or signed out, or the project has no GitHub/GitLab remote); nil while
    /// polling. Cleared by `pollNow(force: true)` (Refresh).
    public private(set) var pausedReason: String?
    private var polling = false
    /// True while a poll runs (a refresh asked for meanwhile is dropped: the running poll covers it).
    public var isPolling: Bool { polling }
    private var timer: Timer?
    private var active = true

    /// `backend` is asked once per poll; it should detect the forge from the project root (a session's worktree may be gone).
    public init(manager: SessionManager, backend: @escaping @MainActor () async -> ReviewBackend?, now: @escaping () -> Date = Date.init) {
        self.manager = manager; self.backend = backend; self.now = now
    }

    /// Polls every watched request once, one after another. Returns at once while another poll runs or while paused
    /// (unless `force`, which also clears the pause).
    public func pollNow(force: Bool = false) async {
        if force { pausedReason = nil }
        guard pausedReason == nil, !polling, !manager.watchedPullRequests.isEmpty else { return }
        polling = true
        defer { polling = false }
        guard let backend = await backend() else { pausedReason = "No GitHub or GitLab remote"; return }
        for rec in manager.watchedPullRequests {
            guard let pr = manager.sessions.first(where: { $0.id == rec.id })?.pr, pr.watching else { continue }
            do {
                let status = try await backend.status(number: pr.number)
                manager.updatePullRequest(rec.id, status: status, error: nil, at: now())
                for e in Self.events(old: pr.status, new: status) { onEvent?(rec.id, e) }
                await onPolled?(rec.id, status, backend)
                await fixRounds?.polled(rec.id, status: status, backend: backend)
            } catch {
                manager.updatePullRequest(rec.id, status: nil, error: error.localizedDescription, at: now())
                if let e = error as? ReviewError {
                    switch e {
                    case .cliMissing, .notAuthenticated:
                        pausedReason = e.localizedDescription
                        return
                    default: break
                    }
                }
            }
        }
    }

    /// Starts the timer (90 s while the app is active, 300 s otherwise) and polls once.
    public func start() {
        schedule()
        Task { await pollNow() }
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// The app became active or inactive: switches the timer's interval.
    public func setActive(_ active: Bool) {
        guard active != self.active else { return }
        self.active = active
        if timer != nil { schedule() }
    }

    private func schedule() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: active ? Self.activeInterval : Self.inactiveInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.pollNow() }
        }
    }

    /// What changed between two polls. The first sighting reports only a request that is already merged or closed.
    static func events(old: PullRequestStatus?, new: PullRequestStatus) -> [PREvent] {
        if new.state != .open, old?.state != new.state { return [new.state == .merged ? .merged : .closed] }
        guard let old, new.state == .open else { return [] }
        var out: [PREvent] = []
        if new.reviewDecision != old.reviewDecision {
            if new.reviewDecision == "changes_requested" { out.append(.changesRequested) }
            if new.reviewDecision == "approved" { out.append(.approved) }
        }
        if new.checksStatus == "failure", old.checksStatus != "failure" || old.headSHA != new.headSHA { out.append(.checksFailed) }
        if new.hasConflicts, !old.hasConflicts { out.append(.conflict) }
        if let n = new.unresolvedThreads, let o = old.unresolvedThreads, n > o { out.append(.newComments(n - o)) }
        return out
    }
}
