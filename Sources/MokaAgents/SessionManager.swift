import Foundation
import MokaCore
import MokaGit
import MokaGitUI
import MokaReview
import MokaTasks

public enum SessionManagerError: LocalizedError {
    case unknownProfile(String)
    case notAGitRepository(String)
    case unknownSession
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .unknownProfile(let p): return "Unknown agent profile: \(p)"
        case .notAGitRepository(let p): return "Not a git repository: \(p)"
        case .unknownSession: return "Unknown session"
        case .failed(let m): return m
        }
    }
}

/// Owns all agent sessions of a project: worktrees, ACP clients, transcripts, status and the run queue.
@MainActor
public final class SessionManager {
    public private(set) var sessions: [AgentSessionRecord] = []
    public var onChange: ((UUID) -> Void)?

    public final class ObserverToken: Hashable {
        public static func == (a: ObserverToken, b: ObserverToken) -> Bool { a === b }
        public func hash(into h: inout Hasher) { h.combine(ObjectIdentifier(self)) }
    }
    private var observers: [(token: ObserverToken, fn: (UUID) -> Void)] = []

    /// Multicast change notification (in addition to `onChange`).
    @discardableResult
    public func addObserver(_ f: @escaping (UUID) -> Void) -> ObserverToken {
        let t = ObserverToken(); observers.append((t, f)); return t
    }
    public func removeObserver(_ t: ObserverToken) { observers.removeAll { $0.token === t } }
    /// MCP servers a session's agent is given when it connects (ACP stdio entries).
    public var mcpServers: ((AgentSessionRecord) -> [[String: Any]])?
    public var fileProvider: ((String) -> String?)?
    public var fileWritten: ((String) -> Void)?
    /// Called with a profile id once an agent of that profile connected.
    public var onProfileVerified: ((String) -> Void)?

    /// Unsent composer text and attachments per session, so switching sessions (or windows) keeps what was typed.
    public struct Draft: Equatable {
        public var text: String
        public var attachments: [(name: String, block: ContentBlock)]
        public init(text: String, attachments: [(name: String, block: ContentBlock)]) {
            self.text = text
            self.attachments = attachments
        }
        public var isEmpty: Bool { text.isEmpty && attachments.isEmpty }
        public static func == (a: Draft, b: Draft) -> Bool { a.text == b.text && a.attachments.map(\.name) == b.attachments.map(\.name) }
    }
    private var drafts: [UUID: Draft] = [:]
    public func draft(_ id: UUID) -> Draft? { drafts[id] }
    public func setDraft(_ id: UUID, _ draft: Draft?) { drafts[id] = (draft?.isEmpty ?? true) ? nil : draft }

    public var counts: (working: Int, needsUser: Int) {
        (sessions.filter { $0.status == .working }.count, sessions.filter { $0.status.needsUser }.count)
    }

    private struct PendingTurn {
        var text: String
        var attachments: [ContentBlock]
        /// Resume: only (re)connect the agent, send no prompt. Queued like a turn so `maxConcurrentAgents` bounds live processes.
        var connectOnly = false
        /// The project-instructions block sent before `text` (first prompt only).
        var instructions: String?
        /// Sent by Moka to go on with a turn that broke off; the transcript does not show it.
        var isGoOn = false
    }

    /// What the user had chosen in a session whose agent process ended, shown and changed as if it still ran, and given
    /// back to the next one.
    private struct Choices {
        var modes: [(id: String, name: String)]
        var mode: String?
        var options: [AgentConfigOption]
        var model: String?
    }

    private final class Runtime {
        var review = FileReview()
        var reviewRevision = 0
        var turnStart: [String: String]?
        /// The last turn that changed files, and the one that runs.
        var undo = SavedUndo()
        /// Files are being put back: no turn starts meanwhile.
        var undoing = false
        /// Looks at what a turn did that Moka's quitting cut off.
        var settling: Task<Void, Never>?
        var transcript = Transcript()
        var transcriptLoaded = false
        /// The running turn carries the project instructions and has not delivered them yet.
        var instructionsInFlight = false
        var client: ACPClient?
        var choices: Choices?
        /// The pause before a turn is tried again.
        var retryPause: Task<Bool, Never>?
        /// Waits for the usage limit to reset, then goes on with the turn it broke off.
        var limitWait: Task<Void, Never>?
        /// Times in a row the session waited for a limit.
        var limitWaits = 0
        /// The turn a usage limit broke off, when the agent had not begun it.
        var unbegun: PendingTurn?
        var acpModel: String?
        /// The thinking effort a conversation was started with; applied on the first connect like `acpModel`.
        var acpEffort: String?
        /// Apply `acpModel` on the next connect even when the agent restores the session with `session/load`.
        var forceAcpModel = false
        /// Token counts per turn, from what the agent reports (seeded with the record's totals after a relaunch).
        var usage = TokenUsageTracker()
        var connecting: Task<ACPClient, Error>?
        var connectingClient: ACPClient?
        var pendingPermissions: [UUID: CheckedContinuation<String?, Never>] = [:]
        /// Without a reply: the question outlived its turn, and the agent no longer waits for it.
        var pendingQuestions: [UUID: (form: QuestionForm, reply: CheckedContinuation<QuestionReply, Never>?)] = [:]
        var asksInTurn: Bool { pendingQuestions.values.contains { $0.reply != nil } }
        /// Answers chosen but not sent yet, so showing another session does not lose them.
        var questionDrafts: [UUID: [FormAnswer]] = [:]
        var queued: [PendingTurn] = []
        var turnTask: Task<Void, Never>?
        var turnActive = false
        var stopRequested = false
        var replaySuppressed = false
        var exited = false
        var rawPermission: [String: Any]?
        var summaryForNextPrompt: String?
        var resumeWaiters: [CheckedContinuation<Error?, Never>] = []
        /// Root-relative paths that decide which `fileMatch` steering files the first prompt inlines.
        var contextPaths: [String] = []
    }

    let projectRoot: String
    public var projectRootPath: String { projectRoot }
    /// The self-hosted GitLab host from Settings: forge detection needs it when origin's host names neither GitHub nor GitLab.
    public var gitlabHost: String { settings.gitlabHost }
    private let store: SessionStore
    private var settings: AppSettings
    private var projectSettings: ProjectSettings
    private var profiles: [AgentProfile]
    private var runtimes: [UUID: Runtime] = [:]
    private var waiting: [UUID] = []
    private var isShutDown = false
    private var reservedBranches: Set<String> = []

    public init(projectRoot: String, store: SessionStore, settings: AppSettings,
                projectSettings: ProjectSettings, profiles: [AgentProfile]) {
        self.projectRoot = canonicalPath(projectRoot)
        self.store = store
        self.settings = settings
        self.projectSettings = projectSettings
        self.profiles = profiles
        var loaded = store.load()
        var repaired = false
        for i in loaded.indices {
            let rt = Runtime()
            rt.review = loaded[i].worktreeRemoved ? FileReview() : store.review(loaded[i].id)
            rt.undo = loaded[i].worktreeRemoved ? SavedUndo() : store.undo(loaded[i].id)
            rt.usage = TokenUsageTracker(snapshot: loaded[i].reportedTokens, total: loaded[i].tokenUsage ?? TokenUsage())
            if loaded[i].waitsUntil != nil { loaded[i].waitsUntil = nil; repaired = true }
            if loaded[i].status == .idle, !rt.review.pending.isEmpty { loaded[i].status = .doneUnreviewed; repaired = true }
            if loaded[i].status.isActive {
                loaded[i].status = rt.review.pending.isEmpty ? .idle : .doneUnreviewed
                loaded[i].interrupted = true
                repaired = true
            }
            if let round = loaded[i].pr?.round, round.phase == .running {
                // Moka quit while a review round waited for the agent: nothing will finish it now.
                loaded[i].pr?.round?.phase = .stopped
                loaded[i].pr?.attention = "Moka quit during review round \(round.number)."
                repaired = true
            }
            runtimes[loaded[i].id] = rt
        }
        sessions = loaded
        if repaired { store.save(sessions) }
        for (id, rt) in runtimes where rt.undo.running != nil {
            rt.settling = Task { [weak self] in await self?.closeUndo(id, rt) }
        }
    }

    // MARK: Queries

    /// True while an agent connection for the session is being established (test hook).
    func isConnecting(_ id: UUID) -> Bool { runtimes[id]?.connecting != nil }

    /// True while an agent client is connected for the session (test hook).
    func isLive(_ id: UUID) -> Bool { runtimes[id]?.client != nil }

    func isTranscriptLoaded(_ id: UUID) -> Bool { runtimes[id]?.transcriptLoaded == true }

    public func transcript(_ id: UUID) -> Transcript { ensureTranscript(id)?.transcript ?? Transcript() }

    @discardableResult
    private func ensureTranscript(_ id: UUID) -> Runtime? {
        guard let runtime = runtimes[id] else { return nil }
        if !runtime.transcriptLoaded {
            for event in store.transcriptEvents(session: id) { runtime.transcript.apply(event) }
            runtime.transcriptLoaded = true
        }
        return runtime
    }

    /// Number of prompts waiting behind the running turn (the last that many user items of the transcript).
    public func queuedCount(_ id: UUID) -> Int { runtimes[id]?.queued.filter { !$0.connectOnly && !$0.isGoOn }.count ?? 0 }

    private var extraProfiles: [AgentProfile] = []

    /// Registers an extra profile after creation (automation harness / tests); it survives `updateConfiguration`.
    public func addProfile(_ p: AgentProfile) {
        extraProfiles.removeAll { $0.id == p.id }
        extraProfiles.append(p)
        if let i = profiles.firstIndex(where: { $0.id == p.id }) { profiles[i] = p } else { profiles.append(p) }
    }

    /// Applies edited settings and profiles. Affects sessions started or connected from now on (and the run limit).
    /// The project's instructions switch (Settings › Agents); applies to first prompts sent from now on.
    public func setProjectInstructions(_ on: Bool) { projectSettings.projectInstructions = on }

    public func updateConfiguration(settings: AppSettings, profiles: [AgentProfile]) {
        self.settings = settings
        let extra = extraProfiles.filter { e in !profiles.contains { $0.id == e.id } }
        self.profiles = profiles + extra
        pump()
    }

    /// The agent's profile for a profile id (nil when it is no longer configured).
    public func profile(_ id: String) -> AgentProfile? { profiles.first { $0.id == id } }

    /// Modes the session's agent offers; empty before it first connects.
    public func modes(_ id: UUID) -> [(id: String, name: String)] { runtimes[id]?.client?.modes ?? runtimes[id]?.choices?.modes ?? [] }

    /// A read-only session (a flow's planner) cannot switch to a mode that lets the agent act without asking
    /// (bypass permissions, accept edits, full access, auto …): read-only relies on the agent asking first.
    public func isModeAllowed(_ id: UUID, modeID: String, name: String) -> Bool {
        guard sessions.first(where: { $0.id == id })?.readOnly == true else { return true }
        return !Self.isPermissiveMode(modeID) && !Self.isPermissiveMode(name)
    }

