import Foundation
import IDEmAgents
import os

public enum RunnerError: Error, LocalizedError, Equatable {
    /// A node type this runner cannot execute.
    case unsupportedNode(String)
    /// A node failed; its execution is already marked failed.
    case nodeFailed(nodeID: String, message: String)
    /// A repeat with `onMaxIterations: abort` reached its cap; the message says which and after how many passes.
    case capReached(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedNode(let type): return "Unsupported node type: \(type)"
        case .nodeFailed(let id, let message): return "\(id): \(message)"
        case .capReached(let message): return message
        }
    }
}

/// Ends a walker without failing anything: a node left the run waiting for the user (a repeat at its cap), its state
/// already saved. Containers pass it through untouched, a parallel once its other branches settle; `drive` ends the
/// walk without changing the run's status. The user's answer starts a new walker.
enum WalkStop: Error {
    case awaitingUser(NeedsUserReason)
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
    let log = Logger(subsystem: "IDEm", category: "WorkflowRunner")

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
        // A run that was not active may have been left with an unwritable worktree. An active one, or one with an
        // interrupted execution (suspended: its read-only session may still be working), is resumed by the user, and
        // its walker sets the worktree as its next node needs.
        let idle = runs
            .filter { run in !run.status.isActive && !run.executions.values.contains { $0.state == .interrupted } }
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
    /// writable, saves the run and starts walking it in the background.
    public func launch(_ r: LaunchRequest) async throws -> UUID {
        let base = try await git.headCommit()
        let workspace = try await sessions.createWorkspace(title: r.title, baseCommit: base, taskOrigin: r.taskOrigin)
        let t = now()
        let run = WorkflowRun(
            title: r.title, slug: uniqueSlug(StepText.slug(r.title)), recipe: r.recipe, recipeText: r.recipeText,
            recipeScope: r.scope, inputs: r.inputs, agents: r.agents, baseCommit: base, branch: workspace.branch,
            worktree: workspace.worktree, anchorSession: workspace.anchorSession, taskOrigin: r.taskOrigin,
            createdAt: t, updatedAt: t, status: .running)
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

    /// The captured output of an execution.
    public func output(_ id: UUID, key: String) -> String? { store.output(run: id, key: key) }

    /// The prompt an execution's session was started with.
    public func prompt(_ id: UUID, key: String) -> String? { store.prompt(run: id, key: key) }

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
    public func retry(_ id: UUID, key: String) {
        let retryable: Set<NodeState> = [.failed, .cancelled, .interrupted]
        guard let run = run(id), canRestart(run), let state = run.executions[key]?.state, retryable.contains(state)
        else { return }
        launches[ExecutionRef(run: id, key: key)] = nil
        let parts = key.split(separator: "/")
        let ancestors = parts.indices.dropFirst().map { parts[..<$0].joined(separator: "/") }
        update(id, event: ("↻ Retrying \(key)", "info")) { r in
            for k in ancestors where r.executions[k].map({ retryable.contains($0.state) }) == true {
                r.executions[k]?.state = .pending
                r.executions[k]?.endedAt = nil
            }
            guard var e = r.executions[key] else { return }
            e.state = .pending
            e.needs = nil
            e.error = nil
            e.sessionID = nil
            e.launchedAt = nil
            e.startedAt = nil
            e.endedAt = nil
            e.verdict = nil
            e.hasOutput = false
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

    /// The execution, when it is a repeat waiting at its cap and the run's walker has ended. In a parallel branch the
    /// walker lives on while sibling branches run (the run reads running); the choice is taken once they settle.
    private func atCap(_ id: UUID, key: String) -> NodeExecution? {
        guard walkers[id] == nil, let e = run(id)?.executions[key], e.state == .needsUser, e.needs == .loopCap
        else { return nil }
        return e
    }

    /// Stops the run if it is active, removes its reviews, makes its worktree writable again and deletes its record.
    /// Removing the worktree and branch is up to the app.
    public func delete(_ id: UUID) async {
        guard let run = run(id) else { return }
        _ = halt(id)
        reviewer.removeReviews(runID: id)
        if let worktree = run.worktree { await restoreWritable(id, worktree: worktree) }
        do { try store.delete(id) } catch { log.error("Could not delete run: \(error.localizedDescription)") }
        runs.removeAll { $0.id == id }
        worktreeWritable[id] = nil
        notify(id)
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
            // A repeat at its cap stays there: the next walk returns to the cap instead of running another pass.
            if e.needs != .loopCap { r.executions[key]?.needs = nil }
            r.executions[key]?.endedAt = t
        }
    }

    // MARK: - Write protection

    /// The run's folder, `{{run.dir}}`, relative to its worktree.
    static func runDir(_ slug: String) -> String { ".idem/specs/\(slug)" }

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
            try await git.setWritable(worktree, writable)
            worktreeWritable[id] = writable
        }
    }

    /// Makes the run's worktree writable again, always asking the host, unless the run was deleted meanwhile. A failure
    /// is logged, never thrown.
    func restoreWritable(_ id: UUID, worktree: String) async {
        await withPermissions(id) {
            guard run(id) != nil else { return }
            worktreeWritable[id] = nil
            do {
                try await git.setWritable(worktree, true)
                worktreeWritable[id] = true
            } catch {
                log.error("Could not make the worktree writable: \(error.localizedDescription)")
            }
        }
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

    private func notify(_ id: UUID) {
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
