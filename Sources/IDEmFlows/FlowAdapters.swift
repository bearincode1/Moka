import Foundation
import IDEmAgents
import IDEmCodeReview
import IDEmCore
import IDEmTasks
import os

// MARK: - Sessions

/// `FlowSessionHost` over the project's `SessionManager`.
///
/// Xal headless sessions take one prompt each, so a follow-up to a Xal session starts a new in-place Xal session in the
/// first session's worktree (which keeps owning the branch) and records an alias: the flow keeps using the first
/// session's id (the "logical" id) and every query, cancel and change notification resolves through the alias.
@MainActor
public final class SessionManagerFlowHost: FlowSessionHost {
    /// Logical session id → the session currently answering for it. Persisted so flows survive a relaunch.
    public static let aliasesKey = "IDEm.flowSessionAliases"
    /// Logical session id → the stage's chosen model, to re-apply on follow-ups.
    public static let modelsKey = "IDEm.flowSessionModels"

    private let manager: SessionManager
    private let defaults: UserDefaults
    private var aliases: [UUID: UUID]
    private var models: [UUID: String]
    /// Logical ids whose last send could not start a turn; reported as `.failed` until the next send.
    private var failures: Set<UUID> = []
    /// Why the last send of a logical id could not start a turn, when known.
    private var sendErrors: [UUID: String] = [:]
    private var callbacks: [(UUID) -> Void] = []

    public init(manager: SessionManager, defaults: UserDefaults = .standard) {
        self.manager = manager
        self.defaults = defaults
        aliases = Self.loadMap(defaults, Self.aliasesKey).reduce(into: [:]) { m, kv in
            if let k = UUID(uuidString: kv.key), let v = UUID(uuidString: kv.value) { m[k] = v }
        }
        models = Self.loadMap(defaults, Self.modelsKey).reduce(into: [:]) { m, kv in
            if let k = UUID(uuidString: kv.key) { m[k] = kv.value }
        }
        manager.addObserver { [weak self] id in
            MainActor.assumeIsolated { self?.forward(id) }
        }
    }

