import XCTest
import MokaAgents
import MokaCore
import MokaCodeReview
import MokaTasks
@testable import MokaWorkflows

// MARK: - Fakes

@MainActor
final class FakeSessionHost: WorkflowSessionHost {
    struct Start {
        let id: UUID
        let title: String
        let prompt: String
        let agent: ResolvedAgent
        let worktree: String
        let readOnly: Bool
        var contextPaths: [String] = []
    }

    /// A real temporary folder; each workspace's worktree is a folder inside it.
    let workspaceRoot: URL
    var workspaces: [WorkflowWorkspaceInfo] = []
    var starts: [Start] = []
    /// Sessions `findSession` can find, as if created before the app quit.
    var existing: [(title: String, startedAt: Date, id: UUID)] = []
    var sends: [(id: UUID, prompt: String)] = []
    var statuses: [UUID: SessionStatus] = [:]
    var replies: [UUID: String] = [:]
    /// Every agent message of the session's last turn, oldest first, when a test gave more than one.
    var replyLists: [UUID: [String]] = [:]
    /// Each session's error, as its transcript reports it.
    var errors: [UUID: String] = [:]
    var cancelled: [UUID] = []
    /// Sessions whose turn a quit cut short, as Agents marks them on relaunch.
    var interrupted: Set<UUID> = []
    /// User turns queued in each session. When a turn ends, the next queued one starts right away, as Agents does.
    var queued: [UUID: Int] = [:]
    /// A cancelled session keeps its status (the agent has not ended the turn yet) until the test ends the turn.
    var holdCancel = false
    var closed: [UUID] = []
    /// What a new session shows when `startSession` returns, as if its first turn had already ended this way.
    var startStatus: SessionStatus = .working
    var startReply: String?
    var startError: String?
    /// Holds `startSession` until `releaseStart()`.
    var holdStarts = false
    var pendingStarts: [CheckedContinuation<Void, Never>] = []
    /// Holds `send` until `releaseSend()`.
    var holdSends = false
    var pendingSends: [CheckedContinuation<Void, Never>] = []
    private var callbacks: [(UUID) -> Void] = []

    init(workspaceRoot: URL) { self.workspaceRoot = workspaceRoot }

