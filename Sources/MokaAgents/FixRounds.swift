import Foundation
import MokaCore
import MokaGitUI
import MokaReview

/// What a review round wants the user to know.
public enum FixNotice: Equatable, Sendable {
    case fixesReady(String)
    case pushed(String)
    case needsYou(String)
}

/// Fixes the review feedback on sessions' pull/merge requests in rounds. The watcher hands it every poll of an open
/// request; it collects new comments, failing checks and conflicts, and (Prepare, Full auto) sends them to the
/// session's agent once they have settled, then stops at "fixes ready" or pushes. Manual only collects: the user sends.
/// Commits and pushes go through `Finisher` (credential gate); nothing is posted on the forge without the user.
@MainActor
public final class FixRounds {
    public static let maxAutomaticRounds = 3

    public let manager: SessionManager
    private let mainWorktree: String
    private let now: () -> Date
    public var onNotice: ((UUID, FixNotice) -> Void)?
    /// Rounds run in the background so polling of other requests goes on; one per session.
    private var running: [UUID: Task<Void, Never>] = [:]

    public init(manager: SessionManager, mainWorktree: String, now: @escaping () -> Date = Date.init) {
        self.manager = manager; self.mainWorktree = mainWorktree; self.now = now
    }

    /// Test hook: waits for the rounds started so far.
    func idle() async {
        while let t = running.values.first { await t.value }
    }

    private func record(_ id: UUID) -> AgentSessionRecord? { manager.sessions.first { $0.id == id } }

    /// Sessions that get rounds: plain sessions with an open request of their own, worktree still there.
    private func eligible(_ r: AgentSessionRecord) -> Bool {
        guard let pr = r.pr, pr.watching, pr.specDraft != true, r.origin != .workflow else { return false }
        return !r.worktreeRemoved && !manager.isInPlace(r)
    }

    // MARK: Polls

    public func polled(_ id: UUID, status: PullRequestStatus, backend: ReviewBackend) async {
        guard status.state == .open, let r = record(id), eligible(r), let pr = r.pr else { return }
        guard let details = try? await backend.details(number: pr.number) else { return }
        let checks = status.checksStatus == "failure" ? ((try? await backend.checks(number: pr.number)) ?? []) : []
        let u = FixInbox.update(pr: pr, status: status, comments: details.comments, checks: checks,
                                requestAuthor: details.summary.author, base: target(r), tip: r.tipCommit, now: now())
        manager.updateFixes(id) { p in
            p.inbox = (p.inbox ?? []) + u.added
            p.seenItems = (p.seenItems ?? []) + u.seen
            p.quietSince = u.quietSince
        }
        guard let r = record(id), let pr = r.pr else { return }

        if pr.round?.phase == .ready, let tip = r.tipCommit, status.headSHA != tip {
            let reason = "Someone else pushed to \(r.branch) while fixes wait. Push or drop the local fixes."
            if pr.attention != reason { needsYou(id, reason) }
            return
        }
        guard pr.mode != .manual, running[id] == nil else { return }
        guard pr.round?.phase != .running, pr.round?.phase != .ready, pr.attention == nil else { return }
        guard !r.status.isActive, manager.queuedCount(id) == 0 else { return }
        let inbox = pr.inbox ?? []
        guard FixInbox.mayStart(inbox: inbox, quietSince: pr.quietSince, status: status, now: now()) else { return }
        if (pr.autoRounds ?? 0) >= Self.maxAutomaticRounds {
            needsYou(id, "Stopped after \(Self.maxAutomaticRounds) automatic rounds. Push, send or change the mode to go on.")
            return
        }
        let last = Set(pr.lastAutoFailures ?? [])
        if let same = inbox.first(where: { $0.kind == .check && last.contains(FixInbox.signature($0)) }) {
            needsYou(id, "\(same.text) failed the same way after the last round.")
            return
        }
        start(id, items: inbox, automatic: true, status: status)
    }

    // MARK: The user's actions

    /// Manual's Send to Agent (any mode): a round with the chosen waiting items.
    public func send(_ id: UUID, itemIDs: [String]) async {
        guard let r = record(id), eligible(r), let pr = r.pr, running[id] == nil,
              pr.round?.phase != .running, pr.round?.phase != .ready, !r.status.isActive else { return }
        let wanted = Set(itemIDs)
        let items = (pr.inbox ?? []).filter { wanted.contains($0.id) }
        guard !items.isEmpty else { return }
        manager.updateFixes(id) { p in p.autoRounds = 0; p.attention = nil }
        start(id, items: items, automatic: false, status: pr.status)
        await running[id]?.value
    }

    /// Commits the ready round's fixes (and whatever else the worktree holds) and pushes them.
    public func pushFixes(_ id: UUID) async throws {
        guard let r = record(id), let round = r.pr?.round, round.phase == .ready else {
            throw SessionManagerError.failed("There are no review fixes waiting to be pushed.")
        }
        let f = Finisher(manager: manager, mainWorktree: mainWorktree)
        try await f.commitPending(id, message: FixRoundText.commitMessage(round.items))
        _ = try await f.run(id, .pushToOpenRequest, removeWorktree: false)
        let sha = record(id)?.tipCommit ?? ""
        manager.updateFixes(id) { p in
            p.round?.phase = .pushed; p.round?.pushedSHA = sha
            p.autoRounds = 0; p.attention = nil; p.lastAutoFailures = nil
        }
    }

    public func setMode(_ id: UUID, _ mode: FixMode) { manager.setFixMode(id, mode) }

