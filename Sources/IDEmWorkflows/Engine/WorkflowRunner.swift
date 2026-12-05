import Foundation
import IDEmAgents
import os

public enum RunnerError: Error, LocalizedError, Equatable {
    /// A node type this runner cannot execute.
    case unsupportedNode(String)
    /// A node failed; its execution is already marked failed.
    case nodeFailed(nodeID: String, message: String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedNode(let type): return "Unsupported node type: \(type)"
        case .nodeFailed(let id, let message): return "\(id): \(message)"
        }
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
    /// The walker task of each run that is executing.
    var walkers: [UUID: Task<Void, Never>] = [:]
    /// The current launch per execution. A session start or callback for an older launch is ignored.
    var launches: [ExecutionRef: UUID] = [:]
    /// The turn each session's step is waiting for, by session id.
    var waiters: [UUID: TurnWaiter] = [:]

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
    }

    // MARK: - Public API

    public func addObserver(_ f: @escaping (UUID) -> Void) -> ObserverToken {
        let token = ObserverToken()
        observers[ObjectIdentifier(token)] = f
        return token
    }

    public func removeObserver(_ t: ObserverToken) { observers[ObjectIdentifier(t)] = nil }

    /// Creates the run's worktree and branch from HEAD, saves the run and starts walking it in the background.
    public func launch(_ r: LaunchRequest) async throws -> UUID {
        let base = try await git.headCommit()
        let workspace = try await sessions.createWorkspace(title: r.title, baseCommit: base, taskOrigin: r.taskOrigin)
        let t = now()
        let run = WorkflowRun(
            title: r.title, slug: uniqueSlug(StepText.slug(r.title)), recipe: r.recipe, recipeText: r.recipeText,
            recipeScope: r.scope, inputs: r.inputs, agents: r.agents, baseCommit: base, branch: workspace.branch,
            worktree: workspace.worktree, anchorSession: workspace.anchorSession, taskOrigin: r.taskOrigin,
            createdAt: t, updatedAt: t, status: .running)
        runs.insert(run, at: 0)
        persist(run)
        notify(run.id)
        walkers[run.id] = Task { await self.drive(run.id) }
        return run.id
    }

    public func run(_ id: UUID) -> WorkflowRun? { runs.first { $0.id == id } }

    /// The captured output of an execution.
    public func output(_ id: UUID, key: String) -> String? { store.output(run: id, key: key) }

    /// The prompt an execution's session was started with.
    public func prompt(_ id: UUID, key: String) -> String? { store.prompt(run: id, key: key) }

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