    nonisolated static func isPermissiveMode(_ text: String) -> Bool {
        let t = text.lowercased()
        return ["bypass", "accept", "full", "yolo", "danger", "auto", "never ask", "dontask"].contains { t.contains($0) }
    }
    /// The model / mode the agent reports (nil until it first connects or when it does not report them).
    public func currentModel(_ id: UUID) -> String? {
        guard let rt = runtimes[id] else { return nil }
        return rt.client == nil ? rt.choices?.model : rt.client?.currentModel
    }
    public func currentMode(_ id: UUID) -> String? {
        guard let rt = runtimes[id] else { return nil }
        return rt.client == nil ? rt.choices?.mode : rt.client?.currentMode
    }

    /// Whether the agent offers to shorten the conversation (`/compact`) and the session is at rest to do it.
    public func canCompact(_ id: UUID) -> Bool {
        runtimes[id]?.client?.commands.contains("compact") == true && status(id)?.isActive == false
    }

    /// Token counts the session's agent reported for its latest turn; nil when it reported none.
    public func turnUsage(_ id: UUID) -> TokenUsage? {
        guard let usage = runtimes[id]?.usage.turn, !usage.isEmpty else { return nil }
        return usage
    }

    /// Token counts the session's agent reported so far; nil when it never reported any.
    public func tokenUsage(_ id: UUID) -> TokenUsage? {
        guard let usage = sessions.first(where: { $0.id == id })?.tokenUsage, !usage.isEmpty else { return nil }
        return usage
    }

    /// Context-window occupancy the agent last reported; nil when it reported none.
    public func contextUsage(_ id: UUID) -> ContextUsage? { sessions.first(where: { $0.id == id })?.contextUsage }

    /// Session config options the ACP agent advertised; empty before it first connects.
    public func configOptions(_ id: UUID) -> [AgentConfigOption] { runtimes[id]?.client?.configOptions ?? runtimes[id]?.choices?.options ?? [] }

    /// Text of the last agent message after the last user prompt; nil when there is none.
    public func lastAgentReply(_ id: UUID) -> String? {
        var reply: String?
        for item in transcript(id).items {
            switch item {
            case .user: reply = nil
            case .agent(_, let t): reply = t
            default: break
            }
        }
        return reply
    }

    /// How many times the user (or the app) asked each session to stop; a review round compares it around its turn.
    public private(set) var stops: [UUID: Int] = [:]
    /// How many turns each session has ended; `awaitTurnEnd(_:since:)` compares it.
    public private(set) var turnsEnded: [UUID: Int] = [:]

    /// Text of the agent messages of the turn that starts at transcript item `start`: from the first prompt there to
    /// the next one, oldest first.
    public func agentReplies(_ id: UUID, from start: Int) -> [String] {
        let items = transcript(id).items
        var replies: [String] = []
        var prompts = 0
        for item in items.dropFirst(start) {
            switch item {
            case .user: prompts += 1; if prompts > 1 { return replies }
            case .agent(_, let t): if prompts == 1 { replies.append(t) }
            default: break
            }
        }
        return replies
    }

    /// Text of every agent message after the last user prompt, oldest first.
    public func agentReplies(_ id: UUID) -> [String] {
        var replies: [String] = []
        for item in transcript(id).items {
            switch item {
            case .user: replies = []
            case .agent(_, let t): replies.append(t)
            default: break
            }
        }
        return replies
    }

    /// Text of the last error recorded after the last user prompt (agent exit, refused prompt …); nil when none.
    public func lastError(_ id: UUID) -> String? {
        var error: String?
        for item in transcript(id).items {
            switch item {
            case .user: error = nil
            case .error(_, let t): error = t
            default: break
            }
        }
        return error
    }

    /// How the session's last turn ended; nil while one runs, or when it failed.
    public func turnEnd(_ id: UUID) -> StopReason? { sessions.first { $0.id == id }?.lastStop }

    /// Whether the agent did anything on the session's last prompt (a message, a thought, a tool call, a plan).
    public func hasWork(_ id: UUID) -> Bool {
        for item in transcript(id).items.reversed() {
            switch item {
            case .user: return false
            case .agent, .thought, .tool, .plan: return true
            default: continue
            }
        }
        return false
    }

    /// Without telling the observers: it always goes with a status change, which does.
    private func setTurnEnd(_ id: UUID, _ reason: StopReason?) {
        if let i = sessions.firstIndex(where: { $0.id == id }) { sessions[i].lastStop = reason }
    }

    /// Models the profile's agent advertised the last time a session of it connected; empty when never seen.
    public func advertisedModels(profileID: String) -> [AgentConfigChoice] {
        AgentModelCatalog.advertised(profileID: profileID)
    }

    private var modelLookups: [AgentProfile: Task<[AgentConfigChoice], Never>] = [:]
    private var profilesWithoutModels: Set<AgentProfile> = []

    /// Uses an ACP session with no prompt, transcript or worktree to obtain the profile's advertised model IDs.
    public func discoverModels(profileID: String) async -> [AgentConfigChoice] {
        let cached = advertisedModels(profileID: profileID)
        guard cached.isEmpty, !isShutDown, let profile = profile(profileID),
              !profilesWithoutModels.contains(profile) else { return cached }
        if let lookup = modelLookups[profile] { return await lookup.value }

        let lookup = Task<[AgentConfigChoice], Never> { @MainActor in
            defer { modelLookups[profile] = nil }
            let choices = await AgentModelCatalog.discover(profile: profile, cwd: projectRoot)
            guard !isShutDown, self.profile(profileID) == profile else { return [] }
            if choices.isEmpty { profilesWithoutModels.insert(profile) }
            return choices
        }
        modelLookups[profile] = lookup
        return await lookup.value
    }

    /// Switches the agent's mode; when its process ended, as soon as it connects again.
    public func setMode(_ id: UUID, _ modeId: String) async {
        guard let c = runtimes[id]?.client else {
            guard let name = runtimes[id]?.choices?.modes.first(where: { $0.id == modeId })?.name, isModeAllowed(id, modeID: modeId, name: name) else { return }
            runtimes[id]?.choices?.mode = modeId
            return changed(id)
        }
        if let name = c.modes.first(where: { $0.id == modeId })?.name, !isModeAllowed(id, modeID: modeId, name: name) { return }
        try? await c.setMode(modeId)
    }

    /// The model an ACP session should use from its next connect on, also when the agent restores the session with
    /// `session/load` (e.g. after a relaunch, where the start's `acpModel` is gone). Ignored when not advertised.
    public func setPreferredModel(_ id: UUID, _ model: String) {
        guard let rt = runtimes[id] else { return }
        rt.acpModel = model
        rt.forceAcpModel = true
    }

    /// Changes one agent-advertised session setting, such as model or thinking effort.
    public func setConfigOption(_ id: UUID, configID: String, value: String) async {
        guard let c = runtimes[id]?.client else {
            guard let i = runtimes[id]?.choices?.options.firstIndex(where: { $0.id == configID }) else { return }
            runtimes[id]?.choices?.options[i].currentValue = value
            return changed(id)
        }
        do {
            try await c.setConfigOption(id: configID, value: value)
        } catch {
            record(id, .error(text: "Could not change \(configID): \(error.localizedDescription)"))
        }
    }

    // MARK: Start

    /// A session that works directly in the project checkout (no worktree of its own, branch == the project's branch).
    /// Credential-like files Moka copies into new worktrees; Finish never commits them.
    public var worktreeCopyFiles: [String] { projectSettings.worktreeCopyFiles }

    /// The credential files Moka copied into this session's worktree (exact list; patterns only for old records).
    public func copiedFiles(_ rec: AgentSessionRecord) -> CopiedFileSet {
        // In place nothing was copied, but the user's own .env/auth.json must still stay out of review.json: patterns apply.
        CopiedFileSet(paths: isInPlace(rec) ? nil : rec.copiedPaths, patterns: projectSettings.worktreeCopyFiles)
    }

    public func isInPlace(_ rec: AgentSessionRecord) -> Bool {
        canonicalPath(rec.worktreePath) == canonicalPath(projectRoot) || rec.branch == rec.baseBranch
    }

    /// Opens a persistent chat in the host's session store. Launches the agent on the first message.
    public func conversation(title: String, profileID: String) throws -> UUID {
        guard !isShutDown else { throw SessionManagerError.failed("Session manager was shut down") }
        guard profile(profileID) != nil else { throw SessionManagerError.unknownProfile(profileID) }
        if let existing = sessions.first(where: { $0.conversationOnly == true && $0.profileID == profileID }) {
            return existing.id
        }
        try FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        var record = AgentSessionRecord(title: title, profileID: profileID, worktreePath: projectRoot,
                                       branch: "", baseBranch: "", status: .idle)
        record.conversationOnly = true
        record.readOnly = true
        runtimes[record.id] = Runtime()
        sessions.append(record)
        persist()
        changed(record.id)
        return record.id
    }

    /// A new read-only conversation in the project root, one per call (unlike `conversation(title:profileID:)`, which
    /// reuses one). `model` and `effort` are applied before the first prompt, as a draft's model is; with no prompt the
    /// attachments wait in the composer.
    @discardableResult
    public func startConversation(title: String, profileID: String, model: String?, effort: String?, prompt: String,
                                  attachments: [Attachment]) throws -> UUID {
        guard !isShutDown else { throw SessionManagerError.failed("Session manager was shut down") }
        guard profile(profileID) != nil else { throw SessionManagerError.unknownProfile(profileID) }
        try FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        let sendsNow = !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        var record = AgentSessionRecord(title: Self.makeTitle(title, prompt: prompt), profileID: profileID, worktreePath: projectRoot,
                                        branch: "", baseBranch: "", status: .idle)
        record.conversationOnly = true
        record.readOnly = true
        if !sendsNow, title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { record.firstMessageTitle = .useMessage }
        let rt = Runtime()
        rt.acpModel = model
        rt.acpEffort = effort
        runtimes[record.id] = rt
        sessions.append(record)
        if !sendsNow, !attachments.isEmpty { setDraft(record.id, Draft(text: "", attachments: attachments.map { ($0.label, $0.block) })) }
        persist()
        changed(record.id)
        if sendsNow { enqueue(record.id, prompt: prompt, attachments: attachments.map(\.block)) }
        return record.id
    }

