import Foundation
import IDEmAgents
import IDEmCodeReview
import IDEmCore
import IDEmTasks
import os

public enum FlowOrchestratorError: Error, LocalizedError {
    case missingChoice(FlowStageKind)

    public var errorDescription: String? {
        switch self {
        case .missingChoice(let k): return "No agent chosen for the \(k.title) stage."
        }
    }
}

/// Drives flows through Plan → Code → Review. Talks to agents, the review engine and git only through
/// `FlowSessionHost`, `FlowReviewer` and `FlowWorkspace`. Every transition appends an event and saves.
@MainActor
public final class FlowOrchestrator {
    public private(set) var flows: [Flow]
    public var onChange: ((UUID) -> Void)?
    private var observers: [UUID: (UUID) -> Void] = [:]

    /// Adds a change observer, called with the flow id on every change, alongside `onChange`.
    @discardableResult
    public func addObserver(_ f: @escaping (UUID) -> Void) -> UUID {
        let token = UUID()
        observers[token] = f
        return token
    }

    public func removeObserver(_ token: UUID) { observers[token] = nil }

    func notify(_ id: UUID) {
        onChange?(id)
        for f in Array(observers.values) { f(id) }
    }

    let store: FlowStore
    let sessions: FlowSessionHost
    let reviewer: FlowReviewer
    let workspace: FlowWorkspace
    let log = Logger(subsystem: "IDEm", category: "FlowOrchestrator")

    /// The session turn a flow is waiting on.
    /// `begun` turns true once the session is seen starting/working (or waiting on the user) after the prompt, so a
    /// stale idle status from the previous turn never ends the new one.
    /// `turn` is the stage's usage entry for the turn.
    struct Awaited { let session: UUID; let stage: FlowStageKind; var begun: Bool; let turn: String }
    var awaiting: [UUID: Awaited] = [:]
    /// The current launch (session start or prompt send) per flow. A start or send whose token is no longer current —
    /// the flow was stopped, resumed, failed or deleted meanwhile — is dropped (and a started session cancelled).
    var launches: [UUID: UUID] = [:]
    var reviewTasks: [UUID: Task<Void, Never>] = [:]
    /// Last prompt sent to each flow's coder, resent on resume. In memory only.
    var lastCoderPrompt: [UUID: String] = [:]
    /// Blocking findings of the last review that hit the round limit, for `sendBackAgain`. In memory only.
    var lastFindings: [UUID: [ReviewFinding]] = [:]
    /// The running review's progress text per flow. In memory only.
    var reviewProgress: [UUID: String] = [:]

    public init(store: FlowStore, sessions: FlowSessionHost, reviewer: FlowReviewer, workspace: FlowWorkspace) {
        self.store = store
        self.sessions = sessions
        self.reviewer = reviewer
        self.workspace = workspace
        self.flows = store.load()
        // Nothing survives a relaunch: a stage persisted as running was cut off.
        for i in flows.indices where flows[i].stages.contains(where: { $0.state == .running }) {
            for j in flows[i].stages.indices where flows[i].stages[j].state == .running {
                flows[i].stages[j].state = .interrupted
            }
            flows[i].status = .stopped
            Self.addEvent(&flows[i], "Interrupted when IDEm quit", "warn")
            persist(flows[i])
        }
        sessions.onSessionChange { [weak self] id in
            MainActor.assumeIsolated { self?.sessionChanged(id) }
        }
    }

    // MARK: - Public API

    public func create(title: String, task: String, taskOrigin: TaskOrigin?,
                       choices: [FlowStageKind: FlowStageChoice], maxRounds: Int, pause: Bool) async throws -> UUID {
        let stages = try [FlowStageKind.plan, .code, .review].map { kind -> FlowStage in
            guard let c = choices[kind] else { throw FlowOrchestratorError.missingChoice(kind) }
            return FlowStage(kind: kind, choice: c)
        }
        let base = try await workspace.headCommit()
        var flow = Flow(title: title, task: task, taskOrigin: taskOrigin, baseCommit: base, status: .planning,
                        maxRounds: max(1, maxRounds), pauseBetweenStages: pause, stages: stages)
        Self.addEvent(&flow, "Flow created at \(base.prefix(8))", "info")
        flows.append(flow)
        persist(flow)
        notify(flow.id)
        begin(flow.id, .plan, event: "Plan started · \(Self.label(stages[0].choice))")
        await launchPlanner(flow.id, launch: newLaunch(flow.id))
        return flow.id
    }

