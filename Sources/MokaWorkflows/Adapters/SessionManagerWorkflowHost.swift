import Foundation
import MokaAgents
import MokaCore
import MokaTasks

/// `WorkflowSessionHost` over the project's `SessionManager`.
///
/// Xal headless sessions take one prompt each, so a follow-up to a Xal session starts a new in-place Xal session in the
/// first session's worktree and records an alias: the runner keeps using the first session's id (the "logical" id) and
/// every query, cancel and change notification resolves through the alias.
@MainActor
public final class SessionManagerWorkflowHost: WorkflowSessionHost {
    /// Logical session id → the session currently answering for it. Persisted so runs survive a relaunch.
    public static let aliasesKey = "Moka.workflowSessionAliases"
    /// Logical session id → the step's chosen model, to re-apply on follow-ups.
    public static let modelsKey = "Moka.workflowSessionModels"
    /// Every follow-up session → its logical session id, superseded follow-ups included (the Agents tab lists them all).
    public static let followUpsKey = "Moka.workflowSessionFollowUps"

    /// The defaults key of one of the maps above for a project: each project keeps its own, so opening one project
    /// never prunes another's.
    public static func key(_ base: String, projectID: String) -> String { "\(base).\(projectID)" }

    private let manager: SessionManager
    private let defaultProfile: () -> String
    private let defaults: UserDefaults
    private let projectID: String
    private var aliases: [UUID: UUID]
    private var models: [UUID: String]
    private var followUps: [UUID: UUID]
    /// Logical ids whose last send could not start a turn; reported as `.failed` until the next send.
    private var failures: Set<UUID> = []
    private var sendErrors: [UUID: String] = [:]
    private var callbacks: [(UUID) -> Void] = []