    public func sendReply(_ id: UUID, commentID: String, body: String, backend: ReviewBackend) async throws {
        guard let pr = record(id)?.pr, let reply = pr.replies?.first(where: { $0.comment.id == commentID }) else { return }
        let c = reply.comment
        try await backend.postReply(number: pr.number,
                                    to: ReviewComment(id: c.id, author: c.author ?? "", body: c.text, path: c.path, line: c.line,
                                                      threadID: c.threadID, reviewID: c.reviewID),
                                    body: body)
        skipReply(id, commentID: commentID)
    }

    public func skipReply(_ id: UUID, commentID: String) {
        manager.updateFixes(id) { p in p.replies = p.replies?.filter { $0.comment.id != commentID } }
    }

    // MARK: A round

    private func start(_ id: UUID, items: [FixItem], automatic: Bool, status: PullRequestStatus?) {
        let taken = Set(items.map(\.id))
        var number = 0
        manager.updateFixes(id) { p in
            number = (p.roundCount ?? 0) + 1
            p.roundCount = number
            p.round = FixRound(number: number, items: items, phase: .running, automatic: automatic, startedAt: now())
            p.inbox = (p.inbox ?? []).filter { !taken.contains($0.id) }
        }
        running[id] = Task { [weak self] in
            await self?.run(id, number: number, items: items, automatic: automatic, status: status)
            self?.running[id] = nil
        }
    }

    private func run(_ id: UUID, number: Int, items: [FixItem], automatic: Bool, status: PullRequestStatus?) async {
        guard let r = record(id) else { return }
        let git = GitOperations(root: r.worktreePath)
        let base = target(r)
        do {
            _ = try await git.run(["fetch", "origin"])
            if let tip = r.tipCommit, let head = status?.headSHA, !head.isEmpty, head != tip {
                do { _ = try await git.run(["merge", "--ff-only", head]) }
                catch { return stop(id, "Someone else pushed to \(r.branch) and it can't be fast-forwarded here.") }
                manager.recordTip(id, head)
            }
            var conflictFiles: [String] = []
            if items.contains(where: { $0.kind == .conflict }) {
                do { _ = try await git.run(["merge", "--no-edit", "origin/\(base)"]) }
                catch {
                    conflictFiles = try await git.run(["diff", "--name-only", "--diff-filter=U"])
                        .split(separator: "\n").map(String.init)
                    if conflictFiles.isEmpty { return stop(id, "Merging origin/\(base) failed: \(error.localizedDescription)") }
                }
            }
            let needsAgent = items.contains { $0.kind != .conflict } || !conflictFiles.isEmpty
            if needsAgent {
                await manager.send(id, prompt: FixRoundText.message(number: number, items: items, base: base, conflictFiles: conflictFiles),
                                   attachments: [])
                let end = await manager.awaitTurnEnd(id)
                if end == nil || end == .failed { return stop(id, "The agent's turn failed.") }
                let marked = conflictFiles.filter { Self.hasMarkers(r.worktreePath + "/" + $0) }
                if !marked.isEmpty { return stop(id, "Conflict markers left in \(marked.joined(separator: ", ")).") }
                let replies = FixRoundText.replies(in: manager.lastAgentReply(id) ?? "", items: items)
                if !replies.isEmpty { manager.updateFixes(id) { p in p.replies = (p.replies ?? []) + replies } }
            }
            guard let rec = record(id), rec.pr?.status?.state == .open || rec.pr?.status == nil else { return }
            let f = Finisher(manager: manager, mainWorktree: mainWorktree)
            let pending = try await f.pendingPaths(rec)
            var ahead = false
            if let tip = rec.tipCommit {
                let count = (try? await git.run(["rev-list", "--count", "\(tip)..HEAD"]))?.trimmingCharacters(in: .whitespacesAndNewlines)
                ahead = count != nil && count != "0"
            }
            if pending.isEmpty && !ahead {
                manager.updateFixes(id) { p in p.round?.phase = .nothingToPush }
                let n = record(id)?.pr?.replies?.count ?? 0
                if n > 0 { needsYou(id, "\(n) drafted repl\(n == 1 ? "y" : "ies") to send") }
                return
            }
            let summary = FixRoundText.summary(items)
            if automatic { manager.updateFixes(id) { p in p.autoRounds = (p.autoRounds ?? 0) + 1 } }
            guard rec.pr?.mode == .auto else {
                manager.updateFixes(id) { p in p.round?.phase = .ready }
                onNotice?(id, .fixesReady(summary))
                return
            }
            do {
                try await f.commitPending(id, message: FixRoundText.commitMessage(items))
                _ = try await f.run(id, .pushToOpenRequest, removeWorktree: false)
            } catch {
                manager.updateFixes(id) { p in p.round?.phase = .ready }
                return needsYou(id, error.localizedDescription)
            }
            let sha = record(id)?.tipCommit ?? ""
            manager.updateFixes(id) { p in
                p.round?.phase = .pushed; p.round?.pushedSHA = sha
                p.lastAutoFailures = items.filter { $0.kind == .check }.map(FixInbox.signature)
            }
            onNotice?(id, .pushed(String(sha.prefix(7))))
        } catch {
            stop(id, error.localizedDescription)
        }
    }

    private func stop(_ id: UUID, _ reason: String) {
        manager.updateFixes(id) { p in p.round?.phase = .stopped }
        needsYou(id, reason)
    }

    private func needsYou(_ id: UUID, _ reason: String) {
        manager.updateFixes(id) { p in p.attention = reason }
        onNotice?(id, .needsYou(reason))
    }

    private func target(_ r: AgentSessionRecord) -> String {
        r.baseBranch.hasPrefix("origin/") ? String(r.baseBranch.dropFirst("origin/".count)) : r.baseBranch
    }

    nonisolated static func hasMarkers(_ path: String) -> Bool {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
        return text.split(separator: "\n").contains { $0.hasPrefix("<<<<<<< ") }
    }
}