    public func answerQuestions(_ id: UUID, answers: [String?]) {
        guard let flow = flow(id), flow.status == .needsUser(.questions),
              let sid = flow.stage(.plan)?.sessionID else { return }
        var qs = flow.questions
        for i in qs.indices where i < answers.count { qs[i].answer = answers[i] }
        update(id) { $0.questions = qs }
        begin(id, .plan, event: "Answers sent to the planner")
        let launch = newLaunch(id)
        Task { await sendTurn(id, session: sid, stage: .plan, prompt: FlowPrompts.answers(qs), launch: launch) }
    }

    /// Approves the latest spec version as saved on disk (so edits made in the editor count).
    public func approveSpec(_ id: UUID) {
        guard let flow = flow(id), flow.status == .needsUser(.specApproval) else { return }
        awaiting[id] = nil
        update(id, event: ("Spec v\(flow.specVersions) approved", "ok")) { f in
            f.plannerWorktree = nil
            f.update(.plan) { $0.state = .done; $0.endedAt = Date() }
        }
        if let planner = flow.stage(.plan)?.sessionID { sessions.close(planner) }
        if let path = flow.plannerWorktree { Task { await workspace.removePlannerWorktree(path) } }
        if flow.pauseBetweenStages {
            update(id, event: ("Paused before Code", "info")) { $0.status = .paused }
        } else {
            startCode(id)
        }
    }

    public func requestChanges(_ id: UUID, feedback: String) {
        guard let flow = flow(id), flow.status == .needsUser(.specApproval),
              let sid = flow.stage(.plan)?.sessionID else { return }
        begin(id, .plan, event: "Changes requested on spec v\(flow.specVersions)")
        let launch = newLaunch(id)
        Task { await sendTurn(id, session: sid, stage: .plan, prompt: FlowPrompts.revise(feedback: feedback), launch: launch) }
    }

    /// After a review found nothing to review: sends `message` to the coder and returns to coding; the review runs
    /// again when the coder's turn ends.
    public func askCoder(_ id: UUID, message: String) {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let flow = flow(id), flow.status == .needsUser(.nothingToReview),
              let sid = flow.stage(.code)?.sessionID else { return }
        update(id) { f in f.update(.review) { $0.state = .pending } }
        begin(id, .code, event: "Asked the coder: \(text.count > 80 ? String(text.prefix(80)) + "…" : text)")
        lastCoderPrompt[id] = text
        let launch = newLaunch(id)
        Task { await sendTurn(id, session: sid, stage: .code, prompt: text, launch: launch) }
    }

    /// Leaves `paused`: starts Code, or the first review if Code is done.
    public func continueFlow(_ id: UUID) {
        guard let flow = flow(id), flow.status == .paused else { return }
        if flow.stage(.code)?.state != .done { startCode(id) } else { startReview(id) }
    }

    /// One more review round after the round limit. `findings` (the last round's, as the user triaged them) replace
    /// the ones kept in memory; only blocking, non-rejected ones are sent, and nothing happens when none remain.
    public func sendBackAgain(_ id: UUID, findings: [ReviewFinding]? = nil) {
        guard let flow = flow(id), flow.status == .needsUser(.roundLimit) else { return }
        var blocking: [ReviewFinding]?
        if let findings {
            let kept = findings.filter(FlowPrompts.isBlocking)
            guard !kept.isEmpty else { return }
            blocking = kept
        }
        let rounds = flow.stage(.review)?.rounds.count ?? 0
        update(id, event: ("Sent back to the coder for round \(rounds + 1)", "info")) { f in
            f.update(.review) { s in
                if !s.rounds.isEmpty { s.rounds[s.rounds.count - 1].sentBack = true }
                s.state = .pending
            }
        }
        let remembered = lastFindings.removeValue(forKey: id)
        sendFix(id, blocking ?? remembered ?? [])
    }

