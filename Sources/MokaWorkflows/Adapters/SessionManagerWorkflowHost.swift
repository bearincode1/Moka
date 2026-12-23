import Foundation
import MokaAgents
import MokaCore
import MokaTasks

/// `WorkflowSessionHost` over the project's `SessionManager`: a step's session is an Agents session, and a follow-up
/// prompt is another turn in it.
@MainActor
public final class SessionManagerWorkflowHost: WorkflowSessionHost {
    /// Session id → the step's chosen model, to re-apply on follow-ups.
    public static let modelsKey = "Moka.workflowSessionModels"

    /// The defaults key of the map above for a project: each project keeps its own, so opening one project never
    /// prunes another's.
    public static func key(_ base: String, projectID: String) -> String { "\(base).\(projectID)" }

    private let manager: SessionManager
    private let defaultProfile: () -> String
    private let defaults: UserDefaults
    private let projectID: String
    private var models: [UUID: String]
    /// Sessions whose last send could not start a turn; reported as `.failed` until the next send.
    private var failures: Set<UUID> = []
    private var sendErrors: [UUID: String] = [:]
    private var callbacks: [(UUID) -> Void] = []

    public init(manager: SessionManager, projectID: String, defaultProfile: @escaping () -> String,
                defaults: UserDefaults = .standard) {
        self.manager = manager
        self.defaultProfile = defaultProfile
        self.defaults = defaults
        self.projectID = projectID
        // This manager's sessions: the project's map is pruned to them, and the old global map gives up theirs.
        let existing = Set(manager.sessions.map(\.id))
        models = Self.loadMap(defaults, Self.modelsKey, projectID: projectID) { k, _ in
            UUID(uuidString: k).map(existing.contains) == true
        }.reduce(into: [:]) { m, kv in
            if let k = UUID(uuidString: kv.key) { m[k] = kv.value }
        }
        manager.addObserver { [weak self] id in
            MainActor.assumeIsolated { self?.notify(id) }
        }
    }

    /// An isolated worktree on its own branch, anchored by an idle session: an empty prompt and a draft keep the agent
    /// from starting a turn.
    public func createWorkspace(title: String, baseCommit: String, taskOrigin: TaskOrigin?) async throws -> WorkflowWorkspaceInfo {
        let id = try await manager.start(title: title, prompt: "", attachments: [], profileID: defaultProfile(),
                                         isolate: true, taskOrigin: taskOrigin, origin: .workflow, branchTitle: title,
                                         baseCommit: baseCommit,
                                         initialDraft: SessionManager.Draft(text: "", attachments: []))
        guard let rec = manager.sessions.first(where: { $0.id == id }) else {
            throw SessionManagerError.failed("The workspace session disappeared before it was ready.")
        }
        return WorkflowWorkspaceInfo(anchorSession: id, worktree: rec.worktreePath, branch: rec.branch)
    }

    public func startSession(title: String, prompt: String, agent: ResolvedAgent, worktree: String, readOnly: Bool,
                             taskOrigin: TaskOrigin?, contextPaths: [String] = []) async throws -> UUID {
        guard let profile = manager.profile(agent.profileID) else { throw SessionManagerError.unknownProfile(agent.profileID) }
        let model = Self.nonEmpty(agent.model)
        let id = try await manager.start(title: title, prompt: prompt, attachments: [], profileID: profile.id,
                                         isolate: false, inPlaceRoot: worktree, taskOrigin: taskOrigin, origin: .workflow,
                                         readOnly: readOnly, acpModel: model,
                                         contextPaths: contextPaths)
        if let model { models[id] = model; saveModels() }
        // `start` returns once the prompt is queued (status starting); anything else means the session was stopped or
        // the manager shut down meanwhile, and no turn will run.
        guard manager.sessions.first(where: { $0.id == id })?.status.isActive == true else {
            throw SessionManagerError.failed("The session stopped before its first prompt was sent.")
        }
        return id
    }

    public func instructions(_ id: UUID) -> InjectedInstructions? {
        manager.instructions(id)
    }

    public func findSession(title: String, startedAfter: Date) -> UUID? {
        manager.sessions.filter { $0.origin == .workflow && $0.title == title && $0.createdAt >= startedAfter }
            .max { $0.createdAt < $1.createdAt }?.id
    }

    public func send(_ id: UUID, prompt: String) async {
        failures.remove(id)
        sendErrors[id] = nil
        guard manager.sessions.contains(where: { $0.id == id }) else { return failSend(id) }
        if let wanted = models[id] { await applyModel(wanted, to: id) }
        await manager.send(id, prompt: prompt, attachments: [])
    }