    public func startSession(title: String, prompt: String, choice: FlowStageChoice, worktree: FlowWorktree, readOnly: Bool,
                             taskOrigin: TaskOrigin?) async throws -> UUID {
        guard let profile = manager.profile(choice.profileID) else { throw SessionManagerError.unknownProfile(choice.profileID) }
        let xal = profile.runner == .xalHeadless
        let model = Self.nonEmpty(choice.model)
        let id: UUID
        switch worktree {
        case .readOnlyAt(let path):
            id = try await manager.start(title: title, prompt: prompt, attachments: [], profileID: profile.id,
                                         isolate: false, inPlaceRoot: path, taskOrigin: taskOrigin, origin: .flow,
                                         model: xal ? model : nil, readOnly: readOnly, acpModel: xal ? nil : model)
        case .isolatedFrom(let commit):
            id = try await manager.start(title: title, prompt: prompt, attachments: [], profileID: profile.id,
                                         isolate: true, taskOrigin: taskOrigin, origin: .flow, model: xal ? model : nil,
                                         readOnly: readOnly, acpModel: xal ? nil : model, baseCommit: commit)
        }
        if let model { models[id] = model; saveModels() }
        // `start` returns once the prompt is queued (status starting); anything else means the session was stopped or
        // the manager shut down meanwhile, and no turn will run.
        guard manager.sessions.first(where: { $0.id == id })?.status.isActive == true else {
            throw SessionManagerError.failed("The session stopped before its first prompt was sent.")
        }
        return id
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

    public func lastReply(_ id: UUID) -> String? { manager.lastAgentReply(resolve(id)) }

    public func agentReplies(_ id: UUID) -> [String] { manager.agentReplies(resolve(id)) }

    public func lastError(_ id: UUID) -> String? {
        if failures.contains(id), let e = sendErrors[id] { return e }
        return manager.lastError(resolve(id))
    }

    public func currentSession(_ id: UUID) -> UUID { resolve(id) }

    /// What the session answering for `id` now reported for its latest turn: a Xal fix round's counts come from the
    /// new session it runs in, while the flow keeps counting them under the logical id's turn.
    public func turnUsage(_ id: UUID) -> TokenUsage? { manager.turnUsage(resolve(id)) }

    /// The model option's current value when the agent advertises one, else the model the agent reports.
    public func currentModel(_ id: UUID) -> String? {
        let current = resolve(id)
        if let option = manager.configOptions(current).first(where: { $0.category.lowercased() == "model" }),
           !option.currentValue.isEmpty {
            return option.currentValue
        }
        if let m = manager.currentModel(current), !m.isEmpty { return m }
        return nil
    }

    public func worktreePath(_ id: UUID) -> String? {
        let current = resolve(id)
        return manager.sessions.first { $0.id == current }?.worktreePath
    }

    public func cancel(_ id: UUID) { manager.cancel(resolve(id)) }

    public func close(_ id: UUID) {
        let current = resolve(id)
        manager.stop(current)
        if current != id { manager.stop(id) }
    }

    public func isXal(_ profileID: String) -> Bool { manager.profile(profileID)?.runner == .xalHeadless }

    /// The credential files IDEm copied into the session worktree at `worktree`. For a worktree no session owns,
    /// the project's copy patterns, so a user's own .env never slips through.
    public func copiedFiles(worktree: String) -> CopiedFileSet {
        let path = canonicalPath(worktree)
        let owners = manager.sessions.filter { canonicalPath($0.worktreePath) == path }
        // The session that made the worktree (a Xal fix round runs in place in it and copied nothing).
        if let rec = owners.first(where: { !manager.isInPlace($0) }) ?? owners.first { return manager.copiedFiles(rec) }
        return CopiedFileSet(paths: nil, patterns: manager.worktreeCopyFiles)
    }

    public func onSessionChange(_ f: @escaping (UUID) -> Void) { callbacks.append(f) }

    /// Drops the persisted alias and model of these logical session ids (their flow was deleted).
    public func forget(sessionIDs: [UUID]) {
        let ids = Set(sessionIDs)
        let aliasCount = aliases.count, modelCount = models.count
        aliases = aliases.filter { !ids.contains($0.key) }
        models = models.filter { !ids.contains($0.key) }
        failures.subtract(ids)
        for id in ids { sendErrors[id] = nil }
        if aliases.count != aliasCount { saveAliases() }
        if models.count != modelCount { saveModels() }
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

    /// Re-applies the stage's model to an ACP session whose current model differs (e.g. after a relaunch, where the
    /// start's model is gone). Not connected yet → applied when it connects. Not advertised → ignored.
    private func applyModel(_ wanted: String, to sid: UUID) async {
        guard let option = manager.configOptions(sid).first(where: { $0.category.lowercased() == "model" }) else {
            manager.setPreferredModel(sid, wanted)
            return
        }
        guard option.options.contains(where: { $0.value == wanted }), option.currentValue != wanted else { return }
        await manager.setConfigOption(sid, configID: option.id, value: wanted)
    }

    /// A Xal follow-up: a new in-place Xal session in the coder's worktree, aliased to the logical id.
    private func sendXal(_ id: UUID, current rec: AgentSessionRecord, prompt: String) async {
        // A fix round runs in place in the coder's worktree: never in the user's own checkout.
        guard canonicalPath(rec.worktreePath) != canonicalPath(manager.projectRootPath) else {
            return failSend(id, "The coder's session works in the project checkout, not in its own worktree; "
                            + "a flow never sends fix rounds there.")
        }
        let baseTitle = manager.sessions.first { $0.id == id }?.title ?? rec.title
        let fixes = manager.sessions.filter { $0.title.hasPrefix(baseTitle + " · fix ") }.count
        do {
            let next = try await manager.start(title: "\(baseTitle) · fix \(fixes + 1)", prompt: prompt, attachments: [],
                                               profileID: rec.profileID, isolate: false, inPlaceRoot: rec.worktreePath,
                                               taskOrigin: rec.taskOrigin, origin: .flow, model: models[id],
                                               readOnly: rec.readOnly ?? false)
            aliases[id] = next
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

    private static func loadMap(_ d: UserDefaults, _ key: String) -> [String: String] {
        d.dictionary(forKey: key) as? [String: String] ?? [:]
    }

    private func saveAliases() {
        defaults.set(Dictionary(uniqueKeysWithValues: aliases.map { ($0.key.uuidString, $0.value.uuidString) }),
                     forKey: Self.aliasesKey)
    }

    private func saveModels() {
        defaults.set(Dictionary(uniqueKeysWithValues: models.map { ($0.key.uuidString, $0.value) }), forKey: Self.modelsKey)
    }
}

// MARK: - Review

/// `FlowReviewer` over `ReviewEngine.runLocal`, with a fresh engine per review for the chosen profile. The engine's ACP
/// client enforces the read-only, no-network policy.
@MainActor
public final class EngineFlowReviewer: FlowReviewer {
    private let projectRoot: String
    private let projectID: String
    private let store: ReviewStore
    private let profiles: () -> [AgentProfile]
    private let excluding: (String) -> CopiedFileSet

    /// `excluding`: for a worktree, the credential files IDEm copied into it (see `SessionManager.copiedFiles`).
    /// They never reach the review model or the stored review.
    public init(projectRoot: String, projectID: String, store: ReviewStore, profiles: @escaping () -> [AgentProfile],
                excluding: @escaping (String) -> CopiedFileSet = { _ in .none }) {
        self.projectRoot = projectRoot
        self.projectID = projectID
        self.store = store
        self.profiles = profiles
        self.excluding = excluding
    }

    public func removeReviews(flowID: UUID) {
        do { try store.remove(keysWithPrefix: "flow|\(flowID.uuidString)|") } catch {
            Logger(subsystem: "IDEm", category: "EngineFlowReviewer").error("Could not remove reviews: \(error.localizedDescription)")
        }
    }

    public func review(key: String, title: String, base: String, worktree: String, choice: FlowStageChoice,
                       onProgress: @escaping @MainActor (String) -> Void,
                       onUsage: @escaping @MainActor (TokenUsage) -> Void) async throws -> StoredReview {
        guard let profile = profiles().first(where: { $0.id == choice.profileID }) else {
            throw SessionManagerError.unknownProfile(choice.profileID)
        }
        let model = choice.model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosenModel = model?.isEmpty == false ? model : nil
        let agent: any ReviewAgentRunner = profile.runner == .xalHeadless
            ? XalReviewAgent(profile: profile, model: chosenModel)
            : ACPReviewAgent(profile: profile, model: chosenModel)
        let engine = ReviewEngine(backend: nil, projectRoot: projectRoot, projectID: projectID, profile: profile,
                                  runner: agent, store: store)
        return try await engine.runLocal(key: key, title: title, base: base, worktree: worktree,
                                         excluding: excluding(worktree)) { progress in
            let text = progress.displayMessage
            Task { @MainActor in onProgress(text) }
        } onUsage: { usage in
            Task { @MainActor in onUsage(usage) }
        }
    }
}

// MARK: - Git

/// `FlowWorkspace` over git in the project checkout. Planner worktrees live under `<worktreeRoot>/flows/<uuid>`.
@MainActor
public final class GitFlowWorkspace: FlowWorkspace {
    private let projectRoot: String
    private let worktreeRoot: URL
    private let excluding: (String) -> CopiedFileSet
    private let log = Logger(subsystem: "IDEm", category: "GitFlowWorkspace")

    /// `excluding`: for a worktree, the credential files IDEm copied into it; they are not listed as changes.
    public init(projectRoot: String, worktreeRoot: URL, excluding: @escaping (String) -> CopiedFileSet = { _ in .none }) {
        self.projectRoot = projectRoot
        self.worktreeRoot = worktreeRoot
        self.excluding = excluding
    }

    /// A detached worktree at `base`, write-protected with `chmod -R a-w`.
    public func makePlannerWorktree(base: String) async throws -> String {
        let flows = worktreeRoot.appendingPathComponent("flows", isDirectory: true)
        try FileManager.default.createDirectory(at: flows, withIntermediateDirectories: true)
        let path = canonicalPath(flows.path) + "/" + UUID().uuidString
        _ = try await Shell.output("git", ["worktree", "add", "--detach", path, base], cwd: projectRoot)
        do {
            _ = try await Shell.output("chmod", ["-R", "a-w", path])
        } catch {
            await removePlannerWorktree(path)
            throw error
        }
        return path
    }

    /// Removes a planner worktree. The path comes from persisted flow state, so anything that is not a direct
    /// `<uuid>` child of `<worktreeRoot>/flows` (after resolving symlinks and `..`) is refused untouched.
    public func removePlannerWorktree(_ path: String) async {
        guard let path = plannerWorktreePath(path) else {
            log.error("Refusing to remove \(path, privacy: .public): not a planner worktree")
            return
        }
        _ = try? await Shell.run("chmod", ["-R", "u+w", path])
        _ = try? await Shell.run("git", ["worktree", "remove", "--force", path], cwd: projectRoot)
        try? FileManager.default.removeItem(atPath: path)
        _ = try? await Shell.run("git", ["worktree", "prune"], cwd: projectRoot)
    }

    /// The canonical form of `path` when it is a direct child of the canonical flows directory named by a UUID.
    func plannerWorktreePath(_ path: String) -> String? {
        let flows = canonicalPath(worktreeRoot.appendingPathComponent("flows", isDirectory: true).path)
        let candidate = canonicalPath(path)
        let url = URL(fileURLWithPath: candidate)
        guard url.deletingLastPathComponent().path == flows, UUID(uuidString: url.lastPathComponent) != nil else {
            return nil
        }
        return candidate
    }

    /// `git diff --stat <base>` in the worktree plus the untracked files, kept short.
    public func diffStat(base: String, worktree: String) async -> String {
        var lines: [String] = []
        if let stat = try? await Shell.output("git", ["diff", "--stat", base], cwd: worktree) {
            let all = stat.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            lines = all.count > 41 ? Array(all.prefix(40)) + ["…", all[all.count - 1]] : all
        }
        if let out = try? await Shell.output("git", ["ls-files", "--others", "--exclude-standard"], cwd: worktree) {
            let untracked = out.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            if !untracked.isEmpty {
                let names = untracked.prefix(10).joined(separator: ", ") + (untracked.count > 10 ? ", …" : "")
                lines.append(" \(untracked.count) untracked file\(untracked.count == 1 ? "" : "s"): \(names)")
            }
        }
        return lines.isEmpty ? "No changes" : lines.joined(separator: "\n")
    }

    public func changedFiles(base: String, worktree: String) async -> [FlowChangedFile] {
        let hidden = excluding(worktree)
        var files: [FlowChangedFile] = []
        var status: [String: String] = [:]
        if let out = try? await Shell.output("git", ["diff", "--name-status", "--no-renames", "-z", base], cwd: worktree) {
            let parts = out.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
            var i = 0
            while i + 1 < parts.count { status[parts[i + 1]] = String(parts[i].prefix(1)); i += 2 }
        }
        if let out = try? await Shell.output("git", ["diff", "--numstat", "--no-renames", "-z", base], cwd: worktree) {
            for entry in out.split(separator: "\0", omittingEmptySubsequences: true) {
                let cols = entry.split(separator: "\t", maxSplits: 2).map(String.init)
                guard cols.count == 3, !hidden.contains(cols[2]) else { continue }
                files.append(FlowChangedFile(status: status[cols[2]] ?? "M", path: cols[2],
                                             additions: Int(cols[0]) ?? 0, deletions: Int(cols[1]) ?? 0))
            }
        }
        if let out = try? await Shell.output("git", ["ls-files", "--others", "--exclude-standard", "-z"], cwd: worktree) {
            for path in out.split(separator: "\0", omittingEmptySubsequences: true).map(String.init) where !hidden.contains(path) {
                let text = (try? String(contentsOfFile: (worktree as NSString).appendingPathComponent(path), encoding: .utf8)) ?? ""
                let lines = text.isEmpty ? 0 : text.components(separatedBy: "\n").count - (text.hasSuffix("\n") ? 1 : 0)
                files.append(FlowChangedFile(status: "A", path: path, additions: lines, deletions: 0))
            }
        }
        return files.sorted { $0.path < $1.path }
    }

    public func fileVersions(base: String, worktree: String, path: String) async -> (old: String, new: String) {
        let old = (try? await Shell.run("git", ["show", "\(base):\(path)"], cwd: worktree)).flatMap { $0.succeeded ? $0.stdout : nil } ?? ""
        let new = (try? String(contentsOfFile: (worktree as NSString).appendingPathComponent(path), encoding: .utf8)) ?? ""
        return (old, new)
    }

    public func headCommit() async throws -> String {
        try await Shell.output("git", ["rev-parse", "HEAD"], cwd: projectRoot).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether `git status --porcelain` lists anything (untracked files included).
    public func isDirty() async -> Bool {
        guard let out = try? await Shell.output("git", ["status", "--porcelain"], cwd: projectRoot) else { return false }
        return !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
