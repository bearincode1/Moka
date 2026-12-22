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

/// What a run's reviewer made of a round's changes.
public struct RoundReview: Equatable, Sendable {
    /// The blocking findings as text, for one more turn of the agent; nil when there is nothing to send back.
    public var findings: String?
    /// Why the round waits for the user instead of being pushed: the reviewer failed or did not read every change. Nil
    /// when it read them all, or there was nothing to review.
    public var stop: String?

    public init(findings: String? = nil, stop: String? = nil) { self.findings = findings; self.stop = stop }
}

/// What a workflow run adds to the review rounds of its anchor session. Implemented by MokaWorkflows' runner.
@MainActor public protocol FixRoundRunHooks: AnyObject {
    /// Whether `anchor` is the anchor session of a run in review.
    func isRunInReview(anchor: UUID) -> Bool
    /// The session a round of `anchor`'s run would go to now; nil when it needs a new one.
    func roundSession(anchor: UUID) -> UUID?
    /// Before round `number`: makes the run's worktree writable and returns the session the round goes to (starting a
    /// seeded one when needed). Throws with the reason the round cannot run.
    func prepareRound(anchor: UUID, number: Int) async throws -> UUID
    /// The run's reviewer on the round's changes since `base` (a commit or a tree). Empty when the code loop has no review.
    func reviewRound(anchor: UUID, number: Int, base: String) async -> RoundReview
    /// The run's checks: the reason the round stops, nil when all passed or there are none.
    func verifyRound(anchor: UUID, number: Int) async -> String?
    /// The round ended in `round.phase`; `reason` is the stop reason when there is one.
    func roundEnded(anchor: UUID, round: FixRound, reason: String?)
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
    /// The workflow runs' hooks (the app's runner), asked for a run's anchor session only.
    public var runs: (@MainActor () -> FixRoundRunHooks?)?
    /// Rounds run in the background so polling of other requests goes on; one per session.
    private var running: [UUID: Task<Void, Never>] = [:]
    /// The backend of the last poll: a Full auto round reads the request's live state with it before pushing.
    private var backend: ReviewBackend?

    public init(manager: SessionManager, mainWorktree: String, now: @escaping () -> Date = Date.init) {
        self.manager = manager; self.mainWorktree = mainWorktree; self.now = now
    }

    /// Test hook: waits for the rounds started so far.
    func idle() async {
        while let t = running.values.first { await t.value }
    }

    private func record(_ id: UUID) -> AgentSessionRecord? { manager.sessions.first { $0.id == id } }

    /// Sessions that get rounds: plain sessions with an open request of their own, and the anchor of a workflow run
    /// in review (when the runs' hooks are installed); worktree still there.
    private func eligible(_ r: AgentSessionRecord) -> Bool {
        guard let pr = r.pr, pr.watching, pr.specDraft != true else { return false }
        if r.origin == .workflow, hooks(r.id) == nil { return false }
        return !r.worktreeRemoved && !manager.isInPlace(r)
    }

    /// The run hooks for `id` when it is a workflow run's anchor in review; nil for a plain session.
    private func hooks(_ id: UUID) -> FixRoundRunHooks? {
        guard record(id)?.origin == .workflow, let h = runs?(), h.isRunInReview(anchor: id) else { return nil }
        return h
    }

    /// Whether the user has a turn running or queued in `id`.
    private func busy(_ id: UUID) -> Bool {
        (record(id)?.status.isActive ?? false) || manager.queuedCount(id) > 0
    }

    // MARK: Polls

    public func polled(_ id: UUID, status: PullRequestStatus, backend: ReviewBackend) async {
        guard status.state == .open, let r = record(id), eligible(r), let pr = r.pr else { return }
        self.backend = backend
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
            let reason = "Someone else pushed to \(r.branch) while fixes wait. Push Fixes merges their commits in first."
            if pr.attention != reason { needsYou(id, reason) }
            return
        }
        guard pr.mode != .manual, running[id] == nil else { return }
        guard pr.round?.phase != .running, pr.round?.phase != .ready, pr.attention == nil else { return }
        guard !busy(id) else { return }
        // A run's round goes to its coder: not while the user has a turn there.
        if let session = hooks(id)?.roundSession(anchor: id), busy(session) { return }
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