    public func fixReviewFindings(_ id: UUID, roundKey: String, findings: [ReviewFinding]) {
        guard !isSuspended, let flow = flow(id), flow.status == .passed,
              let round = flow.stage(.review)?.rounds.last, round.key == roundKey, !round.sentBack else { return }
        let selected = findings.filter { $0.status != .rejected }
        guard !selected.isEmpty else { return }
        sendFix(id, selected, explicit: true)
    }

    public func stop(_ id: UUID) {
        guard let flow = flow(id), flow.stages.contains(where: { $0.state == .running }) else { return }
        cancelWork(id)
        update(id, event: ("Stopped", "warn")) { f in
            for i in f.stages.indices where f.stages[i].state == .running { f.stages[i].state = .interrupted }
            f.status = .stopped
        }
    }

    /// Re-runs the interrupted or failed stage (or the review, when there was nothing to review).
    public func resume(_ id: UUID) {
        guard let flow = flow(id) else { return }
        let stage: FlowStage?
        switch flow.status {
        case .stopped, .failed:
            stage = flow.stages.first { $0.state == .interrupted || $0.state == .failed }
        case .needsUser(.nothingToReview):
            stage = flow.stage(.review)
        default:
            stage = nil
        }
        guard let stage else { return }
        switch stage.kind {
        case .plan:
            begin(id, .plan, event: "Plan resumed")
            let launch = newLaunch(id)
            guard let sid = stage.sessionID, flow.plannerWorktree != nil else {
                Task { await launchPlanner(id, launch: launch) }
                return
            }
            let prompt = FlowPrompts.plan(task: flow.task, allowQuestions: flow.questions.isEmpty)
            Task { await sendTurn(id, session: sid, stage: .plan, prompt: prompt, launch: launch) }
        case .code:
            guard let sid = stage.sessionID else { return startCode(id) }
            let prompt = lastCoderPrompt[id] ?? resumePrompt(flow)
            lastCoderPrompt[id] = prompt
            begin(id, .code, event: "Code resumed")
            let launch = newLaunch(id)
            Task { await sendTurn(id, session: sid, stage: .code, prompt: prompt, launch: launch) }
        case .review:
            startReview(id)
        }
    }

    public func delete(_ id: UUID) async {
        guard let flow = flow(id) else { return }
        cancelWork(id)
        if let planner = flow.stage(.plan)?.sessionID { sessions.close(planner) }
        lastCoderPrompt[id] = nil
        lastFindings[id] = nil
        reviewProgress[id] = nil
        reviewer.removeReviews(flowID: id)
        flows.removeAll { $0.id == id }
        do { try store.delete(id) } catch { log.error("Could not delete flow: \(error.localizedDescription)") }
        if let path = flow.plannerWorktree { await workspace.removePlannerWorktree(path) }
        notify(id)
    }

    public func markFinished(_ id: UUID, outcome: String) {
        guard let flow = flow(id) else { return }
        cancelWork(id)
        update(id, event: ("Finished · \(outcome)", "ok")) { f in
            for i in f.stages.indices where f.stages[i].state == .running { f.stages[i].state = .interrupted }
            f.plannerWorktree = nil
            f.status = .finished(outcome)
        }
        if let path = flow.plannerWorktree { Task { await workspace.removePlannerWorktree(path) } }
    }

    /// Set by `suspend()`: the orchestrator is finished and never writes or acts again.
    public private(set) var isSuspended = false

    /// Lets go of all in-flight work (review tasks, pending launches, awaited turns) without changing or saving any
    /// flow, for when the window closes: the agent sessions are left alone, and running stages are marked interrupted
    /// on the next launch. Anything that completes later (a review, a session turn) is ignored, so a closed
    /// window's orchestrator can never overwrite what a reopened one saved.
    public func suspend() {
        isSuspended = true
        for task in reviewTasks.values { task.cancel() }
        reviewTasks = [:]
        launches = [:]
        awaiting = [:]
        observers = [:]
        onChange = nil
    }