    func createWorkspace(title: String, baseCommit: String, taskOrigin: TaskOrigin?) async throws -> WorkflowWorkspaceInfo {
        let dir = workspaceRoot.appendingPathComponent("ws\(workspaces.count + 1)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let info = WorkflowWorkspaceInfo(anchorSession: UUID(), worktree: dir.path, branch: "wf/\(StepText.slug(title))")
        workspaces.append(info)
        return info
    }

    func startSession(title: String, prompt: String, agent: ResolvedAgent, worktree: String, readOnly: Bool,
                      taskOrigin: TaskOrigin?, contextPaths: [String]) async throws -> UUID {
        let id = UUID()
        starts.append(Start(id: id, title: title, prompt: prompt, agent: agent, worktree: worktree, readOnly: readOnly,
                            contextPaths: contextPaths))
        if holdStarts { await withCheckedContinuation { pendingStarts.append($0) } }
        statuses[id] = startStatus
        replies[id] = startReply
        errors[id] = startError
        return id
    }

    func findSession(title: String, startedAfter: Date) -> UUID? {
        existing.last { $0.title == title && $0.startedAt >= startedAfter }?.id
    }

    func send(_ id: UUID, prompt: String) async {
        sends.append((id, prompt))
        if holdSends { await withCheckedContinuation { pendingSends.append($0) } }
        statuses[id] = .working
    }

    func status(_ id: UUID) -> SessionStatus? { statuses[id] }
    func agentReplies(_ id: UUID) -> [String] { replyLists[id] ?? replies[id].map { [$0] } ?? [] }
    func queuedTurns(_ id: UUID) -> Int { queued[id] ?? 0 }
    func lastError(_ id: UUID) -> String? { errors[id] }
    func wasInterrupted(_ id: UUID) -> Bool { interrupted.contains(id) }
    /// How each session's last turn ended, when a test says so.
    var ends: [UUID: StopReason] = [:]
    func turnEnd(_ id: UUID) -> StopReason? { ends[id] }
    /// Sessions whose agent did something on their last prompt.
    var worked: Set<UUID> = []
    func hasWork(_ id: UUID) -> Bool { worked.contains(id) }
    /// Sessions waiting for a usage limit to reset.
    var waits: [UUID: Date] = [:]
    func waitsUntil(_ id: UUID) -> Date? { waits[id] }
    var released: [[UUID]] = []
    func release(_ ids: [UUID]) { released.append(ids) }
    func cancel(_ id: UUID) {
        cancelled.append(id)
        if !holdCancel { statuses[id] = .idle }
    }
    func close(_ id: UUID) { closed.append(id) }
    func onSessionChange(_ f: @escaping (UUID) -> Void) { callbacks.append(f) }
    /// The sessions the runner asked to forget, in order.
    var forgotten: [[UUID]] = []
    func forget(_ ids: [UUID]) { forgotten.append(ids) }
    /// What each session's agent reported spending, in USD.
    var costs: [UUID: Double] = [:]
    func cost(_ id: UUID) -> Double? { costs[id] }
    /// The project-instructions block each session got, as Agents records it.
    var instructionsBySession: [UUID: InjectedInstructions] = [:]
    func instructions(_ id: UUID) -> InjectedInstructions? { instructionsBySession[id] }
    var tokens: [UUID: TokenUsage] = [:]
    func tokens(_ id: UUID) -> TokenUsage? { tokens[id] }

    /// Ends the session's current turn with `reply`; a queued turn then starts in the same synchronous run.
    func complete(_ id: UUID, _ reply: String, end: StopReason = .end_turn) {
        ends[id] = end
        replies[id] = reply
        replyLists[id] = nil
        set(id, .idle)
        if let n = queued[id], n > 0 {
            queued[id] = n - 1
            set(id, .working)
        }
    }

    /// Ends the session's current turn with several agent messages, oldest first.
    func complete(_ id: UUID, replies list: [String]) {
        replies[id] = list.last
        replyLists[id] = list
        set(id, .idle)
    }

    func set(_ id: UUID, _ status: SessionStatus) {
        statuses[id] = status
        for c in callbacks { c(id) }
    }

    /// The user cancelled or stopped the idle session: its queued turns are dropped, the status stays as it is.
    func dropQueue(_ id: UUID) {
        queued[id] = 0
        for c in callbacks { c(id) }
    }

    /// The session was deleted in Agents.
    func delete(_ id: UUID) {
        statuses[id] = nil
        for c in callbacks { c(id) }
    }

    func releaseStart() { pendingStarts.removeFirst().resume() }
    func releaseSend() { pendingSends.removeFirst().resume() }
}

@MainActor
final class FakeGit: WorkflowGit {
    var head = "base123"
    var dirty = false
    var writable: [String: Bool] = [:]
    var setWritableCalls: [(path: String, writable: Bool)] = []
    var changes: [WorkflowChangedFile] = []
    /// Holds each `setWritable` until `releaseSetWritable()`.
    var holdSetWritable = false
    var pendingSetWritable: [CheckedContinuation<Void, Never>] = []
    /// When set, `setWritable` fails with this message (after recording the call).
    var setWritableFailure: String?

    func releaseSetWritable() { pendingSetWritable.removeFirst().resume() }

    func headCommit() async throws -> String { head }
    func isDirty() async -> Bool { dirty }
    func setWritable(_ path: String, _ writable: Bool) async throws {
        setWritableCalls.append((path, writable))
        if let setWritableFailure { throw FakeGitError(message: setWritableFailure) }
        if holdSetWritable { await withCheckedContinuation { pendingSetWritable.append($0) } }
        self.writable[path] = writable
    }
    func changedFiles(base: String, worktree: String) async -> [WorkflowChangedFile] { changes }
    func fileVersions(base: String, worktree: String, path: String) async -> (old: String, new: String) { versions[path] ?? ("old", "new") }
    /// What the worktree holds, when a test says so.
    var tree: String?
    func fingerprint(worktree: String) async -> String? { tree }
    var versions: [String: (old: String, new: String)] = [:]
}

struct FakeGitError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
final class FakeReviewer: WorkflowReviewer {
    struct Call: Equatable {
        let key: String
        let title: String
        let base: String
        let worktree: String
        let agent: ResolvedAgent
        let excludedPaths: [String]
    }