    /// Commits the waiting (or stopped) round's fixes, and whatever else the worktree holds, and pushes them.
    public func pushFixes(_ id: UUID) async throws {
        guard let r = record(id), running[id] == nil, let round = r.pr?.round, round.phase == .ready || round.phase == .stopped else {
            throw SessionManagerError.failed("There are no review fixes waiting to be pushed.")
        }
        let marked = await leftoverConflicts(r)
        if !marked.isEmpty {
            throw SessionManagerError.failed("Conflict markers left in \(marked.joined(separator: ", ")). Nothing was pushed.")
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

    /// Drops a drafted reply; once none is left, a "replies to send" stop reason goes too.
    public func skipReply(_ id: UUID, commentID: String) {
        manager.updateFixes(id) { p in
            p.replies = p.replies?.filter { $0.comment.id != commentID }
            if p.replies?.isEmpty != false, p.attention?.hasSuffix(Self.repliesSuffix) == true { p.attention = nil }
        }
    }

    private static let repliesSuffix = " to send"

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
            self?.ended(id)
            self?.running[id] = nil
        }
    }

    /// Tells a run's hooks how its round ended.
    private func ended(_ id: UUID) {
        guard let h = hooks(id), let pr = record(id)?.pr, let round = pr.round else { return }
        h.roundEnded(anchor: id, round: round, reason: round.phase == .stopped ? pr.attention : nil)
    }

    /// Sends `prompt` to `agent` and waits for its turn. Returns the turn's agent text, or the reason the round stops.
    private func agentTurn(_ agent: UUID, _ prompt: String, worktree r: AgentSessionRecord) async -> (text: String, stop: String?) {
        let stops = manager.stops[agent] ?? 0
        let from = manager.transcript(agent).items.count
        let ended = manager.turnsEnded[agent] ?? 0
        await manager.send(agent, prompt: prompt, attachments: [])
        let end = await manager.awaitTurnEnd(agent, since: ended)
        if (manager.stops[agent] ?? 0) != stops { return ("", "You stopped the agent.") }
        if end == nil || end == .failed { return ("", "The agent's turn failed.") }
        let marked = await leftoverConflicts(r)
        if !marked.isEmpty { return ("", "Conflict markers left in \(marked.joined(separator: ", ")).") }
        return (manager.agentReplies(agent, from: from).joined(separator: "\n"), nil)
    }

    private func keepReplies(_ id: UUID, _ text: String, _ items: [FixItem]) {
        let replies = FixRoundText.replies(in: text, items: items)
        if !replies.isEmpty { manager.updateFixes(id) { p in p.replies = (p.replies ?? []) + replies } }
    }