    public func status(_ id: UUID) -> SessionStatus? {
        if failures.contains(id) { return .failed }
        return manager.sessions.first { $0.id == id }?.status
    }

    public func agentReplies(_ id: UUID) -> [String] { manager.agentReplies(id) }

    public func queuedTurns(_ id: UUID) -> Int { manager.queuedCount(id) }

    public func lastError(_ id: UUID) -> String? {
        if failures.contains(id), let e = sendErrors[id] { return e }
        return manager.lastError(id)
    }

    public func cost(_ id: UUID) -> Double? {
        manager.sessions.first { $0.id == id }?.costUSD
    }

    public func tokens(_ id: UUID) -> TokenUsage? {
        manager.sessions.first { $0.id == id }?.tokenUsage
    }

    public func wasInterrupted(_ id: UUID) -> Bool {
        manager.sessions.first { $0.id == id }?.interrupted ?? false
    }

    public func turnEnd(_ id: UUID) -> StopReason? { manager.turnEnd(id) }

    public func waitsUntil(_ id: UUID) -> Date? { manager.sessions.first { $0.id == id }?.waitsUntil }

    public func hasWork(_ id: UUID) -> Bool { manager.hasWork(id) }

    public func release(_ ids: [UUID]) { for id in ids { manager.disconnect(id) } }

    public func cancel(_ id: UUID) { manager.cancel(id) }

    public func close(_ id: UUID) { manager.stop(id) }

    public func onSessionChange(_ f: @escaping (UUID) -> Void) { callbacks.append(f) }

    public func forget(_ ids: [UUID]) {
        let gone = Set(ids)
        guard !gone.isEmpty else { return }
        models = models.filter { !gone.contains($0.key) }
        failures.subtract(gone)
        for id in gone { sendErrors[id] = nil }
        saveModels()
    }

    /// The credential files Moka copied into the session worktree at `worktree`. For a worktree no session owns,
    /// the project's copy patterns, so a user's own .env never slips through.
    public func copiedFiles(worktree: String) -> CopiedFileSet {
        let path = canonicalPath(worktree)
        let owners = manager.sessions.filter { canonicalPath($0.worktreePath) == path }
        if let rec = owners.first(where: { !manager.isInPlace($0) }) ?? owners.first { return manager.copiedFiles(rec) }
        return CopiedFileSet(paths: nil, patterns: manager.worktreeCopyFiles)
    }

    // MARK: Internals

    private func notify(_ id: UUID) { for c in callbacks { c(id) } }

    private func failSend(_ id: UUID, _ message: String? = nil) {
        failures.insert(id)
        sendErrors[id] = message
        notify(id)
    }

    /// Re-applies the step's model to an ACP session whose current model differs (e.g. after a relaunch, where the
    /// start's model is gone). Not connected yet → applied when it connects. Not advertised → ignored.
    private func applyModel(_ wanted: String, to sid: UUID) async {
        guard let option = manager.configOptions(sid).first(where: { $0.category.lowercased() == "model" }) else {
            manager.setPreferredModel(sid, wanted)
            return
        }
        guard option.options.contains(where: { $0.value == wanted }), option.currentValue != wanted else { return }
        await manager.setConfigOption(sid, configID: option.id, value: wanted)
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    /// The project's map under `base`. Before projects kept their own, every project shared the global key: the first
    /// load takes the entries this project `owned` from there (saving them under the project's key and leaving the
    /// global key the other projects' entries), so no project's entries are lost.
    private static func loadMap(_ d: UserDefaults, _ base: String, projectID: String,
                                owned: (String, String) -> Bool) -> [String: String] {
        let key = Self.key(base, projectID: projectID)
        if let map = d.dictionary(forKey: key) as? [String: String] { return map }
        let global = d.dictionary(forKey: base) as? [String: String] ?? [:]
        let mine = global.filter { owned($0.key, $0.value) }
        guard !mine.isEmpty else { return [:] }
        d.set(mine, forKey: key)
        let rest = global.filter { !owned($0.key, $0.value) }
        if rest.isEmpty { d.removeObject(forKey: base) } else { d.set(rest, forKey: base) }
        return mine
    }

    private func saveModels() {
        defaults.set(Dictionary(uniqueKeysWithValues: models.map { ($0.key.uuidString, $0.value) }),
                     forKey: Self.key(Self.modelsKey, projectID: projectID))
    }
}