    var calls: [Call] = []
    /// The brief and level each review was given.
    var briefs: [ReviewBrief] = []
    var levels: [ReviewLevel] = []
    /// Reviews report that their reviewer read nothing beyond the diff.
    var diffOnly = false
    var results: [Result<[ReviewFinding], Error>] = []
    var fallback: [ReviewFinding] = []
    /// What each review read, in order; everything once the list runs out.
    var coverages: [ReviewCoverage] = []
    /// Progress lines each review reports before it finishes.
    var progress: [String] = []
    /// Holds each review until `releaseReview()`.
    var holdReviews = false
    var pendingReviews: [CheckedContinuation<Void, Never>] = []
    var removedRuns: [UUID] = []
    /// Per review, in order: the cumulative token reports it makes before it finishes (none once the list runs out).
    var usage: [[TokenUsage]] = []

    func releaseReview() { pendingReviews.removeFirst().resume() }

    func removeReviews(runID: UUID) { removedRuns.append(runID) }

    /// The reviews returned so far, by key, as the review store keeps them.
    var stored: [String: StoredReview] = [:]

    func storedReview(key: String) -> StoredReview? { stored[key] }

    func review(key: String, title: String, base: String, worktree: String, agent: ResolvedAgent,
                excludedPaths: [String], brief: ReviewBrief, level: ReviewLevel,
                onUsage: @escaping @MainActor (TokenUsage) -> Void,
                onProgress: @escaping @MainActor (String) -> Void) async throws -> StoredReview {
        calls.append(Call(key: key, title: title, base: base, worktree: worktree, agent: agent, excludedPaths: excludedPaths))
        briefs.append(brief)
        levels.append(level)
        for line in progress { onProgress(line) }
        for u in usage.isEmpty ? [] : usage.removeFirst() { onUsage(u) }
        if holdReviews { await withCheckedContinuation { pendingReviews.append($0) } }
        let findings = try (results.isEmpty ? .success(fallback) : results.removeFirst()).get()
        let review = StoredReview(
            key: key, provider: "workflow", number: 0, headSHA: "h", baseSHA: base, summary: ReviewSummary(), risk: 1,
            riskRationale: "", findings: findings,
            coverage: coverages.isEmpty ? ReviewCoverage(totalFiles: 1, reviewedFiles: 1) : coverages.removeFirst(),
            stats: ReviewDiffStats(files: 1, additions: 1, deletions: 0, testFiles: 0),
            run: ReviewRunMetadata(runID: "r", profileID: agent.profileID, profileName: "R", startedAt: Date(),
                                   completedAt: Date(), batchCount: 1, contextMode: "x", inputCharacters: 1,
                                   repositoryAccess: !diffOnly),
            ciStatus: nil)
        stored[key] = review
        return review
    }
}

final class FakeCommands: WorkflowCommandRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(command: String, cwd: String, timeoutSec: Int)] = []
    private var _results: [CommandResult] = []
    private var _hold = false
    private var _pending: [CheckedContinuation<Void, Never>] = []

    var calls: [(command: String, cwd: String, timeoutSec: Int)] { lock.withLock { _calls } }

    /// Queues the results of the next commands; once empty, commands succeed with no output.
    func enqueue(_ r: CommandResult) { lock.withLock { _results.append(r) } }

    /// Holds each command until `release()`, ignoring cancellation, as a command that ends late would.
    var holdRuns: Bool {
        get { lock.withLock { _hold } }
        set { lock.withLock { _hold = newValue } }
    }

    /// Commands held by `holdRuns`.
    var pendingRuns: Int { lock.withLock { _pending.count } }

    func release() { lock.withLock { _pending.removeFirst() }.resume() }

    func run(_ command: String, cwd: String, timeoutSec: Int) async -> CommandResult {
        let hold = lock.withLock {
            _calls.append((command, cwd, timeoutSec))
            return _hold
        }
        if hold { await withCheckedContinuation { c in lock.withLock { _pending.append(c) } } }
        return lock.withLock {
            _results.isEmpty ? CommandResult(exitCode: 0, output: "", timedOut: false) : _results.removeFirst()
        }
    }
}