    /// The session answering for a flow's session id now (a Xal coder's fix rounds run in new sessions).
    public func currentSession(_ sid: UUID) -> UUID { sessions.currentSession(sid) }

    /// The model a flow session's agent reports it uses; nil when unknown.
    public func currentModel(_ sid: UUID) -> String? { sessions.currentModel(sessions.currentSession(sid)) }

    /// The running review's progress ("Analyzing batch 2 of 4"); nil when no review runs.
    public func reviewProgress(_ id: UUID) -> String? { reviewProgress[id] }

    /// The files the flow's coder changed against the base commit; empty before the coder has a worktree.
    public func changedFiles(_ id: UUID) async -> [FlowChangedFile] {
        guard let flow = flow(id), let sid = flow.stage(.code)?.sessionID, let wt = sessions.worktreePath(sid) else { return [] }
        return await workspace.changedFiles(base: flow.baseCommit, worktree: wt)
    }

    /// A changed file's text at the base commit and in the coder's worktree.
    public func fileVersions(_ id: UUID, path: String) async -> (old: String, new: String)? {
        guard let flow = flow(id), let sid = flow.stage(.code)?.sessionID, let wt = sessions.worktreePath(sid) else { return nil }
        return await workspace.fileVersions(base: flow.baseCommit, worktree: wt, path: path)
    }

    /// The latest spec version as saved on disk.
    public func spec(_ id: UUID) -> String? {
        guard let flow = flow(id), flow.specVersions > 0 else { return nil }
        return store.spec(flow: id, version: flow.specVersions)
    }

    // MARK: - State helpers

    func flow(_ id: UUID) -> Flow? { flows.first { $0.id == id } }

    func isRunning(_ id: UUID, _ kind: FlowStageKind) -> Bool { flow(id)?.stage(kind)?.state == .running }

    /// Applies `change`, appends `event`, saves and notifies.
    func update(_ id: UUID, event: (text: String, level: String)? = nil, _ change: (inout Flow) -> Void) {
        guard !isSuspended, let i = flows.firstIndex(where: { $0.id == id }) else { return }
        change(&flows[i])
        if let event { Self.addEvent(&flows[i], event.text, event.level) }
        flows[i].updatedAt = Date()
        persist(flows[i])
        notify(id)
    }

    /// Marks `kind` running and the flow in that stage's running status.
    func begin(_ id: UUID, _ kind: FlowStageKind, event: String, sendingBackReview: Bool = false) {
        update(id, event: (event, "info")) { f in
            f.status = Self.runningStatus(kind)
            if sendingBackReview {
                f.update(.review) { stage in
                    stage.rounds[stage.rounds.count - 1].sentBack = true
                    stage.state = .pending
                    stage.endedAt = nil
                }
            }
            f.update(kind) { s in
                s.state = .running
                if s.startedAt == nil { s.startedAt = Date() }
                s.endedAt = nil
            }
        }
    }

    func fail(_ id: UUID, _ kind: FlowStageKind, _ message: String) {
        if let a = awaiting[id], a.begun { recordTurnUsage(id, a) }
        awaiting[id] = nil
        reviewProgress[id] = nil
        launches[id] = nil
        reviewTasks.removeValue(forKey: id)?.cancel()
        update(id, event: ("\(kind.title) failed · \(message)", "error")) { f in
            f.update(kind) { $0.state = .failed; $0.endedAt = Date() }
            f.status = .failed(message)
        }
    }

    /// Cancels the session turn and review task a flow is running, if any.
    func cancelWork(_ id: UUID) {
        launches[id] = nil
        reviewProgress[id] = nil
        reviewTasks.removeValue(forKey: id)?.cancel()
        if let a = awaiting.removeValue(forKey: id) {
            // Only a turn that got going has counts of its own: until then the session still reports its previous turn.
            if a.begun { recordTurnUsage(id, a) }
            sessions.cancel(a.session)
        }
    }