    public init(manager: SessionManager, projectID: String, defaultProfile: @escaping () -> String,
                defaults: UserDefaults = .standard) {
        self.manager = manager
        self.defaultProfile = defaultProfile
        self.defaults = defaults
        self.projectID = projectID
        // This manager's sessions: the project's maps are pruned to them, and the old global maps give up theirs.
        let existing = Set(manager.sessions.map(\.id))
        let load = { (base: String, owned: (String, String) -> Bool) -> [String: String] in
            Self.loadMap(defaults, base, projectID: projectID, owned: owned)
        }
        let mine = { (k: String, v: String) in
            UUID(uuidString: k).map(existing.contains) == true || UUID(uuidString: v).map(existing.contains) == true
        }
        aliases = load(Self.aliasesKey, mine).reduce(into: [:]) { m, kv in
            if let k = UUID(uuidString: kv.key), let v = UUID(uuidString: kv.value) { m[k] = v }
        }
        models = load(Self.modelsKey) { k, _ in UUID(uuidString: k).map(existing.contains) == true }
            .reduce(into: [:]) { m, kv in
                if let k = UUID(uuidString: kv.key) { m[k] = kv.value }
            }
        followUps = load(Self.followUpsKey, mine).reduce(into: [:]) { m, kv in
            if let k = UUID(uuidString: kv.key), let v = UUID(uuidString: kv.value) { m[k] = v }
        }
        // Forget sessions deleted since: a follow-up that is gone, an alias whose step session and current follow-up
        // are both gone. (An alias whose follow-up alone is gone stays: the step's session must not answer for it.)
        let followUpCount = followUps.count, aliasCount = aliases.count
        followUps = followUps.filter { existing.contains($0.key) }
        aliases = aliases.filter { existing.contains($0.key) || existing.contains($0.value) }
        if followUps.count != followUpCount || aliases.count != aliasCount { saveAliases() }
        manager.addObserver { [weak self] id in
            MainActor.assumeIsolated { self?.forward(id) }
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
        let xal = profile.runner == .xalHeadless
        let model = Self.nonEmpty(agent.model)
        let id = try await manager.start(title: title, prompt: prompt, attachments: [], profileID: profile.id,
                                         isolate: false, inPlaceRoot: worktree, taskOrigin: taskOrigin, origin: .workflow,
                                         model: xal ? model : nil, readOnly: readOnly, acpModel: xal ? nil : model,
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
        manager.instructions(id) ?? manager.instructions(resolve(id))
    }

    public func findSession(title: String, startedAfter: Date) -> UUID? {
        manager.sessions.filter { $0.origin == .workflow && $0.title == title && $0.createdAt >= startedAfter }
            .max { $0.createdAt < $1.createdAt }?.id
    }

    public func send(_ id: UUID, prompt: String) async {
        failures.remove(id)
        sendErrors[id] = nil
        let current = resolve(id)
        guard let rec = manager.sessions.first(where: { $0.id == current }) else { return failSend(id) }
        if manager.profile(rec.profileID)?.runner == .xalHeadless {
            await sendXal(id, current: rec, prompt: prompt)
            return
        }
        if let wanted = models[id] { await applyModel(wanted, to: current) }
        await manager.send(current, prompt: prompt, attachments: [])
    }

    public func status(_ id: UUID) -> SessionStatus? {
        if failures.contains(id) { return .failed }
        let current = resolve(id)
        return manager.sessions.first { $0.id == current }?.status
    }

    public func agentReplies(_ id: UUID) -> [String] { manager.agentReplies(resolve(id)) }

    public func queuedTurns(_ id: UUID) -> Int { manager.queuedCount(resolve(id)) }

    public func lastError(_ id: UUID) -> String? {
        if failures.contains(id), let e = sendErrors[id] { return e }
        return manager.lastError(resolve(id))
    }

    public func cost(_ id: UUID) -> Double? {
        manager.sessions.first { $0.id == id }?.costUSD
    }

    public func tokens(_ id: UUID) -> TokenUsage? {
        manager.sessions.first { $0.id == id }?.tokenUsage
    }

    public func wasInterrupted(_ id: UUID) -> Bool {
        let current = resolve(id)
        return manager.sessions.first { $0.id == current }?.interrupted ?? false
    }

    public func cancel(_ id: UUID) { manager.cancel(resolve(id)) }

    public func close(_ id: UUID) {
        let current = resolve(id)
        manager.stop(current)
        if current != id { manager.stop(id) }
    }

    public func isXal(_ profileID: String) -> Bool { manager.profile(profileID)?.runner == .xalHeadless }

    public func onSessionChange(_ f: @escaping (UUID) -> Void) { callbacks.append(f) }

    public func currentSession(_ id: UUID) -> UUID { resolve(id) }

    public func logicalSession(_ id: UUID) -> UUID {
        followUps[id] ?? aliases.first { $0.value == id }?.key ?? id
    }

    public func followUps(of id: UUID) -> [UUID] {
        Array(Set(followUps.filter { $0.value == id }.map(\.key) + [aliases[id]].compactMap { $0 }).subtracting([id]))
    }

    public func forget(_ ids: [UUID]) {
        let gone = Set(ids)
        guard !gone.isEmpty else { return }
        aliases = aliases.filter { !gone.contains($0.key) && !gone.contains($0.value) }
        followUps = followUps.filter { !gone.contains($0.key) && !gone.contains($0.value) }
        models = models.filter { !gone.contains($0.key) }
        failures.subtract(gone)
        for id in gone { sendErrors[id] = nil }
        saveAliases()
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

    private func resolve(_ id: UUID) -> UUID { aliases[id] ?? id }

    /// Reports a manager change under the logical id; changes of a session superseded by a follow-up are dropped.
    private func forward(_ id: UUID) {
        let logical: UUID
        if let l = aliases.first(where: { $0.value == id })?.key {
            logical = l
        } else if let current = aliases[id], current != id {
            return
        } else {
            logical = id
        }
        notify(logical)
    }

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

    /// A Xal follow-up: a new in-place Xal session in the same worktree, aliased to the logical id.
    private func sendXal(_ id: UUID, current rec: AgentSessionRecord, prompt: String) async {
        guard canonicalPath(rec.worktreePath) != canonicalPath(manager.projectRootPath) else {
            return failSend(id, "The session works in the project checkout, not in its own worktree; "
                            + "a recipe run never sends follow-ups there.")
        }
        let baseTitle = manager.sessions.first { $0.id == id }?.title ?? rec.title
        let rounds = manager.sessions.filter { $0.title.hasPrefix(baseTitle + " · fix ") }.count
        do {
            let next = try await manager.start(title: "\(baseTitle) · fix \(rounds + 1)", prompt: prompt, attachments: [],
                                               profileID: rec.profileID, isolate: false, inPlaceRoot: rec.worktreePath,
                                               taskOrigin: rec.taskOrigin, origin: .workflow, model: models[id],
                                               readOnly: rec.readOnly ?? false)
            aliases[id] = next
            followUps[next] = id
            saveAliases()
            if manager.sessions.first(where: { $0.id == next })?.status.isActive != true { failures.insert(id) }
            notify(id)
        } catch {
            failSend(id, error.localizedDescription)
        }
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

    private func saveAliases() {
        defaults.set(Dictionary(uniqueKeysWithValues: aliases.map { ($0.key.uuidString, $0.value.uuidString) }),
                     forKey: Self.key(Self.aliasesKey, projectID: projectID))
        defaults.set(Dictionary(uniqueKeysWithValues: followUps.map { ($0.key.uuidString, $0.value.uuidString) }),
                     forKey: Self.key(Self.followUpsKey, projectID: projectID))
    }

    private func saveModels() {
        defaults.set(Dictionary(uniqueKeysWithValues: models.map { ($0.key.uuidString, $0.value) }),
                     forKey: Self.key(Self.modelsKey, projectID: projectID))
    }
}