    private func run(_ id: UUID, number: Int, items: [FixItem], automatic: Bool, status: PullRequestStatus?) async {
        guard let r = record(id) else { return }
        let runHooks = hooks(id)
        let git = GitOperations(root: r.worktreePath)
        let base = target(r)
        do {
            _ = try await git.run(["fetch", "origin"])
            if let tip = r.tipCommit, let head = status?.headSHA, !head.isEmpty, head != tip {
                do { _ = try await git.run(["merge", "--ff-only", head]) }
                catch { return stop(id, "Someone else pushed to \(r.branch) and it can't be fast-forwarded here.") }
                manager.recordTip(id, head)
            }
            let roundBase = record(id)?.tipCommit ?? "HEAD"
            // A merge an earlier round (or a quit) left unfinished: its files go to the agent with this round.
            var conflictFiles = await leftoverConflicts(r)
            if items.contains(where: { $0.kind == .conflict }) {
                do { _ = try await git.run(["merge", "--no-edit", "origin/\(base)"]) }
                catch {
                    let unmerged = try await git.run(["diff", "--name-only", "--diff-filter=U"])
                        .split(separator: "\n").map(String.init)
                    conflictFiles = Array(Set(conflictFiles + unmerged)).sorted()
                    if conflictFiles.isEmpty { return stop(id, "Merging origin/\(base) failed: \(error.localizedDescription)") }
                }
            }
            let needsAgent = items.contains { $0.kind != .conflict } || !conflictFiles.isEmpty
            // A run's round goes to its coder session; commit and push stay on the anchor, which owns the worktree.
            var agent = id
            if let h = runHooks {
                do { agent = try await h.prepareRound(anchor: id, number: number) }
                catch { return stop(id, error.localizedDescription) }
            }
            if needsAgent {
                let turn = await agentTurn(agent, FixRoundText.message(number: number, items: items, base: base,
                                                                       conflictFiles: conflictFiles), worktree: r)
                if let reason = turn.stop { return stop(id, reason) }
                keepReplies(id, turn.text, items)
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
                if n > 0 { needsYou(id, "\(n) drafted repl\(n == 1 ? "y" : "ies")" + Self.repliesSuffix) }
                return
            }
            if let h = runHooks {
                // The run's reviewer on what the agent changed, then one more turn for its blocking findings.
                var review = RoundReview()
                if needsAgent {
                    review = await h.reviewRound(anchor: id, number: number, base: await reviewBase(git, tip: roundBase, target: "origin/\(base)"))
                }
                if let findings = review.findings {
                    let turn = await agentTurn(agent, FixRoundText.findings(number: number, findings: findings), worktree: r)
                    if let reason = turn.stop { return stop(id, reason) }
                    keepReplies(id, turn.text, items)
                }
                if let reason = await h.verifyRound(anchor: id, number: number) { return stop(id, reason) }
                if let reason = review.stop { return stop(id, reason) }
            }
            let summary = FixRoundText.summary(items)
            if automatic { manager.updateFixes(id) { p in p.autoRounds = (p.autoRounds ?? 0) + 1 } }
            guard rec.pr?.mode == .auto else {
                manager.updateFixes(id) { p in p.round?.phase = .ready }
                onNotice?(id, .fixesReady(summary))
                return
            }
            // The last poll may be minutes old: a request merged or closed since then gets nothing pushed.
            let request = rec.pr?.number ?? 0
            guard let b = backend, let live = try? await b.status(number: request) else {
                manager.updateFixes(id) { p in p.round?.phase = .ready }
                return needsYou(id, "Couldn't check #\(request) before pushing the fixes.")
            }
            guard live.state == .open else {
                return stop(id, "#\(request) was \(live.state == .merged ? "merged" : "closed") before the fixes were pushed.")
            }
            var auto = f
            auto.automatic = true
            do {
                try await auto.commitPending(id, message: FixRoundText.commitMessage(items))
                _ = try await auto.run(id, .pushToOpenRequest, removeWorktree: false)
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

    /// What a round's changes are compared with for its review: the branch as it was pushed or, when the round merged the
    /// target in, that merge as git makes it. The target's own changes were reviewed there; what is left is the agent's
    /// work, how it resolved the conflicts included.
    private func reviewBase(_ git: GitOperations, tip: String, target: String) async -> String {
        func read(_ args: [String]) async -> String? {
            (try? await git.run(args))?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var merged = await read(["rev-parse", "-q", "--verify", "MERGE_HEAD"])
        if merged == nil { merged = await read(["merge-base", "HEAD", target]) }
        guard let merged, !merged.isEmpty else { return tip }
        let known = try? await Shell.run("git", ["merge-base", "--is-ancestor", merged, tip], cwd: git.root)
        guard known?.exitCode == 1 else { return tip }   // 0: the target brought nothing new
        // 1 is a merge with conflicts: its tree holds them marked, so their resolution shows as the agent's work.
        guard let merge = try? await Shell.run("git", ["merge-tree", "--write-tree", tip, merged], cwd: git.root),
              merge.exitCode <= 1, let tree = merge.stdout.split(separator: "\n").first, tree.allSatisfy(\.isHexDigit) else { return tip }
        return String(tree)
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

    /// The files with conflict markers while a merge is unfinished in the session's worktree (none without one: a
    /// changed file may hold marker-like lines on purpose).
    private func leftoverConflicts(_ r: AgentSessionRecord) async -> [String] {
        let git = GitOperations(root: r.worktreePath)
        guard (try? await git.run(["rev-parse", "-q", "--verify", "MERGE_HEAD"])) != nil else { return [] }
        let changed = ((try? await git.run(["diff", "--name-only", "HEAD"])) ?? "").split(separator: "\n").map(String.init)
        return Array(Set(changed)).sorted().filter { Self.hasMarkers(r.worktreePath + "/" + $0) }
    }

    nonisolated static func hasMarkers(_ path: String) -> Bool {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
        return text.split(separator: "\n").contains { $0.hasPrefix("<<<<<<< ") }
    }
}