    public func start(title: String?, prompt: String, attachments: [ContentBlock], profileID: String,
                      isolate: Bool = true, inPlaceRoot: String? = nil, taskOrigin: TaskOrigin? = nil,
                      origin: SessionOrigin = .agents,
                      branchTitle: String? = nil,
                      readOnly: Bool = false, acpModel: String? = nil, baseCommit: String? = nil,
                      initialDraft: Draft? = nil, attachmentNames: [String]? = nil,
                      contextPaths: [String] = []) async throws -> UUID {
        guard profiles.contains(where: { $0.id == profileID }) else { throw SessionManagerError.unknownProfile(profileID) }
        guard let repo = await GitRepository.discover(path: projectRoot) else { throw SessionManagerError.notAGitRepository(projectRoot) }
        let resolvedTitle = Self.makeTitle(title, prompt: prompt)
        // Where the agent works when not isolated: the worktree the user is viewing (default: the project root).
        let root = (!isolate ? inPlaceRoot.map(canonicalPath) : nil) ?? projectRoot
        guard FileManager.default.fileExists(atPath: root) else { throw SessionManagerError.failed("The worktree \(root) does not exist.") }
        var base = await GitOperations(root: root).currentBranch() ?? "HEAD"
        if base == "HEAD",
           let sha = try? await Shell.output("git", ["rev-parse", "HEAD"], cwd: root) {
            let t = sha.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { base = t }
        }
        let worktree: String
        let branch: String
        var startCommit: String?
        if isolate {
            let local = Set((try? await repo.localBranches()) ?? [])
            // No suspension between computing the name and reserving it, so concurrent starts cannot collide.
            let existing = local.union(sessions.map(\.branch)).union(reservedBranches)
            branch = BranchNaming.branch(for: branchTitle ?? resolvedTitle, existing: existing)
            reservedBranches.insert(branch)
            defer { reservedBranches.remove(branch) }
            // `baseCommit` only moves the branch's starting point; the session still targets `base` when finished.
            let w = try await repo.createWorktree(WorktreeCreateRequest(mode: .newBranch(name: branch, base: baseCommit ?? base), path: nil),
                                                  settings: projectSettings)
            worktree = canonicalPath(w.path)
            startCommit = (try? await Shell.output("git", ["rev-parse", "HEAD"], cwd: worktree))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            worktree = root
            branch = base
        }
        guard !isShutDown else { throw SessionManagerError.failed("Session manager was shut down") }
        var rec = AgentSessionRecord(title: resolvedTitle, profileID: profileID, worktreePath: worktree,
                                     branch: branch, baseBranch: base, status: .starting)
        if let startCommit, !startCommit.isEmpty { rec.baseCommit = startCommit }
        if let initialDraft {
            let unnamed = title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
            rec.firstMessageTitle = unnamed ? .useMessage : .keepName
            setDraft(rec.id, initialDraft)
        }
        rec.taskOrigin = taskOrigin
        rec.startedFrom = origin
        if readOnly { rec.readOnly = true }
        rec.instructionsPending = true
        let runtime = Runtime()
        runtime.contextPaths = contextPaths
        runtime.acpModel = acpModel
        runtimes[rec.id] = runtime
        sessions.append(rec)
        persist()
        changed(rec.id)
        if isolate { await prepareWorktree(rec.id, repo: repo, path: worktree) }
        // Stop, delete or shutdown may have happened while the setup command ran.
        guard let rt = runtimes[rec.id] else { return rec.id }
        if initialDraft != nil {
            if !rt.stopRequested && !isShutDown { setStatus(rec.id, .idle) }
            return rec.id
        }
        guard !isShutDown else {
            record(rec.id, .user(text: prompt, attachments: attachmentNames ?? attachments.map(Self.attachmentName)))
            return rec.id
        }
        if rt.stopRequested {
            record(rec.id, .user(text: prompt, attachments: attachmentNames ?? attachments.map(Self.attachmentName)))
            return rec.id
        }
        enqueue(rec.id, prompt: prompt, attachments: attachments, names: attachmentNames)
        return rec.id
    }

    /// Brings a Claude Code CLI session into Moka: an in-place session (no worktree) on the directory and branch it ran on,
    /// whose transcript is seeded from `events`. The agent resumes lazily via `session/load` (or the summary prompt when the
    /// agent cannot load sessions) on the first message or `resume`.
    public func adoptExternal(_ ext: ExternalSession, events: [TranscriptEvent], profileID: String = "claude") async throws -> UUID {
        guard profiles.contains(where: { $0.id == profileID }) else { throw SessionManagerError.unknownProfile(profileID) }
        if let existing = sessions.first(where: { $0.agentSessionID == ext.id }) { return existing.id }
        let dir = ext.cwd.isEmpty ? projectRoot : canonicalPath(ext.cwd)
        guard FileManager.default.fileExists(atPath: dir) else { throw SessionManagerError.failed("The directory \(dir) does not exist.") }
        var base = await GitOperations(root: dir).currentBranch() ?? "HEAD"
        if base == "HEAD", let sha = try? await Shell.output("git", ["rev-parse", "HEAD"], cwd: dir) {
            let t = sha.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { base = t }
        }
        guard !isShutDown else { throw SessionManagerError.failed("Session manager was shut down") }
        if let existing = sessions.first(where: { $0.agentSessionID == ext.id }) { return existing.id }
        var rec = AgentSessionRecord(title: ext.title, profileID: profileID, worktreePath: dir, branch: base, baseBranch: base,
                                     createdAt: ext.lastActivity, status: .idle, agentSessionID: ext.id)
        rec.lastActivity = ext.lastActivity
        let rt = Runtime()
        runtimes[rec.id] = rt
        sessions.append(rec)
        persist()
        ensureTranscript(rec.id)
        for e in events { rt.transcript.apply(e); store.appendTranscript(e.data(), session: rec.id) }
        if let i = sessions.firstIndex(where: { $0.id == rec.id }) { sessions[i].lastActivity = ext.lastActivity }
        persist()
        changed(rec.id)
        return rec.id
    }

    private static func makeTitle(_ title: String?, prompt: String) -> String {
        let explicit = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let source = explicit.isEmpty ? prompt : explicit
        let first = source.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let trimmed = first.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "New session" : String(trimmed.prefix(80))
    }