    /// Records the turn a stage starts awaiting; what the session reports for it is filled in under the same id, so
    /// a turn that reports more than once, or is cut off after it reported, is never counted twice.
    func beginTurn(_ id: UUID, _ kind: FlowStageKind, session: UUID) -> String {
        var turn = ""
        update(id) { f in f.update(kind) { s in
            turn = "\(session.uuidString)#\(s.usage.filter { $0.id.hasPrefix(session.uuidString + "#") }.count + 1)"
            s.usage.append(FlowUsageEntry(id: turn))
        } }
        return turn
    }

    /// Fills in what the session reported for the awaited turn; a turn that reported nothing stays without counts.
    /// Counts are replaced, never added, so reading them again cannot count the turn twice.
    func recordTurnUsage(_ id: UUID, _ a: Awaited) {
        guard let tokens = sessions.turnUsage(a.session),
              let i = flow(id)?.stage(a.stage)?.usage.firstIndex(where: { $0.id == a.turn }),
              flow(id)?.stage(a.stage)?.usage[i].tokens != tokens else { return }
        update(id) { f in f.update(a.stage) { $0.usage[i].tokens = tokens } }
    }

    /// Drops the entry of a turn that never ran (a send overtaken by a stop or resume) and reported nothing.
    func discardTurn(_ id: UUID, _ kind: FlowStageKind, _ turn: String) {
        guard let i = flow(id)?.stage(kind)?.usage.firstIndex(where: { $0.id == turn }),
              flow(id)?.stage(kind)?.usage[i].tokens == nil else { return }
        update(id) { f in f.update(kind) { $0.usage.remove(at: i) } }
    }

    /// Records the review attempt that is about to run; what the review agent reports replaces the entry's counts.
    func beginReviewAttempt(_ id: UUID, key: String) -> String {
        var attempt = ""
        update(id) { f in f.update(.review) { s in
            attempt = "\(key)#\(s.usage.filter { $0.id.hasPrefix(key + "#") }.count + 1)"
            s.usage.append(FlowUsageEntry(id: attempt))
        } }
        return attempt
    }

    /// The counts the review agent has reported so far for an attempt (it reports a running total after every
    /// prompt, so they replace what was there rather than add up).
    func recordReviewUsage(_ id: UUID, attempt: String, tokens: TokenUsage) {
        guard let i = flow(id)?.stage(.review)?.usage.firstIndex(where: { $0.id == attempt }),
              flow(id)?.stage(.review)?.usage[i].tokens != tokens else { return }
        update(id) { f in f.update(.review) { $0.usage[i].tokens = tokens } }
    }

    func newLaunch(_ id: UUID) -> UUID {
        let token = UUID()
        launches[id] = token
        return token
    }

    func isCurrent(_ id: UUID, _ launch: UUID) -> Bool { !isSuspended && launches[id] == launch }

    private func persist(_ flow: Flow) {
        guard !isSuspended else { return }
        do { try store.save(flow) } catch { log.error("Could not save flow: \(error.localizedDescription)") }
    }

    static func addEvent(_ flow: inout Flow, _ text: String, _ level: String) {
        flow.events.append(FlowEvent(at: Date(), text: text, level: level))
    }

    static func runningStatus(_ kind: FlowStageKind) -> FlowStatus {
        switch kind {
        case .plan: return .planning
        case .code: return .coding
        case .review: return .reviewing
        }
    }

    static func label(_ choice: FlowStageChoice) -> String {
        if let m = choice.model, !m.isEmpty { return m }
        return choice.profileID
    }
}

extension FlowStageKind {
    var title: String {
        switch self {
        case .plan: return "Plan"
        case .code: return "Code"
        case .review: return "Review"
        }
    }

    var agentName: String {
        switch self {
        case .plan: return "planner"
        case .code: return "coder"
        case .review: return "reviewer"
        }
    }
}