// MARK: - Helpers

extension XCTestCase {
    @MainActor
    func makeRunner() -> (WorkflowRunner, FakeSessionHost, FakeGit, FakeReviewer, FakeCommands, WorkflowStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wfrunner-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = WorkflowStore(directory: root.appendingPathComponent("store"))
        let host = FakeSessionHost(workspaceRoot: root.appendingPathComponent("workspaces"))
        let git = FakeGit()
        let reviewer = FakeReviewer()
        let commands = FakeCommands()
        let runner = makeRunner(store: store, host: host, git: git, reviewer: reviewer, commands: commands)
        return (runner, host, git, reviewer, commands, store)
    }

    /// A runner over an existing store and host, as when the app relaunches.
    @MainActor
    func makeRunner(store: WorkflowStore, host: FakeSessionHost, git: FakeGit? = nil, reviewer: FakeReviewer? = nil,
                    commands: FakeCommands = FakeCommands(),
                    roles lookup: ((String) -> WorkflowRole?)? = nil) -> WorkflowRunner {
        let roles = (try? BuiltInResources.roles()) ?? []
        // Whole seconds, so runs survive the store's ISO 8601 dates unchanged.
        return WorkflowRunner(store: store, sessions: host, reviewer: reviewer ?? FakeReviewer(), git: git ?? FakeGit(),
                              commands: commands,
                              roles: lookup ?? { id in roles.first { $0.id == id } },
                              now: { Date(timeIntervalSince1970: 1_700_000_000) })
    }
}

/// Lets the runner's tasks run until they wait on something.
@MainActor
func settle() async {
    for _ in 0..<20 { await Task.yield() }
}

func recipe(_ nodes: WorkflowNode...) -> WorkflowRecipe {
    WorkflowRecipe(version: 1, name: "test", description: nil, inputs: [:], steps: nodes)
}

func step(_ id: String, role: String = "coder", prompt: String = "do it", artifacts: [String: String] = [:]) -> WorkflowNode {
    .step(StepNode(id: id, role: role, prompt: prompt, artifacts: artifacts))
}

/// A launch with an agent for every role the recipe uses.
func request(_ recipe: WorkflowRecipe, inputs: [String: String] = [:], title: String = "My run") -> LaunchRequest {
    var agents: [String: ResolvedAgent] = [:]
    for node in recipe.allNodes {
        switch node {
        case .step(let s): agents[s.role] = ResolvedAgent(profileID: "p", model: nil, warning: nil)
        case .review(let r): agents[r.role] = ResolvedAgent(profileID: "p", model: nil, warning: nil)
        default: break
        }
    }
    let text = (try? RecipeCoding.encode(recipe)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    return LaunchRequest(recipe: recipe, recipeText: text, scope: .project, title: title, inputs: inputs, agents: agents)
}

struct MissingBuiltIn: Error { let name: String }

/// A bundled recipe, decoded from `Resources/recipes/<name>.workflow.json`.
func builtInRecipe(_ name: String) throws -> WorkflowRecipe {
    guard let item = try BuiltInResources.recipes().first(where: { $0.name == name }) else { throw MissingBuiltIn(name: name) }
    return try RecipeCoding.decode(Data(item.text.utf8))
}

/// A bundled role by id.
func builtInRole(_ id: String) -> WorkflowRole? {
    ((try? BuiltInResources.roles()) ?? []).first { $0.id == id }
}