    private func prepareWorktree(_ id: UUID, repo: GitRepository, path: String) async {
        do {
            let copied = try repo.copyUntrackedFiles(projectSettings.worktreeCopyFiles, to: path)
            let hashed = await Finisher.hashCopies(copied, root: path)
            mutate(id, save: true, touch: false) { $0.copiedPaths = copied; $0.copiedBlobs = hashed.blobs; $0.copiedUnhashable = hashed.unhashable }
        } catch { record(id, .error(text: "Copying files into the worktree failed: \(error.localizedDescription)")) }
        guard let cmd = projectSettings.worktreeSetupCommand?.trimmingCharacters(in: .whitespacesAndNewlines), !cmd.isEmpty else { return }
        do {
            let r = try await runSetupCommand(cmd, in: path)
            if !r.succeeded {
                let out = (r.stderr.isEmpty ? r.stdout : r.stderr + "\n" + r.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
                record(id, .error(text: "Setup command failed (exit \(r.exitCode)): \(String(out.suffix(2000)))"))
            }
        } catch {
            record(id, .error(text: "Setup command failed: \(error.localizedDescription)"))
        }
    }

    // MARK: Turns and queue

    /// `names`: how the transcript lists the attachments (a chip's `Cart.php:40–58`); nil derives them from the blocks.
    public func send(_ id: UUID, prompt: String, attachments: [ContentBlock], names: [String]? = nil) async {
        guard let rec = sessions.first(where: { $0.id == id }), !isShutDown else { return }
        if rec.worktreeRemoved {
            record(id, .error(text: "This session's worktree was removed; start a new session to continue."))
            return
        }
        if let titlePolicy = rec.firstMessageTitle {
            mutate(id, save: true) { record in
                if titlePolicy == .useMessage { record.title = Self.makeTitle(nil, prompt: prompt) }
                record.firstMessageTitle = nil
            }
        }
        // A message in place of an answer.
        if let rt = runtimes[id] {
            for (q, p) in rt.pendingQuestions where p.reply == nil { closeQuestion(id, q, .cancelled, .withdraw) }
        }
        enqueue(id, prompt: prompt, attachments: attachments, names: names)
    }

    private func enqueue(_ id: UUID, prompt: String, attachments: [ContentBlock], names: [String]? = nil) {
        guard let rt = runtimes[id], sessions.first(where: { $0.id == id })?.worktreeRemoved != true else { return }
        let names = names ?? attachments.map(Self.attachmentName)
        let block = firstPromptInstructions(id, rt, prompt: prompt, attachments: attachments)
        if let block { record(id, .instructions(text: block.text, files: block.files)) }
        record(id, .user(text: prompt, attachments: names))
        rt.queued.append(PendingTurn(text: prompt, attachments: attachments, instructions: block?.text))
        if !rt.turnActive {
            if let s = status(id), !s.isActive || s == .starting { setStatus(id, .starting) }
            if !waiting.contains(id) { waiting.append(id) }
        }
        pump()
    }

    /// The block for a session's first non-empty prompt, if it is still owed one; clears the flag either way.
    private func firstPromptInstructions(_ id: UUID, _ rt: Runtime, prompt: String,
                                         attachments: [ContentBlock]) -> InjectedInstructions? {
        guard !prompt.isEmpty, let rec = sessions.first(where: { $0.id == id }), rec.instructionsPending == true else { return nil }
        mutate(id, save: true) { $0.instructionsPending = false }
        guard projectSettings.projectInstructions else { return nil }
        let native = profile(rec.profileID)?.effectiveNativeInstructions ?? .builtIn(for: rec.profileID)
        let root = canonicalPath(rec.worktreePath)
        var paths = rt.contextPaths
        for a in attachments {
            let uri: String
            switch a {
            case .resource(let u, _, _), .resourceLink(let u, _): uri = u
            case .text: continue
            }
            guard let url = URL(string: uri), url.isFileURL else { continue }
            let path = canonicalPath(url.path)
            if path.hasPrefix(root + "/") { paths.append(String(path.dropFirst(root.count + 1))) }
        }
        return ProjectInstructions.block(ProjectInstructions.scan(root: rec.worktreePath), native: native, contextPaths: paths)
    }

    /// The project-instructions block recorded for the session, if one was sent.
    public func instructions(_ id: UUID) -> InjectedInstructions? {
        for item in transcript(id).items {
            if case .instructions(_, let text, let files) = item { return InjectedInstructions(text: text, files: files) }
        }
        return nil
    }

    private static func attachmentName(_ b: ContentBlock) -> String {
        switch b {
        case .text(let t): return String(t.prefix(40))
        case .resourceLink(_, let name): return name
        case .resource(let uri, _, _): return (uri as NSString).lastPathComponent
        }
    }

    private func isBusy(_ s: SessionStatus) -> Bool { s == .working || s.waitsInTurn }

    private func pump() {
        guard !isShutDown else { return }
        let limit = max(1, settings.maxConcurrentAgents)
        // Connecting (resume) jobs hold a slot too: each one starts an agent process.
        func occupied() -> Int { sessions.filter { isBusy($0.status) || runtimes[$0.id]?.turnActive == true }.count }
        while let next = waiting.firstIndex(where: { runtimes[$0]?.undoing != true }), occupied() < limit {
            let id = waiting.remove(at: next)
            guard let rt = runtimes[id], !rt.turnActive, !rt.queued.isEmpty else { continue }
            launchTurn(id, rt)
        }
    }

    private func launchTurn(_ id: UUID, _ rt: Runtime) {
        var turn = rt.queued.removeFirst()
        rt.turnActive = true
        rt.stopRequested = false
        rt.usage.beginTurn()
        rt.limitWait?.cancel()
        rt.limitWait = nil
        rt.unbegun = nil
        if let rec = sessions.first(where: { $0.id == id }), rec.waitsUntil != nil || rec.limitResetsAt != nil {
            mutate(id, save: true, touch: false) { $0.waitsUntil = nil; $0.limitResetsAt = nil }
        }
        if !turn.connectOnly {
            setStatus(id, nextStatus(status(id) ?? .idle, .promptSent, hasChanges: false))
            setTurnEnd(id, nil)
        }
        rt.turnTask = Task { [weak self] in
            guard let self else { return }
            await self.runTurn(id, rt, &turn)
        }
    }

    private func resolveResumeWaiters(_ rt: Runtime, _ error: Error?) {
        let w = rt.resumeWaiters
        rt.resumeWaiters = []
        for c in w { c.resume(returning: error) }
    }

    private func runConnectOnly(_ id: UUID, _ rt: Runtime) async {
        var failure: Error?
        if !rt.stopRequested {
            do {
                let hadSession = sessions.first { $0.id == id }?.agentSessionID != nil
                let client = try await ensureClient(id)
                if hadSession, !client.supportsLoad, let s = rt.summaryForNextPrompt, !isShutDown {
                    rt.summaryForNextPrompt = nil
                    rt.queued.append(PendingTurn(text: s, attachments: []))
                }
            } catch { failure = error }
        }
        resolveResumeWaiters(rt, failure)
        guard !isShutDown else { return }
        endTurn(id, rt)
    }

    private func runTurn(_ id: UUID, _ rt: Runtime, _ turn: inout PendingTurn) async {
        if turn.connectOnly { await runConnectOnly(id, rt); return }
        // The first prompt's instructions count as sent only once the prompt reaches the agent; a turn that
        // fails or is stopped before that leaves them for the next prompt, restored before the turn reports its end.
        // In the runtime, not a local: an agent exit can fail the session before this turn sees its error, and
        // handleExit keeps them first.
        rt.instructionsInFlight = turn.instructions != nil
        func keepInstructions() { if rt.instructionsInFlight { rt.instructionsInFlight = false; restoreInstructions(id) } }
        defer { keepInstructions() }
        var summary: String?
        var news: String?
        var toldNews = false
        var failure: AgentFailure?
        var retries = 0
        let goesOn = turn.isGoOn
        while true {
            do {
                if rt.stopRequested { keepInstructions(); await finishTurn(id, rt, .cancelled); return }
                let client = try await ensureClient(id)
                guard !isShutDown else { return }
                if rt.stopRequested { keepInstructions(); await finishTurn(id, rt, .cancelled); return }
                if let s = rt.summaryForNextPrompt { summary = s; rt.summaryForNextPrompt = nil }
                if rt.turnStart == nil {
                    async let opened: Void = openUndo(id, rt, goesOn: goesOn)
                    await refreshReview(id)
                    await opened
                    rt.turnStart = rt.review.pending.mapValues(\.version)
                    news = rt.undo.last?.news
                }
                guard !isShutDown else { return }
                if rt.stopRequested { keepInstructions(); await finishTurn(id, rt, .cancelled); return }
                rt.instructionsInFlight = false
                var blocks: [ContentBlock]
                if let failure, hasWork(id) {
                    blocks = [.text([summary, Self.goOn(after: failure)].compactMap { $0 }.joined(separator: "\n\n"))]
                } else {
                    blocks = [.text([turn.instructions, summary, news, turn.text].compactMap { $0 }.joined(separator: "\n\n"))] + turn.attachments
                }
                if news != nil, !toldNews { rt.undo.last?.toldUndone.toggle(); toldNews = true }
                let reason = try await client.prompt(blocks)
                guard !isShutDown else { return }
                await finishTurn(id, rt, reason)
                return
            } catch {
                guard !isShutDown else { return }
                if rt.stopRequested { keepInstructions(); await finishTurn(id, rt, .cancelled); return }
                let f = AgentFailure(error)
                let tries = f.kind == .transient ? retryDelays.count : f.isUnexplained ? min(1, retryDelays.count) : 0
                if !rt.exited, retries < tries {
                    let delay = retryDelays[retries]
                    retries += 1
                    failure = f
                    record(id, .note(text: Self.sentence(f.message) + " Trying again" + (tries > 1 ? " (\(retries) of \(tries))" : "") + "."))
                    if await pause(delay, rt) { continue }
                    guard !isShutDown else { return }
                    keepInstructions()
                    await finishTurn(id, rt, .cancelled)
                    return
                }
                keepInstructions()
                if !hasWork(id) {   // the agent never took it in
                    if let summary { rt.summaryForNextPrompt = summary }
                    if toldNews { rt.undo.last?.toldUndone.toggle() }
                }
                if f.kind == .usageLimit, await breakOff(id, rt, f, turn: turn) { return }
                await failTurn(id, rt, f)
                return
            }
        }
    }

    /// Seconds before each new try of a turn that a passing problem broke off.
    var retryDelays: [Double] = [3, 15, 45]
    /// A usage limit that resets later than this is not waited for.
    static let longestLimitWait: TimeInterval = 6 * 3600
    /// Kept clear of the moment the limit resets, as the agent and this Mac may not agree on it.
    var limitMargin: TimeInterval = 60

    /// Waits before a turn is tried again; false when the session was cancelled or stopped meanwhile.
    private func pause(_ seconds: Double, _ rt: Runtime) async -> Bool {
        let wait = Task { (try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))) != nil }
        rt.retryPause = wait
        let slept = await wait.value
        rt.retryPause = nil
        return slept && !rt.stopRequested && !isShutDown
    }

    /// What Moka tells an agent whose turn broke off after it had begun the work.
    private static func goOn(after failure: AgentFailure) -> String {
        "Your last turn was cut off by an error, not by the user (\(failure.message)). Go on from where you were; keep the work "
            + "that is already done."
    }

    private static func sentence(_ text: String) -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasSuffix(".") || t.hasSuffix("!") || t.hasSuffix("?") ? t : t + "."
    }

    private func failTurn(_ id: UUID, _ rt: Runtime, _ failure: AgentFailure) async {
        if failure.message.contains("agent exited") {
            // The exit callback carries stderr; give it a moment to land before reporting.
            for _ in 0..<100 where !rt.exited { try? await Task.sleep(nanoseconds: 20_000_000) }
        }
        if !rt.exited {
            answerAllPending(id, rt)
            record(id, .error(text: failure.message))
            letGo(rt)?.stop()
            setStatus(id, nextStatus(status(id) ?? .failed, .processExited, hasChanges: false))
            if status(id) != .failed { setStatus(id, .failed) }
        }
        rt.limitWaits = 0
        await settleFiles(id, rt)
        endTurn(id, rt)
    }

    // MARK: Undoing a turn

    /// The turn that can be undone or redone now: the last one that changed files, while nothing works on them.
    func turnUndo(_ id: UUID) -> TurnUndo? {
        guard let rt = runtimes[id], let rec = sessions.first(where: { $0.id == id }), tracksUndo(rec), let undo = rt.undo.last,
              rt.undo.running == nil, !rt.undoing, !rt.turnActive, rt.queued.isEmpty, !rec.status.isActive,
              rec.pr?.round?.phase != .running, rec.pr?.round?.phase != .ready,   // its fixes are about to be pushed
              !sessions.contains(where: { $0.id != id && $0.worktreePath == rec.worktreePath && $0.status.isActive }) else { return nil }
        return undo
    }

    /// What `undoTurn` would do now.
    func planUndo(_ id: UUID) async throws -> CheckoutMarks.Plan {
        guard let undo = turnUndo(id), let after = undo.after, let marks = marks(id, undo) else { throw Self.nothingToUndo }
        return undo.undone ? try await marks.plan(from: undo.before, to: after) : try await marks.plan(from: after, to: undo.before)
    }

    /// Puts the project's files back as they were before the last turn that changed them or, when that is done, as the
    /// turn had left them. Files that changed since are kept, except those in `overwriting`.
    func undoTurn(_ id: UUID, overwriting: Set<String> = []) async throws {
        guard var undo = turnUndo(id), let after = undo.after, let marks = marks(id, undo), let rt = runtimes[id] else { throw Self.nothingToUndo }
        rt.undoing = true
        changed(id)
        defer { rt.undoing = false; changed(id); pump() }
        let plan = undo.undone ? try await marks.plan(from: undo.before, to: after) : try await marks.plan(from: after, to: undo.before)
        guard !plan.files.isEmpty || plan.changedSince.contains(where: overwriting.contains) else {
            throw SessionManagerError.failed(plan.changedSince.isEmpty ? "The files are already as they were. Nothing was changed."
                                                                       : "\(TurnUndo.list(plan.changedSince)) changed since. Nothing was changed.")
        }
        let done = try await marks.move(plan, overwriting: overwriting)
        guard !isShutDown, runtimes[id] === rt else { return }
        (undo.before, undo.after) = undo.undone ? (done.now, done.result) : (done.result, done.now)
        undo.undone.toggle()
        rt.undo.last = undo
        store.saveUndo(rt.undo, id)
        record(id, .note(text: TurnUndo.note(undone: undo.undone, done)))
        if !done.failures.isEmpty { record(id, .error(text: "Not put back:\n" + done.failures.joined(separator: "\n"))) }
        await refreshReview(id)
        await refreshDiffStat(id)
    }

    private static var nothingToUndo: SessionManagerError { .failed("There is no turn to undo now.") }

    /// A run decides what becomes of its steps' files, and a session that cannot write has nothing to undo.
    private func tracksUndo(_ rec: AgentSessionRecord) -> Bool {
        rec.origin == .agents && rec.conversationOnly != true && rec.readOnly != true && !rec.worktreeRemoved
    }

    private func marks(_ id: UUID, _ undo: TurnUndo) -> CheckoutMarks? {
        sessions.first { $0.id == id }.map {
            CheckoutMarks(root: $0.worktreePath, objects: store.undoFolder(id).appendingPathComponent(undo.id.uuidString).path,
                          excluding: copiedFiles($0))
        }
    }

    /// Marks the files before a turn. One that goes on with the turn a usage limit broke off belongs to it, unless the
    /// files changed in between.
    private func openUndo(_ id: UUID, _ rt: Runtime, goesOn: Bool) async {
        await rt.settling?.value
        guard let rec = sessions.first(where: { $0.id == id }), tracksUndo(rec) else { return }
        let last = rt.undo.last
        if goesOn, var turn = last, !turn.undone, let after = turn.after, let marks = marks(id, turn), (try? await marks.mark()) == after {
            turn.after = nil
            rt.undo.running = turn
        } else {
            let messages = transcript(id).items.reduce(0) { if case .user = $1 { return $0 + 1 } else { return $0 } }
            var turn = TurnUndo(message: messages - queuedCount(id), before: FilesMark(tree: "", head: "", branch: ""))
            if let mark = try? await marks(id, turn)?.mark() {
                turn.before = mark
                rt.undo.running = turn
            } else { rt.undo = SavedUndo() }   // nobody could tell this turn's changes from those before it
        }
        guard !isShutDown, runtimes[id] === rt else { return }
        store.saveUndo(rt.undo, id)
    }

    /// Marks the files after a turn. One that changed none leaves the turn before it to undo.
    private func closeUndo(_ id: UUID, _ rt: Runtime) async {
        guard var turn = rt.undo.running, let marks = marks(id, turn) else { return }
        var last: TurnUndo?
        if let after = try? await marks.mark(), after.branch == turn.before.branch, let files = try? await marks.changes(from: turn.before, to: after) {
            turn.after = after
            turn.files = files
            last = files.isEmpty ? rt.undo.last : turn
        }
        guard !isShutDown, runtimes[id] === rt else { return }   // looked at again after a relaunch
        rt.undo = SavedUndo(last: last)
        store.saveUndo(rt.undo, id)
        changed(id)
    }

    private func dropUndo(_ id: UUID) {
        guard let rt = runtimes[id], rt.undo != SavedUndo() else { return }
        rt.undo = SavedUndo()
        store.saveUndo(rt.undo, id)
    }

    /// What a turn left in the files: for the review, and to undo it.
    private func settleFiles(_ id: UUID, _ rt: Runtime) async {
        async let closed: Void = closeUndo(id, rt)
        await updateReview(id, start: rt.turnStart)
        await closed
    }

    // MARK: Usage limits

    /// The account's limit broke off the turn. A workflow's step waits for the reset and goes on by itself, as its run
    /// is meant to work alone; any other session fails, and the user may have it go on then (`goOnAfterLimit`). False
    /// when there is nothing to wait for.
    private func breakOff(_ id: UUID, _ rt: Runtime, _ failure: AgentFailure, turn: PendingTurn) async -> Bool {
        guard let reset = failure.resetsAt, reset.timeIntervalSinceNow < Self.longestLimitWait else { return false }
        rt.unbegun = hasWork(id) ? nil : turn
        guard sessions.first(where: { $0.id == id })?.origin == .workflow, rt.limitWaits < 2 else {
            // Before the status; a turn that starts from now on (a queued message) clears it again.
            mutate(id, save: true, touch: false) { $0.limitResetsAt = reset }
            await failTurn(id, rt, failure)
            return true
        }
        rt.limitWaits += 1
        answerAllPending(id, rt)
        record(id, .note(text: Self.sentence(failure.message)))
        await settleFiles(id, rt)
        waitForLimit(id, rt, reset: reset)
        endTurn(id, rt)
        return true
    }

    /// Goes on with the turn a usage limit broke off as soon as the limit resets (`limitResetsAt`).
    public func goOnAfterLimit(_ id: UUID) {
        guard let rt = runtimes[id], let rec = sessions.first(where: { $0.id == id }), let reset = rec.limitResetsAt,
              !rec.worktreeRemoved, !rt.turnActive, rt.queued.isEmpty, !isShutDown else { return }
        waitForLimit(id, rt, reset: reset)
    }

    private func waitForLimit(_ id: UUID, _ rt: Runtime, reset: Date) {
        let until = max(reset, Date()).addingTimeInterval(limitMargin)
        // They go with the turn again, not with the next prompt.
        if rt.unbegun?.instructions != nil { mutate(id, save: true, touch: false) { $0.instructionsPending = false } }
        rt.queued.insert(rt.unbegun ?? PendingTurn(text: "The usage limit that cut off your last turn has reset. Go on from where you were; "
                                                    + "keep the work that is already done.", attachments: [], isGoOn: true), at: 0)
        rt.limitWait?.cancel()
        rt.limitWait = Task { [weak self, weak rt] in
            // In short steps: the Mac may sleep meanwhile.
            while Date() < until {
                guard (try? await Task.sleep(nanoseconds: UInt64(min(20, max(0.01, until.timeIntervalSinceNow)) * 1_000_000_000))) != nil else { return }
            }
            guard let self, let rt, !Task.isCancelled, !self.isShutDown else { return }
            rt.limitWait = nil
            if !self.waiting.contains(id) { self.waiting.append(id) }
            self.pump()
        }
        record(id, .note(text: "Moka goes on by itself at \(until.formatted(date: .omitted, time: .shortened)). Stop the session to call it off."))
        mutate(id, save: true) { $0.waitsUntil = until; $0.limitResetsAt = nil }
        setStatus(id, .starting)
    }

    private func finishTurn(_ id: UUID, _ rt: Runtime, _ reason: StopReason) async {
        // Before anything else: an answer given from now on must not reach the agent outside a turn.
        if reason == .end_turn { releaseQuestions(rt) }
        await settleFiles(id, rt)
        if reason == .end_turn { releaseQuestions(rt) }
        let changes = !rt.review.pending.isEmpty
        answerAllPending(id, rt)
        if let cur = status(id) {
            var next = nextStatus(cur.waitsInTurn ? .working : cur, .turnEnded(reason), hasChanges: changes)
            if changes && next == .idle { next = .doneUnreviewed }
            if cur == .failed || cur == .done { next = cur }
            // A reply that ends on a question waits for the user (who gets the badge and a notification). Not for a
            // workflow step: its run decides what follows a turn.
            if reason == .end_turn, next == .idle || next == .doneUnreviewed,
               sessions.first(where: { $0.id == id })?.origin != .workflow,
               let reply = lastAgentReply(id), replyAsksUser(reply) {
                next = .needsInput
            }
            if next == .idle || next == .doneUnreviewed, !rt.pendingQuestions.isEmpty { next = .needsInput }
            switch reason {
            case .max_tokens, .max_turn_requests:
                // A workflow step is told to go on by its run.
                let isStep = sessions.first { $0.id == id }?.origin == .workflow
                record(id, .note(text: "The agent reached its limit for one turn before it finished." + (isStep ? "" : " Tell it to go on.")))
            case .refusal: record(id, .note(text: "The agent declined to go on."))
            case .end_turn, .cancelled: rt.limitWaits = 0
            }
            setTurnEnd(id, reason) // before the status: whoever sees the turn over can ask how it ended
            setStatus(id, next)
        }
        mutate(id) { r in
            if r.status == .doneUnreviewed || r.status == .idle || r.status == .needsInput { r.unread = true }
            if r.status == .doneUnreviewed || (r.status == .needsInput && changes) { r.reviewed = false }
        }
        if rt.stopRequested { letGo(rt)?.stop() }
        endTurn(id, rt)
        await refreshDiffStat(id)
    }

    private func endTurn(_ id: UUID, _ rt: Runtime) {
        turnsEnded[id, default: 0] += 1
        rt.turnStart = nil
        rt.turnActive = false
        rt.stopRequested = false
        rt.turnTask = nil
        if !rt.queued.isEmpty, rt.limitWait == nil, !waiting.contains(id) { waiting.append(id) }
        pump()
    }

    /// Takes the agent's process away from the session, which keeps what the user had chosen for it.
    private func letGo(_ rt: Runtime) -> ACPClient? {
        guard let client = rt.client else { return nil }
        rt.choices = Choices(modes: client.modes, mode: client.currentMode, options: client.configOptions, model: client.currentModel)
        rt.client = nil
        return client
    }

    /// Gives a new process what the user had chosen in the last one, where it offers it and starts out different.
    private func restore(_ choices: Choices, to client: ACPClient) async {
        for old in choices.options {
            guard let now = client.configOptions.first(where: { $0.id == old.id }), now.currentValue != old.currentValue,
                  now.options.contains(where: { $0.value == old.currentValue }) else { continue }
            try? await client.setConfigOption(id: old.id, value: old.currentValue)
        }
        if let mode = choices.mode, client.currentMode != mode, client.modes.contains(where: { $0.id == mode }) {
            try? await client.setMode(mode)
        }
    }

    // MARK: Client management

    private func ensureClient(_ id: UUID) async throws -> ACPClient {
        guard let rt = runtimes[id] else { throw SessionManagerError.unknownSession }
        if let c = rt.client { return c }
        if let t = rt.connecting { return try await t.value }
        let task = Task { [self] in try await connect(id, rt) }
        rt.connecting = task
        defer { if rt.connecting == task { rt.connecting = nil } }
        return try await task.value
    }

    private func connect(_ id: UUID, _ rt: Runtime) async throws -> ACPClient {
        guard let rec = sessions.first(where: { $0.id == id }) else { throw SessionManagerError.unknownSession }
        guard let profile = profiles.first(where: { $0.id == rec.profileID }) else { throw SessionManagerError.unknownProfile(rec.profileID) }
        let client = ACPClient(profile: profile, cwd: rec.worktreePath)
        client.readOnly = rec.readOnly ?? false
        rt.exited = false
        client.readFile = { [weak self] p in self?.fileProvider?(p) }
        client.writeFile = { [weak self] p, _ in self?.fileWritten?(p) }
        client.onRawUpdate = { [weak self, weak rt] raw in
            guard let self, let rt else { return }
            if raw["sessionUpdate"] as? String == "usage_update", case .usage(let report) = SessionUpdate.parse(raw) {
                self.applyUsage(report, id: id, rt: rt, counting: !rt.replaySuppressed)
            }
            guard !rt.replaySuppressed else { return }
            self.record(id, .update(raw))
        }
        client.onTurnUsage = { [weak self, weak rt] counts in
            guard let self, let rt else { return }
            rt.usage.apply(turn: counts)
            self.mutate(id, save: true, touch: false) { $0.tokenUsage = rt.usage.total }
        }
        client.onConfigOptionsChanged = { [weak self] _ in self?.changed(id) }
        client.onRawPermission = { [weak rt] raw in rt?.rawPermission = raw }
        client.onPermission = { [weak self, weak rt] req in
            guard let self, let rt else { return nil }
            return await self.requestPermission(id, rt, req)
        }
        // A workflow's steps ask through the run's own question page, and nobody watches a flow's sessions.
        if rec.origin == .agents, !client.readOnly {
            client.onQuestion = { [weak self, weak rt] form, params in
                guard let self, let rt else { return .cancel }
                return await self.ask(id, rt, form, params)
            }
        }
        client.onExit = { [weak self, weak rt, weak client] msg in
            guard let self, let rt, let client, rt.client === client || rt.connectingClient === client else { return }
            self.handleExit(id, rt, msg)
        }
        // A read-only session refuses such calls: they can run the project's own programs.
        let servers = client.readOnly ? [] : mcpServers?(rec) ?? []
        rt.connectingClient = client
        defer { if rt.connectingClient === client { rt.connectingClient = nil } }
        do {
            try await client.start()
            if let existing = rec.agentSessionID, client.supportsLoad {
                rt.replaySuppressed = true
                defer { rt.replaySuppressed = false }
                try await client.loadSession(existing, mcpServers: servers)
            } else {
                let newID = try await client.newSession(mcpServers: servers)
                if rec.agentSessionID != nil { rt.summaryForNextPrompt = summary(id) }
                mutate(id, save: true) { $0.agentSessionID = newID }
            }
            AgentModelCatalog.cache(profileID: profile.id, options: client.configOptions)
            if let choices = rt.choices { await restore(choices, to: client) }
            if let wanted = rt.acpModel, rt.forceAcpModel || !(rec.agentSessionID != nil && client.supportsLoad),
               let opt = client.configOptions.first(where: { $0.category.lowercased() == "model" }),
               opt.options.contains(where: { $0.value == wanted }), opt.currentValue != wanted {
                try? await client.setConfigOption(id: opt.id, value: wanted)
            }
            if let wanted = rt.acpEffort, !(rec.agentSessionID != nil && client.supportsLoad),
               let opt = client.configOptions.first(where: { ["effort", "thought_level"].contains($0.category.lowercased()) }),
               opt.options.contains(where: { $0.value == wanted }), opt.currentValue != wanted {
                try? await client.setConfigOption(id: opt.id, value: wanted)
            }
            rt.forceAcpModel = false
        } catch {
            client.stop()
            throw error
        }
        guard rt.connectingClient === client, !isShutDown else {
            client.stop()
            throw SessionManagerError.failed("agent connection was stopped")
        }
        rt.client = client
        rt.choices = nil
        onProfileVerified?(profile.id)
        return client
    }

    /// An ACP `usage_update`: the cumulative session cost, the context-window occupancy and, when the agent reports
    /// them, cumulative session token counts — of which only what they gained since the previous snapshot is this
    /// turn's. Replayed history (`counting == false`) only moves the baseline, so a resumed session never counts its
    /// past again.
    private func applyUsage(_ report: UsageReport, id: UUID, rt: Runtime, counting: Bool) {
        guard let i = sessions.firstIndex(where: { $0.id == id }) else { return }
        var record = sessions[i]
        if counting, let cost = report.cost, (report.currency ?? "USD") == "USD" { record.costUSD = cost }
        if counting, let context = report.context { record.contextUsage = context }
        if let cumulative = report.tokens {
            if counting { rt.usage.apply(cumulative: cumulative) } else { rt.usage.rebase(cumulative) }
            record.reportedTokens = cumulative
            record.tokenUsage = rt.usage.total
        }
        // A snapshot that repeats what is already known changes nothing, and must not save or notify again.
        guard record != sessions[i] else { return }
        mutate(id, save: true, touch: false) { $0 = record }
    }

    /// What a new agent session is told about the conversation so far: the task, the plan, the files changed and how it
    /// went lately. Bounded, as it goes in front of the next prompt.
    func summary(_ id: UUID) -> String {
        func cut(_ text: String, _ limit: Int) -> String {
            text.count <= limit ? text : text.prefix(limit * 2 / 3) + "\n[…]\n" + text.suffix(limit / 3)
        }
        let items = transcript(id).items
        var parts: [String] = []
        let task = items.firstIndex { if case .user(_, let t, _) = $0 { return !t.isEmpty } else { return false } }
        if let task, case .user(_, let text, _) = items[task] { parts.append("The task, in the user's words:\n" + cut(text, 4000)) }
        if case .plan(_, let entries)? = items.last(where: { if case .plan = $0 { return true } else { return false } }), !entries.isEmpty {
            parts.append("The plan:\n" + entries.prefix(40).map { "- [\($0.status)] \(cut($0.content, 300))" }.joined(separator: "\n"))
        }
        let files = pendingFiles(id).map(\.path)
        if !files.isEmpty {
            parts.append("Files changed so far:\n" + files.prefix(60).map { "- \($0)" }.joined(separator: "\n")
                         + (files.count > 60 ? "\n- and \(files.count - 60) more" : ""))
        }
        var lines: [String] = []
        var room = 12_000
        for (i, item) in items.enumerated().reversed() where i != task {
            let line: String
            switch item {
            case .user(_, let t, _): line = "User: \(cut(t, 2000))"
            case .agent(_, let t): line = "Agent: \(cut(t, 2000))"
            case .tool(let info): line = "Tool: \(cut(info.title, 200)) (\(info.status.rawValue))"
            case .permission(_, let r, let a): line = "Permission: \(cut(r.toolCall.title, 200)) -> \(a ?? "pending")"
            case .question(_, let form, let outcome):
                guard case .answered(let answers)? = outcome else { continue }
                line = "Answered: " + zip(form.questions, answers).map { "\($0.text) -> \($1)" }.joined(separator: "; ")
            case .error(_, let t): line = "Error: \(cut(t, 500))"
            case .thought, .plan, .note, .instructions: continue
            }
            room -= line.count
            guard room > 0, lines.count < 40 else { break }
            lines.append(line)
        }
        if !lines.isEmpty { parts.append("How it went lately:\n" + lines.reversed().joined(separator: "\n")) }
        return "Continue the task. This is a new session; what happened in the previous one:\n\n" + parts.joined(separator: "\n\n")
    }

    private func handleExit(_ id: UUID, _ rt: Runtime, _ msg: String) {
        rt.exited = true
        _ = letGo(rt)
        answerAllPending(id, rt)
        guard let s = status(id) else { return }
        // Before the status: whoever sees the session fail must see the undelivered instructions kept.
        if rt.instructionsInFlight { rt.instructionsInFlight = false; restoreInstructions(id) }
        if s.isActive {
            record(id, .error(text: msg))
            setStatus(id, nextStatus(s, .processExited, hasChanges: false))
        }
    }

    public func resume(_ id: UUID) async throws {
        guard let rt = runtimes[id], let rec = sessions.first(where: { $0.id == id }) else { throw SessionManagerError.unknownSession }
        if rec.worktreeRemoved { throw SessionManagerError.failed("This session's worktree was removed; start a new session to continue.") }
        mutate(id, save: true) { $0.interrupted = false }
        if rt.client != nil || rt.turnActive { return }
        guard !isShutDown else { return }
        if !rt.queued.contains(where: \.connectOnly) {
            rt.queued.append(PendingTurn(text: "", attachments: [], connectOnly: true))
            if !waiting.contains(id) { waiting.append(id) }
        }
        let failure: Error? = await withCheckedContinuation { (c: CheckedContinuation<Error?, Never>) in
            rt.resumeWaiters.append(c)
            pump()
        }
        if let failure { throw failure }
    }

    // MARK: Permissions

    private func requestPermission(_ id: UUID, _ rt: Runtime, _ req: PermissionRequest) async -> String? {
        let pid = UUID()
        let raw = rt.rawPermission ?? Self.params(of: req)
        rt.rawPermission = nil
        record(id, .permission(id: pid, params: raw))
        if let s = status(id), s != .needsApproval { setStatus(id, nextStatus(s, .permissionAsked, hasChanges: false)) }
        mutate(id) { $0.unread = true }
        return await withCheckedContinuation { (c: CheckedContinuation<String?, Never>) in
            if rt.stopRequested || isShutDown { c.resume(returning: nil); record(id, .answer(id: pid, option: nil)); return }
            rt.pendingPermissions[pid] = c
        }
    }

    private static func params(of req: PermissionRequest) -> [String: Any] {
        ["toolCall": ["toolCallId": req.toolCall.id, "title": req.toolCall.title, "kind": req.toolCall.kind.rawValue,
                      "status": req.toolCall.status.rawValue],
         "options": req.options.map { ["optionId": $0.id, "name": $0.name, "kind": $0.kind] }]
    }

    public func answer(_ id: UUID, permission: UUID, optionId: String?) {
        guard let rt = runtimes[id], let c = rt.pendingPermissions.removeValue(forKey: permission) else { return }
        record(id, .answer(id: permission, option: optionId))
        c.resume(returning: optionId)
        settleWaiting(id, rt)
    }

    /// The status after an approval or a question closed: what still waits, else the turn goes on.
    private func settleWaiting(_ id: UUID, _ rt: Runtime) {
        guard let s = status(id), s.waitsInTurn else { return }
        let event: StatusEvent = !rt.pendingPermissions.isEmpty ? .permissionAsked
            : rt.asksInTurn ? .questionAsked : .permissionAnswered
        let next = nextStatus(s, event, hasChanges: false)
        if next != s { setStatus(id, next) }
    }

    // MARK: Questions

    private func ask(_ id: UUID, _ rt: Runtime, _ form: QuestionForm, _ params: [String: Any]) async -> QuestionReply {
        if rt.stopRequested || isShutDown { return .cancel }
        let qid = UUID()
        record(id, .question(id: qid, params: params))
        if form.outlivesTurn, !rt.turnActive {
            rt.pendingQuestions[qid] = (form, nil)
            if let s = status(id), !s.isActive { setStatus(id, .needsInput) }
            mutate(id) { $0.unread = true }
            return .withdraw
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                rt.pendingQuestions[qid] = (form, c)
                if let s = status(id), !s.waitsInTurn { setStatus(id, nextStatus(s, .questionAsked, hasChanges: false)) }
                mutate(id) { $0.unread = true }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.closeQuestion(id, qid, .cancelled, .cancel) }
        }
    }

    /// Sends the answers, one per question of the form; nil skips the questions. Answers that cannot be sent yet
    /// (`QuestionForm.content`) are ignored.
    public func answerQuestion(_ id: UUID, question: UUID, _ answers: [FormAnswer]?) {
        guard let rt = runtimes[id], let (form, reply) = rt.pendingQuestions[question] else { return }
        if let answers, form.content(answers) == nil { return }
        let shown = answers.map(form.summary)
        closeQuestion(id, question, shown.map { .answered($0) } ?? .skipped, answers.flatMap(form.content).map { .accept($0) } ?? .decline)
        guard reply == nil else { return }
        // The turn that asked is over: the answer starts the next one.
        if let shown {
            let text = zip(form.questions, shown).filter { !$1.isEmpty }.map { "> \($0.text)\n\n\($1)" }.joined(separator: "\n\n")
            enqueue(id, prompt: text, attachments: [])
        } else if rt.pendingQuestions.isEmpty, status(id) == .needsInput {
            setStatus(id, rt.review.pending.isEmpty ? .idle : .doneUnreviewed)
        }
    }

    /// The turn is over: questions that outlive it stay open, without the agent waiting for them.
    private func releaseQuestions(_ rt: Runtime) {
        for (q, p) in rt.pendingQuestions where p.form.outlivesTurn {
            guard let reply = p.reply else { continue }
            rt.pendingQuestions[q]?.reply = nil
            reply.resume(returning: .withdraw)
        }
    }

    private func closeQuestion(_ id: UUID, _ question: UUID, _ outcome: QuestionOutcome, _ reply: QuestionReply) {
        guard let rt = runtimes[id], let pending = rt.pendingQuestions.removeValue(forKey: question) else { return }
        rt.questionDrafts[question] = nil
        record(id, .questionAnswer(id: question, outcome))
        pending.reply?.resume(returning: reply)
        settleWaiting(id, rt)
    }

    func questionDraft(_ id: UUID, question: UUID) -> [FormAnswer]? { runtimes[id]?.questionDrafts[question] }
    func setQuestionDraft(_ id: UUID, question: UUID, _ answers: [FormAnswer]) { runtimes[id]?.questionDrafts[question] = answers }

    private func answerAllPending(_ id: UUID, _ rt: Runtime) {
        let pending = rt.pendingPermissions
        rt.pendingPermissions = [:]
        for (pid, c) in pending {
            record(id, .answer(id: pid, option: nil))
            c.resume(returning: nil)
        }
        for (q, p) in rt.pendingQuestions where p.reply != nil { closeQuestion(id, q, .cancelled, p.form.outlivesTurn ? .withdraw : .cancel) }
        settleWaiting(id, rt)
    }

    // MARK: Cancel / stop

    public func cancel(_ id: UUID) {
        guard let rt = runtimes[id] else { return }
        answerAllPending(id, rt)
        rt.retryPause?.cancel()
        rt.client?.cancel()
        dropQueued(id, rt)
    }

    public func stop(_ id: UUID) {
        stops[id, default: 0] += 1
        guard let rt = runtimes[id] else { return }
        rt.stopRequested = true
        rt.retryPause?.cancel()
        answerAllPending(id, rt)
        dropQueued(id, rt)
        rt.connecting = nil
        if let c = rt.connectingClient { rt.connectingClient = nil; c.stop() }
        guard let client = letGo(rt) else {
            if status(id) == .starting { setStatus(id, .idle) }
            return
        }
        if rt.turnActive {
            // Let the agent see the cancellation (and finish the turn) before the process is terminated.
            client.cancel()
            Task { try? await Task.sleep(nanoseconds: 250_000_000); client.stop() }
        } else {
            client.stop()
        }
    }

    /// Ends the agent process of a session at rest to free what it holds; the next message connects again and goes on in
    /// the same conversation. A session at work, with a message or a question waiting, or whose agent cannot load a
    /// conversation again, is left alone.
    public func disconnect(_ id: UUID) {
        guard let rt = runtimes[id], rt.client?.supportsLoad == true, !rt.turnActive, rt.queued.isEmpty, rt.connecting == nil,
              rt.pendingQuestions.isEmpty, status(id)?.isActive != true else { return }
        letGo(rt)?.stop()
    }

    /// Puts back a first prompt's instructions that never reached the agent, for the next prompt.
    private func restoreInstructions(_ id: UUID) {
        mutate(id, save: true, touch: false) { $0.instructionsPending = true }
    }

    private func dropQueued(_ id: UUID, _ rt: Runtime) {
        if rt.queued.contains(where: { $0.instructions != nil }) { restoreInstructions(id) }
        let droppedConnect = rt.queued.contains(where: \.connectOnly)
        let droppedTurns = rt.queued.contains { !$0.connectOnly }
        rt.queued.removeAll()
        rt.limitWait?.cancel()
        rt.limitWait = nil
        if sessions.first(where: { $0.id == id })?.waitsUntil != nil { mutate(id, save: true, touch: false) { $0.waitsUntil = nil } }
        if !rt.turnActive || droppedConnect { resolveResumeWaiters(rt, nil) }
        waiting.removeAll { $0 == id }
        if !rt.turnActive, status(id) == .starting {
            if droppedTurns { setTurnEnd(id, .cancelled) } // it never began
            setStatus(id, .idle)
        }
        if droppedTurns { changed(id) } // `queuedCount` changed, also when the status did not
    }

    public func shutdown() {
        isShutDown = true
        for (id, rt) in runtimes {
            rt.stopRequested = true
            rt.retryPause?.cancel()
            rt.limitWait?.cancel()
            let pending = rt.pendingPermissions
            rt.pendingPermissions = [:]
            for (pid, c) in pending { record(id, .answer(id: pid, option: nil)); c.resume(returning: nil) }
            for q in rt.pendingQuestions.keys { closeQuestion(id, q, .cancelled, .cancel) }
            rt.client?.cancel()
            rt.client?.stop()
            rt.client = nil
            rt.connectingClient?.stop()
            rt.connectingClient = nil
            rt.connecting = nil
            if rt.queued.contains(where: { $0.instructions != nil }) { restoreInstructions(id) }
            rt.queued.removeAll()
            resolveResumeWaiters(rt, nil)
            store.closeTranscript(session: id)
        }
        waiting.removeAll()
        for i in sessions.indices where sessions[i].status.isActive {
            sessions[i].status = pendingFiles(sessions[i].id).isEmpty ? .idle : .doneUnreviewed
            sessions[i].interrupted = true
        }
        persist()
    }

    // MARK: Simple mutations

    public func rename(_ id: UUID, to title: String) {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        mutate(id, save: true) { record in
            record.title = t
            if record.firstMessageTitle != nil { record.firstMessageTitle = .keepName }
        }
    }

    public func markDone(_ id: UUID) {
        guard let s = status(id) else { return }
        setStatus(id, nextStatus(s, .markedDone, hasChanges: false))
        mutate(id, save: true) { $0.reviewed = true }
    }

    public func markRead(_ id: UUID) {
        guard let rec = sessions.first(where: { $0.id == id }), rec.unread else { return }
        mutate(id, save: true) { $0.unread = false }
    }

    /// The user reviewed the session's changes: Ready for review becomes Idle.
    public func markReviewed(_ id: UUID) {
        guard pendingFiles(id).isEmpty, let s = status(id) else { return }
        mutate(id, save: true) { r in
            r.unread = false
            if s == .doneUnreviewed { r.reviewed = true }
        }
        if s == .doneUnreviewed { setStatus(id, nextStatus(s, .reviewed, hasChanges: false)) }
    }

    /// What happens to the session branch when its worktree is removed.
    public enum BranchDisposal: Sendable { case keep, deleteIfMerged, force }

    /// Records how the session was finished (merge request opened, merged, discarded).
    /// A pushed PR/MR with a recognisable number is followed until it is merged or closed: the session stays as it is
    /// (not done) and gets `pr`. Anything else marks the session done, as before.
    public func markFinished(_ id: UUID, _ state: FinishState) {
        if case .mrOpened(let url) = state, let number = PullRequestRef.number(fromURL: url) {
            mutate(id, save: true) { r in
                r.finish = state
                r.pr = SessionPullRequest(url: url, number: number)
            }
            return
        }
        dropUndo(id)
        mutate(id, save: true) { $0.finish = state }
        if state != .discarded { markDone(id) }
    }

    /// Records the draft request holding a workflow run's spec: watched like any PR, but the session is not finished
    /// (`finish` is unchanged) until Finish marks it ready. Returns false when `url` has no request number.
    @discardableResult
    public func attachSpecRequest(_ id: UUID, url: String) -> Bool {
        guard let number = PullRequestRef.number(fromURL: url) else { return false }
        mutate(id, save: true) { r in r.pr = SessionPullRequest(url: url, number: number, specDraft: true) }
        return true
    }

    /// Sessions whose PR is being watched.
    public var watchedPullRequests: [AgentSessionRecord] { sessions.filter { $0.pr?.watching == true } }

    /// Records one poll of a session's PR. `status` nil (the poll failed) keeps the last status; `error` replaces the
    /// last error. A merged or closed PR makes the session done. A merged one stops being watched; a closed one is
    /// still followed until it is cleaned up, since it may be reopened, which puts the session back in review.
    public func updatePullRequest(_ id: UUID, status: PullRequestStatus?, error: String?, at date: Date) {
        guard let before = sessions.first(where: { $0.id == id })?.pr else { return }
        if before.specDraft == true, let status, status.state != .open {
            // A workflow run's spec draft, closed or merged: the run's gate is answered in Moka now. The session goes
            // on with its run, so it is neither done nor offered Clean Up; nothing is left to follow.
            mutate(id, save: true, touch: false) { $0.pr = nil }
            return
        }
        mutate(id, save: true, touch: false) { r in
            r.pr?.lastPolled = date
            r.pr?.lastError = error
            if let status {
                r.pr?.status = status
                if status.state == .merged { r.pr?.watching = false }
            }
        }
        guard let status, before.status?.state != status.state else { return }
        if status.state != .open { markDone(id) }
        else if before.status?.state == .closed, sessions.first(where: { $0.id == id })?.status == .done { setStatus(id, .idle) }
    }

    /// The commit Moka last pushed (or saved) for the session's branch.
    public func recordTip(_ id: UUID, _ sha: String) {
        mutate(id, save: true, touch: false) { $0.tipCommit = sha }
    }

    /// Waits for the turn a message just started (queued or running) to end; returns the session's status then. nil
    /// when the session goes away, or no turn started or ended within `timeout`.
    /// `since`: `turnsEnded[id]` read before the message was sent; with it, a turn that ends before the first look still
    /// counts.
    public func awaitTurnEnd(_ id: UUID, since: Int? = nil, timeout: TimeInterval = 3600) async -> SessionStatus? {
        let deadline = Date().addingTimeInterval(timeout)
        var started = false
        while Date() < deadline {
            guard let s = status(id) else { return nil }
            let busy = s.isActive || runtimes[id]?.turnActive == true || queuedCount(id) > 0
            if let since, (turnsEnded[id] ?? 0) > since { started = true }
            if busy { started = true } else if started { return s }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        return nil
    }

    /// How review feedback is fixed for the session's request. Counts as the user acting: the automatic-round count
    /// and any stop reason are cleared.
    public func setFixMode(_ id: UUID, _ mode: FixMode) {
        updateFixes(id) { p in p.fixMode = mode; p.autoRounds = 0; p.attention = nil }
    }

    /// The user pushed to the session's open request (Push Fixes, the Finish sheet): a round waiting to be pushed or
    /// stopped is settled by it, and the automatic-round count and any stop reason are cleared.
    public func userPushed(_ id: UUID, tip: String) {
        updateFixes(id) { p in
            if let phase = p.round?.phase, phase == .ready || phase == .stopped {
                p.round?.phase = .pushed; p.round?.pushedSHA = tip
            }
            p.autoRounds = 0; p.attention = nil; p.lastAutoFailures = nil
        }
    }

    /// Changes the review-fix state of the session's request (saved; observers told; not counted as activity).
    func updateFixes(_ id: UUID, _ change: (inout SessionPullRequest) -> Void) {
        mutate(id, save: true, touch: false) { r in
            guard var p = r.pr else { return }
            change(&p)
            r.pr = p
        }
    }

    /// Stops polling a session's PR (the user let go of it); the PR record stays.
    public func stopWatching(_ id: UUID) {
        mutate(id, save: true, touch: false) { $0.pr?.watching = false }
    }

    func setBaseBranchForTesting(_ id: UUID, _ base: String) { mutate(id, save: true) { $0.baseBranch = base } }
    func setHistoryForTesting(_ id: UUID, base: String?, tip: String?) { mutate(id, save: true) { $0.baseCommit = base; $0.tipCommit = tip } }
    func setHistory(_ id: UUID, base: String?, tip: String) {
        mutate(id, save: true, touch: false) { $0.baseCommit = base; $0.tipCommit = tip; $0.historyFiles = nil }
    }
    func cacheHistoryFiles(_ id: UUID, _ files: [HistoryFile]) { mutate(id, save: true, touch: false) { $0.historyFiles = files } }
    func setStatusForTesting(_ id: UUID, _ s: SessionStatus) { setStatus(id, s) }

    /// Removes the worktree (and per `branch` the session branch) but keeps the record as history.
    @discardableResult
    public func removeWorktree(_ id: UUID, branch: BranchDisposal) async throws -> [String] {
        guard let rec = sessions.first(where: { $0.id == id }) else { throw SessionManagerError.unknownSession }
        stop(id)
        if isInPlace(rec) { return [] }   // the project checkout is never removed
        await saveHistory(id)   // the record stays: keep its commits readable after the worktree and branch are gone
        let warnings = try await removeWorktreeAndBranch(rec, branch)
        runtimes[id]?.review = FileReview()
        runtimes[id]?.reviewRevision += 1
        store.deleteReview(id)
        dropUndo(id)
        mutate(id, save: true) { $0.worktreeGone = true }
        return warnings
    }

    /// Returns non-fatal warnings (a branch that could not be deleted).
    private func removeWorktreeAndBranch(_ rec: AgentSessionRecord, _ branch: BranchDisposal) async throws -> [String] {
        guard !isInPlace(rec) else {
            let msg = "This session worked directly in the project: only the session record was removed. The project folder and branch \(rec.branch) were kept."
            return [msg]
        }
        if !rec.worktreeRemoved {
            if let repo = await GitRepository.discover(path: projectRoot) {
                try? await repo.removeWorktree(path: rec.worktreePath, force: true)
                try? await repo.prune()
            }
            if FileManager.default.fileExists(atPath: rec.worktreePath) {
                throw SessionManagerError.failed("Could not remove worktree \(rec.worktreePath)")
            }
        }
        // The worktree is gone by now: a failing branch deletion is reported in the transcript, not thrown.
        defer { store.closeTranscript(session: rec.id) }
        let ops = GitOperations(root: projectRoot)
        guard branch != .keep, await ops.refExists("refs/heads/\(rec.branch)") else { return [] }
        do { try await ops.deleteBranch(name: rec.branch, force: branch == .force) }
        catch {
            let msg = "Could not delete branch \(rec.branch): \(error.localizedDescription)"
            record(rec.id, .error(text: msg))
            return [msg]
        }
        return []
    }

    /// Returns non-fatal warnings (e.g. the branch could not be deleted) for the UI to show.
    @discardableResult
    public func delete(_ id: UUID, removeWorktree: Bool, branch: BranchDisposal = .force) async throws -> [String] {
        guard let rec = sessions.first(where: { $0.id == id }) else { throw SessionManagerError.unknownSession }
        stop(id)
        var warnings: [String] = []
        if removeWorktree { warnings = try await removeWorktreeAndBranch(rec, branch) }
        await deleteHistoryRef(id)
        sessions.removeAll { $0.id == id }
        runtimes[id] = nil
        drafts[id] = nil
        waiting.removeAll { $0 == id }
        store.delete(session: id)
        persist()
        changed(id)
        pump()
        return warnings
    }

    // MARK: Git state

    func artifactPaths(_ id: UUID) -> [String] {
        guard let review = runtimes[id]?.review else { return [] }
        return Set(review.pending.keys).union(review.kept.keys).sorted()
    }

    public func pendingFiles(_ id: UUID) -> [PendingReviewFile] {
        guard sessions.first(where: { $0.id == id })?.worktreeRemoved != true else { return [] }
        return runtimes[id]?.review.pending.values.map(\.file).sorted { $0.path < $1.path } ?? []
    }

    func reviewRevision(_ id: UUID) -> Int? { runtimes[id]?.reviewRevision }

    public func refreshReview(_ id: UUID) async { await updateReview(id, start: nil) }

    private func updateReview(_ id: UUID, start: [String: String]?) async {
        guard let rt = runtimes[id], let rec = sessions.first(where: { $0.id == id }), !rec.worktreeRemoved, rec.conversationOnly != true else { return }
        for attempt in 0..<4 {
            guard !isShutDown, runtimes[id] === rt else { return }
            let revision = rt.reviewRevision
            let next: FileReview
            do { next = try await FileReview.scan(rec, previous: rt.review, turnStart: start,
                                                         excluding: copiedFiles(rec)) }
            catch { record(id, .error(text: "Refreshing review: \(error.localizedDescription)")); return }
            guard !isShutDown, runtimes[id] === rt else { return }
            // Raced by another update three times: this last scan wins instead of leaving the review stale.
            if revision != rt.reviewRevision, attempt < 3 { continue }
            applyReview(next, id, rt)
            return
        }
    }

    private func applyReview(_ next: FileReview, _ id: UUID, _ rt: Runtime) {
        let differs = next != rt.review
        if differs {
            do { try store.saveReview(next, id) }
            catch { record(id, .error(text: "Saving review: \(error.localizedDescription)")); return }
            rt.review = next
            rt.reviewRevision += 1
        }
        if let s = status(id), s == .idle || s == .doneUnreviewed {
            let desired = nextStatus(s, .reviewChanged, hasChanges: !next.pending.isEmpty)
            if s != desired {
                setStatus(id, desired, touch: false)
                mutate(id, save: true, touch: false) { $0.reviewed = next.pending.isEmpty }
                return
            }
        }
        if differs { changed(id) }
    }

    /// Keeps every pending file whose current version is still the pending one, with a single review update.
    public func keepAll(_ id: UUID) async {
        guard let rt = runtimes[id], let rec = sessions.first(where: { $0.id == id }), !rec.worktreeRemoved else { return }
        var next = rt.review
        var stale = false
        for (path, entry) in rt.review.pending {
            if let value = try? ReviewSnapshot.read(root: rec.worktreePath, path: path), value.version == entry.version {
                next.keep(path, value); next.pending[path] = nil
            } else { stale = true }
        }
        guard runtimes[id] === rt else { return }
        applyReview(next, id, rt)
        if stale { await refreshReview(id) }
    }

    public func keepFile(_ id: UUID, file: PendingReviewFile) async {
        guard let rt = runtimes[id], rt.review.pending[file.path]?.version == file.version,
              let rec = sessions.first(where: { $0.id == id }), !rec.worktreeRemoved else { return }
        guard let value = try? ReviewSnapshot.read(root: rec.worktreePath, path: file.path), value.version == file.version else {
            await refreshReview(id); return
        }
        var next = rt.review
        next.keep(file.path, value)
        next.pending[file.path] = nil
        applyReview(next, id, rt)
    }

    /// Whether the review compares this file with a version the user kept earlier (otherwise: with the base branch).
    func hasKeptVersion(_ id: UUID, path: String) -> Bool { keptVersion(id, path: path) != nil }

    /// The version of this file the user kept last; nil when they kept none.
    func keptVersion(_ id: UUID, path: String) -> ReviewSnapshot? { runtimes[id]?.review.kept[path] }

    public func reviewSides(_ id: UUID, file: PendingReviewFile) async -> ReviewSides {
        guard let rt = runtimes[id], let entry = rt.review.pending[file.path], entry.version == file.version,
              let rec = sessions.first(where: { $0.id == id }), !rec.worktreeRemoved,
              let value = try? ReviewSnapshot.read(root: rec.worktreePath, path: file.path), value.version == entry.version
        else { return .notShown(.stale) }
        func hidden(_ s: ReviewSnapshot) -> NotShownReason? {
            switch s.skip {
            case .tooLarge?: return .tooLarge(size: s.size)
            case .binary?: return .binary(size: s.size)
            case .unreadable?: return .unreadable
            case nil: return nil
            }
        }
        if let r = hidden(value) { return .notShown(r) }
        let right = value.mode == 0 ? "" : String(data: value.bytes ?? Data(), encoding: .utf8) ?? ""
        let left: String
        if let kept = rt.review.kept[file.path] {
            if let r = hidden(kept) { return .notShown(r) }
            left = String(data: kept.bytes ?? Data(), encoding: .utf8) ?? ""
        } else if entry.kind == "added" { left = "" }
        else {
            let spec = "\(entry.base):\(entry.oldPath ?? entry.path)"
            if let n = (try? await Shell.output("git", ["cat-file", "-s", spec], cwd: rec.worktreePath)).flatMap({ Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }),
               n > ReviewSnapshot.maxBytes { return .notShown(.tooLarge(size: n)) }
            guard let text = try? await Shell.output("git", ["cat-file", "blob", spec], cwd: rec.worktreePath) else { return .notShown(.binary(size: 0)) }
            if text.contains("\0") { return .notShown(.binary(size: text.utf8.count)) }
            left = text
        }
        return .text(left: left, right: right)
    }

    /// Where the session branch forked from its base, resolved from the BRANCH ref (never the worktree's HEAD, which the agent can
    /// move). Throws a readable message when the base or the branch is gone or they share no history (fail closed).
    func mergeBaseOfBranch(_ rec: AgentSessionRecord, tip: String? = nil) async throws -> String {
        let cwd = rec.worktreePath
        let ref = tip ?? "refs/heads/\(rec.branch)"
        guard let r = try? await Shell.run("git", ["rev-parse", "--verify", "-q", "\(rec.baseBranch)^{commit}"], cwd: cwd), r.succeeded else {
            throw SessionManagerError.failed("The base '\(rec.baseBranch)' of this session no longer exists, so Moka cannot tell what the session added. Nothing was pushed or merged.")
        }
        guard let b = try? await Shell.run("git", ["rev-parse", "--verify", "-q", ref], cwd: cwd), b.succeeded else {
            throw SessionManagerError.failed("The session branch '\(rec.branch)' no longer exists. Nothing was pushed or merged.")
        }
        guard let m = try? await Shell.run("git", ["merge-base", rec.baseBranch, ref], cwd: cwd), m.succeeded,
              !m.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SessionManagerError.failed("The session branch '\(rec.branch)' and its base '\(rec.baseBranch)' have no common history. Nothing was pushed or merged.")
        }
        return m.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// For display (diff stat): the branch's merge-base, or the worktree HEAD's when the branch ref is not there (e.g. in place).
    func mergeBase(_ rec: AgentSessionRecord) async -> String? {
        if let b = try? await mergeBaseOfBranch(rec) { return b }
        guard let out = try? await Shell.output("git", ["merge-base", rec.baseBranch, "HEAD"], cwd: rec.worktreePath) else { return nil }
        let t = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// A line in the session transcript about a Finish decision (never contains secret values).
    /// Each distinct note is written once per session (a retry or a second check must not repeat it).
    func recordFinishNote(_ id: UUID, _ text: String) {
        guard finishNotes.insert("\(id.uuidString) \(text)").inserted else { return }
        record(id, .error(text: text))
    }
    private var finishNotes = Set<String>()

    public func refreshDiffStat(_ id: UUID) async {
        guard let rec = sessions.first(where: { $0.id == id }), !rec.worktreeRemoved else { return }
        guard rec.conversationOnly != true else { return }
        var added = 0, removed = 0, files = 0
        if let out = try? await Shell.output("git", ["diff", "--numstat", await mergeBase(rec) ?? rec.baseBranch], cwd: rec.worktreePath) {
            for line in out.split(separator: "\n") {
                let f = line.split(separator: "\t")
                guard f.count >= 3 else { continue }
                files += 1
                added += Int(f[0]) ?? 0
                removed += Int(f[1]) ?? 0
            }
        }
        if let st = try? await GitOperations(root: rec.worktreePath).status() {
            for e in st where e.isUntracked {
                files += 1
                if let snapshot = try? ReviewSnapshot.read(root: rec.worktreePath, path: e.path) {
                    added += Self.lineCount(snapshot.bytes ?? Data())
                }
            }
        }
        mutate(id, save: true, touch: false) { $0.diffStat = DiffStat(added: added, removed: removed, files: files) }
    }

    /// Lines of a new (untracked) text file; 0 for binary or unreadable files.
    static func lineCount(_ d: Data) -> Int {
        guard !d.isEmpty, !d.contains(0) else { return 0 }
        let newlines = d.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
        return newlines + (d.last == 10 ? 0 : 1)
    }

    // MARK: Plumbing

    private func status(_ id: UUID) -> SessionStatus? { sessions.first { $0.id == id }?.status }

    private func setStatus(_ id: UUID, _ s: SessionStatus, touch: Bool = true) {
        guard let cur = status(id), cur != s else { return }
        mutate(id, save: true, touch: touch) { $0.status = s }
        pump()
    }

    private func mutate(_ id: UUID, save: Bool = false, touch: Bool = true, _ f: (inout AgentSessionRecord) -> Void) {
        guard let i = sessions.firstIndex(where: { $0.id == id }) else { return }
        f(&sessions[i])
        if touch { sessions[i].lastActivity = Date() }
        if save { persist() }
        changed(id)
    }

    func record(_ id: UUID, _ e: TranscriptEvent) {
        guard let rt = ensureTranscript(id) else { return }
        rt.transcript.apply(e)
        store.appendTranscript(e.data(), session: id)
        if isShutDown { store.closeTranscript(session: id) }
        if let i = sessions.firstIndex(where: { $0.id == id }) { sessions[i].lastActivity = Date() }
        changed(id)
    }

    private func changed(_ id: UUID) { onChange?(id); for o in observers { o.fn(id) } }
    private func persist() { store.save(sessions) }
}

public enum NotShownReason: Equatable, Sendable {
    case binary(size: Int), tooLarge(size: Int), unreadable, stale

    public var message: String {
        switch self {
        case .binary: return UncomparedFile.binary.message
        case .tooLarge: return UncomparedFile.tooLarge.message
        case .unreadable: return UncomparedFile.unreadable.message
        case .stale: return "The file changed just now. Its new version is on the way."
        }
    }
}

public enum ReviewSides: Equatable, Sendable {
    case text(left: String, right: String)
    case notShown(NotShownReason)

    public var text: (left: String, right: String)? {
        if case .text(let l, let r) = self { return (l, r) }
        return nil
    }
}
