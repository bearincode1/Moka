import CryptoKit
import Foundation
import MokaAgents
import MokaCodeReview
import MokaCore
import os

public enum RunnerError: Error, LocalizedError, Equatable {
    /// A node failed; its execution is already marked failed.
    case nodeFailed(nodeID: String, message: String)
    /// A repeat with `onMaxIterations: abort` reached its cap; the message says which and after how many passes.
    case capReached(String)

    public var errorDescription: String? {
        switch self {
        case .nodeFailed(let id, let message): return "\(id): \(message)"
        case .capReached(let message): return message
        }
    }
}

/// Ends a walker without failing anything: a node left the run waiting for the user (a repeat at its cap, an approval
/// gate), its state already saved. Containers pass it through untouched, a parallel once its other branches settle;
/// `drive` ends the walk without changing the run's status. The user's answer starts a new walker.
enum WalkStop: Error {
    case awaitingUser(NeedsUserReason)
}

/// What deleting a run leaves to the app: the sessions the run's steps worked in, to delete
/// from Agents, and its anchor, whose deletion removes the worktree and branch when `removeWorktree`. A run deleted
/// without its worktree keeps its anchor, which then belongs to no run: the Agents tab finishes or deletes it.
public struct WorkflowRunDeletion: Equatable, Sendable {
    public var anchor: UUID?
    public var sessions: [UUID]
    public var removeWorktree: Bool

    public init(anchor: UUID?, sessions: [UUID], removeWorktree: Bool) {
        self.anchor = anchor; self.sessions = sessions; self.removeWorktree = removeWorktree
    }
}

/// Identifies an observer added with `WorkflowRunner.addObserver`.
public final class ObserverToken {
    init() {}
}

/// An execution of one run, for launch tokens and turn waiters.
struct ExecutionRef: Hashable {
    let run: UUID
    let key: String
}

/// A run's walker task. `generation` tells it apart from a walker that later replaced it.
struct Walker {
    let generation: UUID
    let task: Task<Void, Never>
}

extension RunStatus {
    /// Running, or waiting for the user while its walker runs.
    var isActive: Bool {
        switch self {
        case .running, .needsUser: return true
        default: return false
        }
    }
}

/// Runs workflow recipes: walks each run's node tree in the background and talks to agents, git, the review engine
/// and commands only through the host protocols. Every transition is saved before dependent work starts.
@MainActor
public final class WorkflowRunner {
    public private(set) var runs: [WorkflowRun]

    let store: WorkflowStore
    let sessions: WorkflowSessionHost
    let reviewer: WorkflowReviewer
    let git: WorkflowGit
    let commands: WorkflowCommandRunner
    let roles: (String) -> WorkflowRole?
    let now: () -> Date
    let log = Logger(subsystem: "Moka", category: "WorkflowRunner")
    /// The project's review level, for review nodes that set none (Settings › Code Review).
    public var reviewLevel: () -> ReviewLevel = { .balanced }
    /// The project values a run captures at launch (`{{project.<key>}}`): the project's test command.
    public var projectValues: () -> [String: String] = { [:] }
    /// Opens the draft PR of a run launched with `specReviewInPR`. Without one, its gates wait locally with a warning.
    public var specPublisher: WorkflowSpecPublisher?

    private var observers: [ObjectIdentifier: (UUID) -> Void] = [:]
    /// The walker of each run that is executing (or waiting at a pause).
    var walkers: [UUID: Walker] = [:]
    /// Runs asked to pause: every branch of the walker holds at its next node boundary until `resume` (or the walker
    /// is let go of).
    var pauseRequests: Set<UUID> = []
    /// The walker's branches held at a node boundary, by run and by waiter; released by `resume`, or one by one when a
    /// held branch's task is cancelled.
    var pauseGates: [UUID: [UUID: CheckedContinuation<Void, Never>]] = [:]
    /// The current launch per execution. A session start or callback for an older launch is ignored.
    var launches: [ExecutionRef: UUID] = [:]
    /// The turn each session's step is waiting for, by session id.
    var waiters: [UUID: TurnWaiter] = [:]
    /// Whether each run's worktree is writable, as last set; nil (no entry) when unknown, as after a relaunch or a
    /// failed change.
    var worktreeWritable: [UUID: Bool] = [:]
    /// The permission changes waiting for their turn, by run. A run has an entry while one is under way.
    var permissionQueues: [UUID: [CheckedContinuation<Void, Never>]] = [:]

    public init(store: WorkflowStore, sessions: WorkflowSessionHost, reviewer: WorkflowReviewer, git: WorkflowGit,
                commands: WorkflowCommandRunner, roles: @escaping (String) -> WorkflowRole?,
                now: @escaping () -> Date = Date.init) {
        self.store = store
        self.sessions = sessions
        self.reviewer = reviewer
        self.git = git
        self.commands = commands
        self.roles = roles
        self.now = now
        self.runs = store.loadAll()
        sessions.onSessionChange { [weak self] id in
            MainActor.assumeIsolated { self?.sessionChanged(id) }
        }
        // A run that was not active and is marked protected was left with an unwritable worktree (a restore that
        // failed). An active one, or one with an interrupted execution (suspended: its read-only session may still be
        // working), is resumed by the user, and its walker sets the worktree as its next node needs.
        let idle = runs
            .filter { run in
                run.worktreeProtected == true && !run.status.isActive
                    && !run.executions.values.contains { $0.state == .interrupted }
            }
            .compactMap { run in run.worktree.map { (run.id, $0) } }
        // Whatever was running when the app quit is interrupted; the user resumes it.
        for run in runs { interrupt(run.id) }
        for (id, worktree) in idle where FileManager.default.fileExists(atPath: worktree) {
            Task { await self.restoreWritable(id, worktree: worktree) }
        }
    }

    // MARK: - Public API

    public func addObserver(_ f: @escaping (UUID) -> Void) -> ObserverToken {
        let token = ObserverToken()
        observers[ObjectIdentifier(token)] = f
        return token
    }

    public func removeObserver(_ t: ObserverToken) { observers[ObjectIdentifier(t)] = nil }

    /// Creates the run's worktree and branch from HEAD, and the run's folder (`{{run.dir}}`) in it while it is still
    /// writable, saves the run with the roles its recipe uses as they are now, and starts walking it in the background.
    public func launch(_ r: LaunchRequest) async throws -> UUID {
        let base = try await git.headCommit()
        let workspace = try await sessions.createWorkspace(title: r.title, baseCommit: base, taskOrigin: r.taskOrigin)
        let t = now()
        var snapshot: [String: WorkflowRole] = [:]
        for node in r.recipe.allNodes {
            if let id = LaunchPlanner.roleID(node), snapshot[id] == nil, let role = roles(id) { snapshot[id] = role }
        }
        var run = WorkflowRun(
            title: r.title, slug: uniqueSlug(StepText.slug(r.title)), recipe: r.recipe, recipeText: r.recipeText,
            recipeScope: r.scope, inputs: r.inputs, agents: r.agents, baseCommit: base, branch: workspace.branch,
            worktree: workspace.worktree, anchorSession: workspace.anchorSession, taskOrigin: r.taskOrigin,
            createdAt: t, updatedAt: t, status: .running, roles: snapshot, worktreeProtected: false)
        if r.specReviewInPR { run.specReviewInPR = true }
        run.fixMode = r.fixMode
        run.project = projectValues()
        let runDir = URL(fileURLWithPath: workspace.worktree).appendingPathComponent(Self.runDir(run.slug))
        do { try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true) } catch {
            log.error("Could not create the run's folder: \(error.localizedDescription)")
        }
        worktreeWritable[run.id] = true // a new worktree is writable
        runs.insert(run, at: 0)
        persist(run)
        notify(run.id)
        startWalker(run.id)
        return run.id
    }

    public func run(_ id: UUID) -> WorkflowRun? { runs.first { $0.id == id } }

    /// The role `id` as the run launched with it. A run saved before roles were snapshotted reads the library's.
    func role(_ id: String, of run: WorkflowRun) -> WorkflowRole? {
        guard let snapshot = run.roles else { return roles(id) }
        return snapshot[id]
    }

    /// Whether the run's walker is live (walking, or held at a pause). While it is, the user's answers wait (a node in
    /// a parallel branch waits for its siblings); observers are notified when it ends.
    public func isWalking(_ id: UUID) -> Bool { walkers[id] != nil }

    /// The captured output of an execution.
    public func output(_ id: UUID, key: String) -> String? { store.output(run: id, key: key) }

    /// What a step that ran as a command printed, as the command runner kept it (its digest is the output).
    public func fullOutput(_ id: UUID, key: String) -> String? { store.fullOutput(run: id, key: key) }

    /// The prompt an execution's session was started with.
    public func prompt(_ id: UUID, key: String) -> String? { store.prompt(run: id, key: key) }

    /// The project-instructions block the execution's session got before its first prompt.
    public func instructions(_ id: UUID, key: String) -> InjectedInstructions? {
        run(id)?.executions[key]?.sessionID.flatMap { sessions.instructions($0) }
    }

    /// What decides a step's file-specific steering rules: the run's changed files, then the step's artifact paths
    /// (`artifacts` when given, else those the run recorded for the step's artifact names).
    func contextPaths(_ run: WorkflowRun, step: StepNode, artifacts: [String]? = nil) async -> [String] {
        var paths: [String] = []
        if let worktree = run.worktree {
            paths = await git.changedFiles(base: run.baseCommit, worktree: worktree).flatMap { [$0.path] + [$0.oldPath].compactMap { $0 } }
        }
        let declared = artifacts ?? step.artifacts.keys.sorted().compactMap { run.artifacts[$0] }
        for p in declared where !paths.contains(p) { paths.append(p) }
        return paths
    }

    // MARK: - Controls

    /// Pauses an active run at its walker's next node boundary; a running step finishes its turn first.
    public func pause(_ id: UUID) {
        guard let run = run(id), run.status.isActive, walkers[id] != nil else { return }
        pauseRequests.insert(id)
    }

    /// Continues a paused, stopped or failed run. With a live walker it withdraws the pause request and releases every
    /// branch held at a node boundary; otherwise a new walker walks from the root, passing over finished nodes and
    /// restarting interrupted, failed and cancelled ones.
    public func resume(_ id: UUID) {
        guard let run = run(id) else { return }
        if walkers[id] != nil {
            pauseRequests.remove(id)
            let gates = pauseGates.removeValue(forKey: id) ?? [:]
            if case .paused = run.status {
                update(id, event: ("▶ Resumed", "info")) { r in
                    r.status = r.executions.values.contains { $0.state == .needsUser && $0.needs == .sessionWaiting }
                        ? .needsUser(.sessionWaiting) : .running
                }
            }
            for gate in gates.values { gate.resume() }
            return
        }
        guard canRestart(run) else { return }
        update(id, event: ("▶ Resumed", "info")) { $0.status = .running }
        startWalker(id)
    }

    /// Cancels the run's walker and its running sessions; running executions become cancelled, the run stopped, and
    /// its worktree writable again.
    public func stop(_ id: UUID) {
        guard halt(id), let worktree = run(id)?.worktree else { return }
        Task { await restoreWritable(id, worktree: worktree) }
    }

    /// `stop` without restoring write permission. Returns whether the run was stopped.
    private func halt(_ id: UUID) -> Bool {
        guard let run = run(id) else { return false }
        switch run.status {
        case .running, .needsUser, .paused: break
        default: return false
        }
        cancelWalker(id)
        for e in run.executions.values where Self.busy.contains(e.state) {
            if let sid = e.sessionID { sessions.cancel(sid) }
        }
        let t = now()
        update(id, event: ("■ Stopped", "warn")) { r in
            Self.settleBusyExecutions(&r, as: .cancelled, at: t)
            r.status = .stopped
        }
        return true
    }

    /// Resets a failed, cancelled or interrupted execution, and its enclosing containers, to pending and resumes.
    ///
    /// A step whose agent had begun the work goes on in its session the first time (`SessionRetry`); otherwise it starts
    /// afresh, with the answers the user gave to its questions. A repeat that failed at its cap gets one more pass.
    public func retry(_ id: UUID, key: String) {
        let retryable: Set<NodeState> = [.failed, .cancelled, .interrupted]
        guard let run = run(id), canRestart(run), let state = run.executions[key]?.state, retryable.contains(state)
        else { return }
        launches[ExecutionRef(run: id, key: key)] = nil
        let parts = key.split(separator: "/")
        let ancestors = parts.indices.dropFirst().map { parts[..<$0].joined(separator: "/") }
        let nodeID = run.executions[key]?.nodeID ?? ""
        let goesOn = run.executions[key].flatMap { e -> UUID? in
            guard e.state == .failed, e.sessionRetry != .sent, case .step? = run.recipe.node(nodeID), let sid = e.sessionID,
                  sessions.status(sid) != nil, sessions.hasWork(sid) else { return nil }
            return sid
        }
        // Nothing in its last pass is left to run again: the repeat itself failed, at its cap.
        let pass = run.executions[key]?.pass
        let atCap = pass.map { n in
            !run.executions.values.contains { $0.key.hasPrefix("\(key)[\(n)]/") && retryable.contains($0.state) }
        } ?? false
        update(id, event: ("↻ Retrying \(key)", "info")) { r in
            for k in ancestors where r.executions[k].map({ retryable.contains($0.state) }) == true {
                r.executions[k]?.state = .pending
                r.executions[k]?.endedAt = nil
            }
            guard var e = r.executions[key] else { return }
            e.state = .pending
            e.needs = nil
            e.error = nil
            e.sessionID = goesOn
            e.sessionRetry = goesOn == nil ? nil : .pending
            if goesOn != nil { e.error = run.executions[key]?.error } // told to the agent, then cleared
            e.launchedAt = nil
            e.startedAt = nil
            e.endedAt = nil
            e.verdict = nil
            e.hasOutput = false
            if goesOn == nil { e.answersSent = false } // a new session gets the answers again
            e.replyBaseline = nil
            if atCap, let pass {
                e.extraPasses += 1
                e.pass = pass + 1
                e.changedNothing = nil
            }
            e.continuedByUser = false // the re-run's output is the run's again
            r.executions[key] = e
        }
        resume(id)
    }

    /// At a repeat's cap: allows one more pass and runs it.
    public func runAnotherPass(_ id: UUID, key: String) {
        guard let e = atCap(id, key: key) else { return }
        update(id, event: ("↻ \(e.nodeID) another pass", "info")) { r in
            r.executions[key]?.extraPasses += 1
            r.executions[key]?.pass = (e.pass ?? 0) + 1
            r.executions[key]?.changedNothing = nil
            r.executions[key]?.state = .running
            r.executions[key]?.needs = nil
            r.status = .running
        }
        startWalker(id)
    }

    /// At a repeat's cap: ends the repeat as it is and goes on with the run.
    public func continueAnyway(_ id: UUID, key: String) {
        guard let e = atCap(id, key: key) else { return }
        let t = now()
        update(id, event: ("└ \(e.nodeID) continued at cap", "ok")) { r in
            Self.markRepeatDone(&r, key: key, nodeID: e.nodeID, verdict: e.verdict, at: t)
            r.executions[key]?.continuedByUser = true
            r.status = .running
        }
        startWalker(id)
    }

    /// Whether the user can choose at the repeat's cap now (`runAnotherPass`, `continueAnyway`): it waits at its cap
    /// and the run's walker has ended. A repeat in a parallel branch waits for its sibling branches to settle first.
    public func canChooseAtCap(_ id: UUID, key: String) -> Bool { atCap(id, key: key) != nil }

    /// The execution, when it is a repeat waiting at its cap and the run's walker has ended. In a parallel branch the
    /// walker lives on while sibling branches run (the run reads running); the choice is taken once they settle.
    private func atCap(_ id: UUID, key: String) -> NodeExecution? {
        guard walkers[id] == nil, let e = run(id)?.executions[key], e.state == .needsUser, e.needs == .loopCap
        else { return nil }
        return e
    }

    /// At a waiting approval gate (see `canAnswerGate`): records the SHA-256 of each artifact's current file with its
    /// current revision, marks the gate done and goes on. A missing artifact file blocks the approval (the gate keeps
    /// waiting). Returns whether the gate was approved.
    @discardableResult
    public func approve(_ id: UUID, key: String) -> Bool {
        guard let node = waitingGate(id, key: key), let run = run(id) else { return false }
        let t = now()
        var records: [ApprovalRecord] = []
        for name in node.artifacts {
            guard let data = Self.artifactURL(run, name).flatMap({ FileManager.default.contents(atPath: $0.path) }) else {
                update(id, event: ("\(node.id) not approved · \(name) is missing", "warn")) { _ in }
                return false
            }
            records.append(ApprovalRecord(artifact: name, sha256: Self.sha256(data), revision: run.revisions[name] ?? 0,
                                          approvedAt: t))
        }
        update(id, event: ("✓ \(node.id) approved", "ok")) { r in
            r.approvals += records
            r.executions[key]?.draftComments = nil // approved as is: the drafts are discarded
            r.executions[key]?.state = .done
            r.executions[key]?.needs = nil
            r.executions[key]?.endedAt = t
            r.latest[node.id] = key
            r.status = .running
        }
        startWalker(id)
        return true
    }

    /// At a waiting approval gate (see `canAnswerGate`): saves the feedback on the gate and continues the run, whose
    /// walker has the revise step make the changes and then asks again. Empty feedback does nothing. Returns whether
    /// the request was taken.
    @discardableResult
    public func requestChanges(_ id: UUID, key: String, feedback: String) -> Bool {
        let feedback = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !feedback.isEmpty, let node = waitingGate(id, key: key) else { return false }
        update(id, event: ("↻ \(node.id) changes requested", "info")) { r in
            r.executions[key]?.pendingFeedback = feedback
            if r.executions[key]?.specPR != nil { r.executions[key]?.specAnsweredAt = now() }
            r.executions[key]?.draftComments = nil // sent with the feedback
            r.executions[key]?.asked = false // the revision will be new
            r.executions[key]?.state = .running
            r.executions[key]?.needs = nil
            r.status = .running
        }
        startWalker(id)
        return true
    }

    /// Whether the user can answer the approval gate now: it waits for the user and the run's walker has ended. A gate
    /// in a parallel branch waits for its sibling branches to settle first.
    public func canAnswerGate(_ id: UUID, key: String) -> Bool { waitingGate(id, key: key) != nil }

    /// The approval gate whose execution this is, when it waits for the user and the run's walker has ended (in a
    /// parallel branch the user answers once the other branches settle).
    /// Saves the passage comments the user is drafting at a waiting approval gate; ignored anywhere else.
    public func setDraftComments(_ id: UUID, key: String, _ comments: [GateComment]) {
        guard waitingGate(id, key: key) != nil, run(id)?.executions[key]?.draftComments ?? [] != comments else { return }
        update(id) { r in r.executions[key]?.draftComments = comments.isEmpty ? nil : comments }
    }

    /// The approval gate of the run anchored by session `anchor` that waits for the user (and can be answered) with its
    /// spec in a draft pull/merge request; nil when there is none.
    public func waitingSpecGate(anchor: UUID) -> SpecGate? {
        guard let run = runs.first(where: { $0.anchorSession == anchor }) else { return nil }
        for (key, e) in run.executions.sorted(by: { $0.key < $1.key }) {
            guard let url = e.specPR, let node = waitingGate(run.id, key: key) else { continue }
            return SpecGate(runID: run.id, key: key, url: url, seen: Set(e.specSeenReviews ?? []),
                            since: e.specRoundStart ?? .distantPast, artifacts: node.artifacts)
        }
        return nil
    }

    private func waitingGate(_ id: UUID, key: String) -> ApprovalNode? {
        guard walkers[id] == nil, let run = run(id), let e = run.executions[key], e.state == .needsUser,
              e.needs == .approval, case .approval(let node)? = run.recipe.node(e.nodeID) else { return nil }
        return node
    }

    /// At a step waiting for answers to its questions (see `canAnswerQuestions`): stores each answer on its question
    /// (`.guess`, empty or missing: the step is sent the question's guess; `.askBack`: a question for the step) and
    /// whether the step may ask another round (`followUps`), then continues the run, whose walker sends the answers to
    /// the step's session. Returns whether the answers were taken.
    @discardableResult
    public func answerQuestions(_ id: UUID, key: String, answers: [QuestionAnswer], followUps: Bool = true) -> Bool {
        guard let e = waitingQuestions(id, key: key) else { return false }
        update(id, event: ("✎ \(e.nodeID) questions answered", "info")) { r in
            for i in r.executions[key]?.questions?.indices ?? 0..<0 {
                var answer: String?, askedBack = false
                switch answers.indices.contains(i) ? answers[i] : .guess {
                case .guess: answer = nil
                case .text(let t): answer = t
                case .askBack(let t): answer = t; askedBack = true
                }
                answer = answer?.trimmingCharacters(in: .whitespacesAndNewlines)
                if answer?.isEmpty != false { answer = nil; askedBack = false }
                r.executions[key]?.questions?[i].answer = answer
                r.executions[key]?.questions?[i].askedBack = askedBack
            }
            r.executions[key]?.followUps = followUps
            r.executions[key]?.answered = true
            r.executions[key]?.state = .running
            r.executions[key]?.needs = nil
            r.status = .running
        }
        startWalker(id)
        return true
    }

    /// `answerQuestions` with plain answers: nil or empty for the guess.
    @discardableResult
    public func answerQuestions(_ id: UUID, key: String, answers: [String?]) -> Bool {
        answerQuestions(id, key: key, answers: answers.map { $0.map(QuestionAnswer.text) ?? .guess })
    }

    /// The rounds of questions a step may still ask after the current one's answers.
    static func questionRoundsLeft(_ e: NodeExecution) -> Int {
        e.followUps ? max(0, StepText.maxQuestionRounds - e.questionRounds.count - 1) : 0
    }

    /// Whether the user can answer the step's questions now: it waits for answers and the run's walker has ended. A
    /// step in a parallel branch waits for its sibling branches to settle first.
    public func canAnswerQuestions(_ id: UUID, key: String) -> Bool { waitingQuestions(id, key: key) != nil }

    private func waitingQuestions(_ id: UUID, key: String) -> NodeExecution? {
        guard walkers[id] == nil, let e = run(id)?.executions[key], e.state == .needsUser, e.needs == .questions,
              e.questions != nil, !e.answered else { return nil }
        return e
    }

    /// At a review that waits for the user (see `canResolveReview`): goes on without reviewing (again). A review with
    /// nothing to review ends with no verdict; an incomplete one ends approved, on the user's word. Returns whether it
    /// was taken.
    @discardableResult
    public func skip(_ id: UUID, key: String) -> Bool {
        guard let e = waitingReview(id, key: key) else { return false }
        let t = now()
        let approved = e.needs == .reviewIncomplete
        let event = approved ? "└ \(e.nodeID) approved by you without a complete review" : "└ \(e.nodeID) skipped"
        update(id, event: (event, approved ? "warn" : "ok")) { r in
            r.executions[key]?.state = .done
            r.executions[key]?.needs = nil
            r.executions[key]?.error = nil
            r.executions[key]?.verdict = approved ? .approved : nil
            if !approved { r.executions[key]?.hasOutput = false }
            r.executions[key]?.endedAt = t
            r.latest[e.nodeID] = key
            r.status = .running
        }
        startWalker(id)
        return true
    }

    /// At a review that waits for the user (see `canResolveReview`), once they had the coder change the work in its
    /// session: runs the review again. Returns whether it was taken.
    @discardableResult
    public func reviewAgain(_ id: UUID, key: String) -> Bool {
        guard let e = waitingReview(id, key: key) else { return false }
        update(id, event: ("↻ \(e.nodeID) reviewing again", "info")) { r in
            r.executions[key]?.state = .pending
            r.executions[key]?.needs = nil
            r.executions[key]?.error = nil
            r.executions[key]?.endedAt = nil
            r.status = .running
        }
        startWalker(id)
        return true
    }

    /// What a review asks the user: whether to go on with nothing reviewed, or with only a part.
    static let reviewChoices: Set<NeedsUserReason> = [.nothingToReview, .reviewIncomplete]

    /// Whether the user can skip or repeat the review now: it waits for that choice and the run's walker has ended. A
    /// review in a parallel branch waits for its sibling branches to settle first.
    public func canResolveReview(_ id: UUID, key: String) -> Bool { waitingReview(id, key: key) != nil }

    private func waitingReview(_ id: UUID, key: String) -> NodeExecution? {
        guard walkers[id] == nil, let e = run(id)?.executions[key], e.state == .needsUser,
              let needs = e.needs, Self.reviewChoices.contains(needs) else { return nil }
        return e
    }

    /// The review a review node stored under `key` (its execution's `reviewKey`).
    public func storedReview(_ key: String) -> StoredReview? { reviewer.storedReview(key: key) }

    /// The session of the run's latest execution, in run order, of a step whose role writes: the coder to ask when a
    /// review has nothing to review. Nil when no such step has a session.
    public func latestWriteSession(_ id: UUID) -> UUID? {
        guard let run = run(id) else { return nil }
        let order = Dictionary(run.recipe.allNodes.enumerated().map { ($1.id, $0) }) { first, _ in first }
        let writes = run.executions.values.filter { e in
            guard e.sessionID != nil, case .step(let step)? = run.recipe.node(e.nodeID) else { return false }
            return role(step.role, of: run)?.access == .write
        }
        let latest = writes.max { Self.runOrder($0.key, order).lexicographicallyPrecedes(Self.runOrder($1.key, order)) }
        return latest?.sessionID
    }

    // MARK: - Step sessions

    /// The run and the execution key whose session is `session`, as the Agents tab lists it: the live (running or
    /// waiting) execution when there is one, else the latest in run order (a `continueSession` step's passes share a
    /// session). Nil for a session no execution has, such as one started in the Agents tab or a run's anchor.
    public func runAndKey(forSession session: UUID) -> (UUID, String)? {
        for run in runs {
            let matches = run.executions.values.filter { $0.sessionID == session }
            guard !matches.isEmpty else { continue }
            if let live = matches.first(where: { Self.busy.contains($0.state) }) { return (run.id, live.key) }
            let order = Dictionary(run.recipe.allNodes.enumerated().map { ($1.id, $0) }) { first, _ in first }
            let latest = matches.max { Self.runOrder($0.key, order).lexicographicallyPrecedes(Self.runOrder($1.key, order)) }
            return latest.map { (run.id, $0.key) }
        }
        return nil
    }

    /// Whether `session` is the one a running or waiting execution's turn goes to now: the session the user steers the
    /// step through while its run is active.
    public func isLiveSession(_ session: UUID) -> Bool {
        runs.contains { run in
            run.executions.values.contains { e in
                Self.busy.contains(e.state) && e.sessionID == session
            }
        }
    }

    /// The user talked to `session` (the Agents tab's composer or review feedback, whenever unlocked). When its
    /// execution (`runAndKey`) has finished (done, failed or skipped), the output stays the run's, not the session's
    /// latest reply, and the execution is marked "continued by you" until it runs again. A message to the session of
    /// an execution that has not finished (interrupted, cancelled, or one still running) steers that step instead, as
    /// it does while the step runs: nothing is marked, and the step's reply is taken when the run resumes (the walk
    /// reconciles the session's turn). Sessions no execution has are ignored.
    public func markContinuedByUser(session: UUID) {
        guard let (id, key) = runAndKey(forSession: session),
              let e = run(id)?.executions[key], [.done, .failed, .skipped].contains(e.state), !e.continuedByUser
        else { return }
        update(id) { $0.executions[key]?.continuedByUser = true }
    }

    /// An execution key's place in the walk: per segment, the node's place in the recipe and the pass (0 outside a
    /// repeat), compared in order.
    static func runOrder(_ key: String, _ order: [String: Int]) -> [Int] {
        key.split(separator: "/").flatMap { segment -> [Int] in
            let pass = WorkflowStyle.passes(in: String(segment)).first
            let id = pass.map(\.repeatKey) ?? String(segment)
            return [order[id] ?? 0, pass?.pass ?? 0]
        }
    }

    /// Whether the artifact's file no longer matches its latest approval: its SHA-256 differs, or the file is missing.
    /// False when the artifact was never approved.
    public func artifactChangedSinceApproval(_ id: UUID, artifact: String) -> Bool {
        guard let run = run(id), let approval = run.approvals.last(where: { $0.artifact == artifact }) else { return false }
        // Finish or delete removed the worktree: there is nothing left to compare.
        guard let worktree = run.worktree, FileManager.default.fileExists(atPath: worktree) else { return false }
        guard let data = Self.artifactURL(run, artifact).flatMap({ FileManager.default.contents(atPath: $0.path) })
        else { return true }
        return Self.sha256(data) != approval.sha256.lowercased()
    }

    /// The content of an artifact's approval revision `r<revision>`.
    public func revision(_ id: UUID, artifact: String, revision: Int) -> String? {
        store.revision(run: id, artifact: artifact, revision: revision)
    }

    /// Stops the run if it is active, removes its reviews, makes its worktree writable again and deletes its record.
    /// Returns the sessions the run owned (`ownedSessions`), which the host forgets: deleting them, the anchor and the
    /// worktree and branch is up to the app.
    @discardableResult
    public func delete(_ id: UUID) async -> [UUID] {
        guard let run = run(id) else { return [] }
        _ = halt(id)
        reviewer.removeReviews(runID: id)
        if let worktree = run.worktree { await restoreWritable(id, worktree: worktree) }
        let owned = ownedSessions(self.run(id) ?? run)
        do { try store.delete(id) } catch { log.error("Could not delete run: \(error.localizedDescription)") }
        runs.removeAll { $0.id == id }
        worktreeWritable[id] = nil
        sessions.forget(owned)
        notify(id)
        return owned
    }

    /// Every session the run's steps worked in: each execution's session and each continued step's. Not the anchor.
    func ownedSessions(_ run: WorkflowRun) -> [UUID] {
        let all = Set(run.executions.values.compactMap(\.sessionID)).union(run.stepSessions.values)
            .union(run.fixSessions ?? [])
        return all.subtracting([run.anchorSession].compactMap { $0 }).sorted { $0.uuidString < $1.uuidString }
    }

    /// What the run has cost so far: its step sessions and its anchor, each counted once. Review
    /// nodes run in the review engine, which reports no cost, so they are not included. Nil when no session reports one.
    public func cost(_ id: UUID) -> WorkflowRunCost? {
        guard let run = run(id) else { return nil }
        let ids = ownedSessions(run) + [run.anchorSession].compactMap { $0 }
        let costs = ids.map { sessions.cost($0) }
        let known = costs.compactMap { $0 }
        guard !known.isEmpty else { return nil }
        // The anchor holds the worktree and usually never runs a turn: its missing cost does not make the total partial.
        let stepCosts = ownedSessions(run).map { sessions.cost($0) }
        return WorkflowRunCost(usd: known.reduce(0, +), complete: !stepCosts.contains(nil))
    }

    /// The run's tokens per step and in all; nil before any agent step or review has run.
    /// Agent steps add up their sessions (the anchor not); reviews what their agent reported.
    /// Nil until some of the run's work reports counts.
    public func usage(_ id: UUID) -> WorkflowRunUsage? {
        guard let run = run(id) else { return nil }
        var counted = Set([run.anchorSession].compactMap { $0 })
        var steps: [WorkflowStepUsage] = []
        var total = WorkflowUsage()
        for node in run.recipe.allNodes {
            let executions = run.executions.values.filter { $0.nodeID == node.id }
            var usage = WorkflowUsage()
            switch node {
            case .step:
                let all = Set(executions.compactMap(\.sessionID) + [run.stepSessions[node.id]].compactMap { $0 })
                for s in all.sorted(by: { $0.uuidString < $1.uuidString }) where counted.insert(s).inserted {
                    usage.add(sessions.tokens(s))
                }
            case .review:
                // A review counts once it reported or ended; one still under way that reported nothing yet does not.
                for e in executions where e.tokens != nil || [.done, .failed].contains(e.state) { usage.add(e.tokens) }
            default:
                continue
            }
            guard !usage.isEmpty else { continue }
            steps.append(WorkflowStepUsage(nodeID: node.id, title: node.title ?? node.id, usage: usage))
            total.add(usage)
        }
        return total.reported == 0 ? nil : WorkflowRunUsage(steps: steps, total: total)
    }

    /// Before the finish sheet opens: makes the run's worktree writable again, always asking the host, so committing,
    /// merging or removing it never meets a file the run left read-only.
    public func prepareForFinish(_ id: UUID) async {
        guard let worktree = run(id)?.worktree else { return }
        await restoreWritable(id, worktree: worktree)
    }

    /// Records the outcome of the user's Finish. A walker still running is let go of and its running executions
    /// become interrupted, and the worktree is made writable again. Ignored once the run is finished.
    public func markFinished(_ id: UUID, outcome: String) {
        guard let run = run(id) else { return }
        if case .finished = run.status { return }
        cancelWalker(id)
        let t = now()
        update(id, event: ("✓ Finished · \(outcome)", "ok")) { r in
            Self.settleBusyExecutions(&r, as: .interrupted, at: t)
            r.status = .finished(outcome)
        }
        if let worktree = run.worktree { Task { await restoreWritable(id, worktree: worktree) } }
    }

    /// Records that Finish opened the anchor's pull/merge request: the run is in review until `markFinished`. As with
    /// Finish, a walker still running is let go of and the worktree is made writable again (the review loop pushes
    /// fixes from it). Ignored once finished, and when already in review.
    public func markInReview(_ id: UUID, url: String) {
        guard let run = run(id) else { return }
        switch run.status {
        case .finished, .inReview: return
        default: break
        }
        cancelWalker(id)
        let t = now()
        update(id, event: ("◇ In review · \(url)", "info")) { r in
            Self.settleBusyExecutions(&r, as: .interrupted, at: t)
            r.status = .inReview(url)
        }
        if let worktree = run.worktree { Task { await restoreWritable(id, worktree: worktree) } }
    }

    /// For when the window closes: lets go of every walker without cancelling its sessions, marks running executions
    /// interrupted and active runs paused ("Interrupted by quit"), and saves them. Write permission stays as it is:
    /// read-only sessions may still be working.
    public func suspend() {
        for id in Array(walkers.keys) { cancelWalker(id) }
        for run in runs { interrupt(run.id) }
    }

    // MARK: - Walkers

    /// Execution states that have work in flight.
    static let busy: Set<NodeState> = [.running, .needsUser]

    /// A paused, stopped or failed run with no walker: one a new walker can continue.
    private func canRestart(_ run: WorkflowRun) -> Bool {
        switch run.status {
        case .paused, .stopped, .failed: return walkers[run.id] == nil
        default: return false
        }
    }

    /// Starts walking the run from its root.
    func startWalker(_ id: UUID) {
        let generation = UUID()
        walkers[id] = Walker(generation: generation, task: Task { await self.drive(id, generation: generation) })
    }

    /// Cancels the run's walker and lets go of everything it waits on (its pause, its session turns) and of its
    /// launch tokens, so no late session callback reaches the run.
    func cancelWalker(_ id: UUID) {
        walkers.removeValue(forKey: id)?.task.cancel()
        pauseRequests.remove(id)
        for gate in (pauseGates.removeValue(forKey: id) ?? [:]).values { gate.resume() }
        launches = launches.filter { $0.key.run != id }
        for (sid, w) in waiters where w.ref.run == id { endTurn(sid, .failure(CancellationError())) }
    }

    /// Marks busy executions interrupted and an active run paused, as when the app quit while it ran.
    private func interrupt(_ id: UUID) {
        guard let run = run(id) else { return }
        let active = run.status.isActive
        guard active || run.executions.values.contains(where: { Self.busy.contains($0.state) }) else { return }
        let t = now()
        update(id, event: active ? ("Interrupted by quit", "warn") : nil) { r in
            Self.settleBusyExecutions(&r, as: .interrupted, at: t)
            if active { r.status = .paused("Interrupted by quit") }
        }
    }

    /// Settles the busy executions whose key matches `filter` (all of them by default) as `state`.
    static func settleBusyExecutions(_ r: inout WorkflowRun, as state: NodeState, at t: Date,
                                     where filter: (String) -> Bool = { _ in true }) {
        for (key, e) in r.executions where busy.contains(e.state) && filter(key) {
            r.executions[key]?.state = state
            // A repeat at its cap stays there, a step waiting for answers and a review waiting for a choice keep
            // waiting: the next walk returns to the cap instead of running another pass, to the questions instead of
            // running the step again, to the choice instead of reviewing again.
            if ![.loopCap, .questions, .nothingToReview, .reviewIncomplete].contains(e.needs) { r.executions[key]?.needs = nil }
            r.executions[key]?.endedAt = t
        }
    }

    // MARK: - Write protection

    /// The run's folder, `{{run.dir}}`, relative to its worktree.
    static func runDir(_ slug: String) -> String { ".moka/specs/\(slug)" }

    /// The run's input values: the given ones, else each input's default. A default may use the run's values
    /// (`{{run.slug}}`, the run's name in kebab-case); one with any other reference is used as written.
    nonisolated static func inputValues(_ inputs: [String: WorkflowInput], given: [String: String],
                                        run values: [String: String]) -> [String: String] {
        let ctx = TemplateContext(inputs: [:], outputs: [:], verdicts: [:], artifacts: [:], run: values, loop: nil,
                                  previousID: nil)
        let defaults = inputs.compactMapValues { input -> String? in
            guard let d = input.defaultValue else { return nil }
            let refs = TemplateRenderer.references(in: d)
            guard !refs.isEmpty, refs.allSatisfy({ if case .run = $0 { return true } else { return false } }) else { return d }
            return (try? TemplateRenderer.render(d, ctx)) ?? d
        }
        return defaults.merging(given) { $1 }
    }

    /// Makes the run's worktree writable or unwritable for the node about to run, calling the host only when that
    /// changes the state (or the state is unknown). A step calls it with its role's access; a `review` node calls it
    /// with `false`, a `command` node and an `approval` gate with `true`. A failure leaves the state unknown and is
    /// thrown for the node to fail with its message. A walker cancelled while it waited for its turn changes nothing
    /// (a stop's restore may be queued behind it) and gets `CancellationError`.
    func ensureWritable(_ id: UUID, _ writable: Bool) async throws {
        guard let worktree = run(id)?.worktree else { return }
        try await withPermissions(id) {
            try Task.checkCancellation()
            guard worktreeWritable[id] != writable else { return }
            worktreeWritable[id] = nil
            if !writable { markProtected(id, true) } // saved first: a call that fails half-way may leave it unwritable
            try await git.setWritable(worktree, writable)
            worktreeWritable[id] = writable
            if writable { markProtected(id, false) }
        }
    }

    /// Makes the run's worktree writable again, always asking the host, unless the run was deleted meanwhile. A failure
    /// is logged, never thrown, and leaves the run marked protected.
    func restoreWritable(_ id: UUID, worktree: String) async {
        await withPermissions(id) {
            guard run(id) != nil else { return }
            worktreeWritable[id] = nil
            do {
                try await git.setWritable(worktree, true)
                worktreeWritable[id] = true
                markProtected(id, false)
            } catch {
                log.error("Could not make the worktree writable: \(error.localizedDescription)")
            }
        }
    }

    /// A run that ended (completed or failed) gives write access back, so Finish can commit, merge and remove the
    /// worktree. Asks the host only when the worktree may be unwritable: marked protected, or unknown (a run saved
    /// before the mark existed). The mark is set before any call that takes write access away, so `false` is certain.
    func restoreWritableAtEnd(_ id: UUID) async {
        guard let run = run(id), let worktree = run.worktree, run.worktreeProtected != false else { return }
        await restoreWritable(id, worktree: worktree)
    }

    /// Saves whether the run's worktree may be unwritable, when that changes.
    private func markProtected(_ id: UUID, _ protected: Bool) {
        guard let run = run(id), run.worktreeProtected != protected else { return }
        update(id) { $0.worktreeProtected = protected }
    }

    /// Runs `body` once the run's earlier permission changes have ended, so the host's calls for one run never
    /// overlap (parallel branches, a stop while a step changes them) and take effect in the order they were asked for.
    func withPermissions<T>(_ id: UUID, _ body: () async throws -> T) async rethrows -> T {
        if permissionQueues[id] != nil {
            await withCheckedContinuation { permissionQueues[id, default: []].append($0) }
        } else {
            permissionQueues[id] = []
        }
        defer {
            if let next = permissionQueues[id]?.first {
                permissionQueues[id]?.removeFirst()
                next.resume()
            } else {
                permissionQueues[id] = nil
            }
        }
        return try await body()
    }

    // MARK: - Artifacts

    /// Each artifact a step declares, in recipe order, with its path relative to the worktree: as a step rendered it
    /// when it started, else its template rendered with the run's inputs and values (and, inside a repeat, the
    /// repeat's latest pass); nil when it cannot be rendered.
    static func declaredArtifacts(_ run: WorkflowRun) -> [(name: String, path: String?)] {
        var seen: Set<String> = []
        var result: [(name: String, path: String?)] = []
        let values = ["dir": runDir(run.slug), "slug": run.slug, "branch": run.branch ?? "", "baseCommit": run.baseCommit]
        let inputs = inputValues(run.recipe.inputs, given: run.inputs, run: values)
        func visit(_ nodes: [WorkflowNode], prefix: String?, loop: (iteration: Int, max: Int)?) {
            for node in nodes {
                let key = prefix.map { "\($0)/\(node.id)" } ?? node.id
                switch node {
                case .step(let step):
                    for (name, template) in step.artifacts.sorted(by: { $0.key < $1.key }) where seen.insert(name).inserted {
                        let ctx = TemplateContext(inputs: inputs, outputs: [:], verdicts: [:], artifacts: run.artifacts,
                                                  run: values, loop: loop, previousID: nil)
                        result.append((name, run.artifacts[name] ?? (try? TemplateRenderer.render(template, ctx))))
                    }
                case .loop(let repeatNode):
                    let pass = WorkflowStyle.latestPass(ofRepeat: key, in: run) ?? 1
                    visit(repeatNode.steps, prefix: "\(key)[\(pass)]", loop: (pass, repeatNode.maxIterations))
                default:
                    visit(node.children, prefix: key, loop: loop)
                }
            }
        }
        visit(run.recipe.steps, prefix: nil, loop: nil)
        return result
    }

    /// The artifact's file in the run's worktree, at its path as `declaredArtifacts` gives it; nil for a path that
    /// leaves the worktree.
    static func artifactURL(_ run: WorkflowRun, _ name: String) -> URL? {
        guard let worktree = run.worktree,
              let declared = run.artifacts[name] ?? declaredArtifacts(run).first(where: { $0.name == name })?.path,
              let path = containedPath(declared, within: nil)
        else { return nil }
        return URL(fileURLWithPath: worktree).appendingPathComponent(path)
    }

    /// A rendered artifact path, relative to the worktree, with its `.` and `..` segments resolved, when it stays
    /// inside the worktree, and inside `folder` (relative to the worktree) when one is given; nil when it is absolute,
    /// leaves them or names the folder itself. Lexical: a symbolic link inside the worktree is not followed.
    static func containedPath(_ path: String, within folder: String?) -> String? {
        guard !path.hasPrefix("/") else { return nil }
        var parts: [Substring] = []
        for part in path.split(separator: "/") {
            switch part {
            case ".": continue
            case "..":
                guard !parts.isEmpty else { return nil }
                parts.removeLast()
            default: parts.append(part)
            }
        }
        if let folder {
            let prefix = folder.split(separator: "/")
            guard parts.count > prefix.count, Array(parts.prefix(prefix.count)) == prefix else { return nil }
        }
        return parts.isEmpty ? nil : parts.joined(separator: "/")
    }

    /// Lowercase hex SHA-256.
    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - State

    /// Applies `change`, appends `event`, stamps `updatedAt`, saves and notifies.
    func update(_ id: UUID, event: (text: String, level: String)? = nil, _ change: (inout WorkflowRun) -> Void) {
        guard let i = runs.firstIndex(where: { $0.id == id }) else { return }
        change(&runs[i])
        let t = now()
        if let event { runs[i].events.append(RunEvent(at: t, text: event.text, level: event.level)) }
        runs[i].updatedAt = t
        persist(runs[i])
        notify(id)
    }

    /// `update` for one execution, created pending when the run has none for `key` yet.
    func updateExecution(_ id: UUID, key: String, nodeID: String, event: (text: String, level: String)? = nil,
                         _ change: (inout NodeExecution) -> Void) {
        update(id, event: event) { r in
            var e = r.executions[key] ?? NodeExecution(key: key, nodeID: nodeID)
            change(&e)
            r.executions[key] = e
        }
    }

    func notify(_ id: UUID) {
        for f in Array(observers.values) { f(id) }
    }

    private func persist(_ run: WorkflowRun) {
        do { try store.save(run) } catch { log.error("Could not save run: \(error.localizedDescription)") }
    }

    /// `base`, or `base-2`, `base-3`… when another run already uses it.
    private func uniqueSlug(_ base: String) -> String {
        let taken = Set(runs.map(\.slug))
        var slug = base
        var n = 2
        while taken.contains(slug) {
            slug = "\(base)-\(n)"
            n += 1
        }
        return slug
    }
}
