import XCTest
import IDEmAgents
import IDEmCodeReview
import IDEmCore
import IDEmTasks
@testable import IDEmFlows

// MARK: - Fakes

@MainActor
final class FakeSessionHost: FlowSessionHost {
    struct Start {
        let id: UUID
        let title: String
        let prompt: String
        let choice: FlowStageChoice
        let worktree: FlowWorktree
        let readOnly: Bool
    }

    var starts: [Start] = []
    var sends: [(id: UUID, prompt: String)] = []
    var statuses: [UUID: SessionStatus] = [:]
    var replies: [UUID: String] = [:]
    var cancelled: [UUID] = []
    var closed: [UUID] = []
    /// `send` starts no turn (like a Xal follow-up that could not start): the status stays as it was.
    var rejectSends = false
    var xalProfiles: Set<String> = []
    /// Like `SessionManager.enqueue`: notify with the previous turn's status before switching to working.
    var staleCallbackOnSend = false
    /// Holds `startSession` until `releaseStart()`.
    var holdStarts = false
    var pendingStarts: [CheckedContinuation<Void, Never>] = []
    /// Holds `send` until `releaseSend()`.
    var holdSends = false
    var pendingSends: [CheckedContinuation<Void, Never>] = []
    /// Each session's error, as its transcript reports it.
    var errors: [UUID: String] = [:]
    /// Logical session → the session answering for it (Xal fix rounds).
    var aliases: [UUID: UUID] = [:]
    /// The model each session's agent reports.
    var models: [UUID: String] = [:]
    /// Token counts each session's agent reported for its latest turn; a session that is not listed reported none.
    var turnUsages: [UUID: TokenUsage] = [:]
    /// Every agent message of the session's last turn; defaults to `[replies[id]]`.
    var turnReplies: [UUID: [String]] = [:]
    private var callbacks: [(UUID) -> Void] = []

    func startSession(title: String, prompt: String, choice: FlowStageChoice, worktree: FlowWorktree, readOnly: Bool,
                      taskOrigin: TaskOrigin?) async throws -> UUID {
        let id = UUID()
        starts.append(Start(id: id, title: title, prompt: prompt, choice: choice, worktree: worktree, readOnly: readOnly))
        if holdStarts { await withCheckedContinuation { pendingStarts.append($0) } }
        statuses[id] = .working
        return id
    }

    func send(_ id: UUID, prompt: String) async {
        sends.append((id, prompt))
        if holdSends { await withCheckedContinuation { pendingSends.append($0) } }
        if staleCallbackOnSend { for c in callbacks { c(id) } }
        if rejectSends { return }
        statuses[id] = .working
    }

    func status(_ id: UUID) -> SessionStatus? { statuses[id] }
    func lastReply(_ id: UUID) -> String? { replies[id] }
    func agentReplies(_ id: UUID) -> [String] { turnReplies[id] ?? replies[id].map { [$0] } ?? [] }
    func lastError(_ id: UUID) -> String? { errors[id] }
    func currentSession(_ id: UUID) -> UUID { aliases[id] ?? id }
    func currentModel(_ id: UUID) -> String? { models[id] }
    func turnUsage(_ id: UUID) -> TokenUsage? { turnUsages[aliases[id] ?? id] }
    func worktreePath(_ id: UUID) -> String? { "/wt/\(id.uuidString)" }
    func cancel(_ id: UUID) { cancelled.append(id); statuses[id] = .idle }
    func close(_ id: UUID) { closed.append(id) }
    func isXal(_ profileID: String) -> Bool { xalProfiles.contains(profileID) }
    func onSessionChange(_ f: @escaping (UUID) -> Void) { callbacks.append(f) }

    /// Ends the session's current turn with `reply`.
    func complete(_ id: UUID, _ reply: String) {
        replies[id] = reply
        set(id, .idle)
    }

    func set(_ id: UUID, _ status: SessionStatus) {
        statuses[id] = status
        for c in callbacks { c(id) }
    }

    func releaseStart() { pendingStarts.removeFirst().resume() }
    func releaseSend() { pendingSends.removeFirst().resume() }

    /// The session was deleted in Agents.
    func delete(_ id: UUID) {
        statuses[id] = nil
        for c in callbacks { c(id) }
    }

    var planner: UUID { starts[0].id }
    var coder: UUID { starts[1].id }
}

@MainActor
final class FakeReviewer: FlowReviewer {
    struct Call: Equatable { let key: String; let title: String; let base: String; let worktree: String; let choice: FlowStageChoice }
    var calls: [Call] = []
    var results: [Result<[ReviewFinding], Error>] = []
    var fallback: [ReviewFinding] = []
    var hang = false
    var cancellations = 0
    /// Holds each review until `releaseReview()`, ignoring cancellation (like an agent process that keeps running).
    var holdReviews = false
    var pendingReviews: [CheckedContinuation<Void, Never>] = []
    func releaseReview() { pendingReviews.removeFirst().resume() }
    /// Progress lines each review reports before it finishes.
    var progress: [String] = []
    /// The running totals each review reports, in order (the last one is what the attempt spent); empty = none.
    var usageReports: [TokenUsage] = []
    var removedFlows: [UUID] = []

    func removeReviews(flowID: UUID) { removedFlows.append(flowID) }

    func review(key: String, title: String, base: String, worktree: String, choice: FlowStageChoice,
                onProgress: @escaping @MainActor (String) -> Void,
                onUsage: @escaping @MainActor (TokenUsage) -> Void) async throws -> StoredReview {
        calls.append(Call(key: key, title: title, base: base, worktree: worktree, choice: choice))
        for line in progress { onProgress(line) }
        for usage in usageReports { onUsage(usage) }
        if holdReviews { await withCheckedContinuation { pendingReviews.append($0) } }
        if hang {
            do { while true { try await Task.sleep(nanoseconds: 2_000_000) } } catch { cancellations += 1; throw error }
        }
        let findings = try (results.isEmpty ? .success(fallback) : results.removeFirst()).get()
        return StoredReview(
            key: key, provider: "flow", number: 0, headSHA: "h", baseSHA: base, summary: ReviewSummary(), risk: 1,
            riskRationale: "", findings: findings, coverage: ReviewCoverage(totalFiles: 1, reviewedFiles: 1),
            stats: ReviewDiffStats(files: 1, additions: 1, deletions: 0, testFiles: 0),
            run: ReviewRunMetadata(runID: "r", profileID: choice.profileID, profileName: "R", startedAt: Date(),
                                   completedAt: Date(), batchCount: 1, contextMode: "x", inputCharacters: 1),
            ciStatus: nil)
    }
}

@MainActor
final class FakeWorkspace: FlowWorkspace {
    var made: [String] = []
    var removed: [String] = []
    var holdDiff = false
    var pendingDiffs: [CheckedContinuation<Void, Never>] = []
    func releaseDiff() { pendingDiffs.removeFirst().resume() }

    /// Holds `makePlannerWorktree` until `releaseMake()`.
    var holdMake = false
    var pendingMakes: [CheckedContinuation<Void, Never>] = []
    func releaseMake() { pendingMakes.removeFirst().resume() }
    var changes: [FlowChangedFile] = []

    func makePlannerWorktree(base: String) async throws -> String {
        let p = "/planner/\(made.count + 1)"
        made.append(p)
        if holdMake { await withCheckedContinuation { pendingMakes.append($0) } }
        return p
    }
    func changedFiles(base: String, worktree: String) async -> [FlowChangedFile] { changes }
    func fileVersions(base: String, worktree: String, path: String) async -> (old: String, new: String) { ("old", "new") }
    func removePlannerWorktree(_ path: String) async { removed.append(path) }
    func diffStat(base: String, worktree: String) async -> String {
        if holdDiff { await withCheckedContinuation { pendingDiffs.append($0) } }
        return "1 file changed, 3 insertions(+)"
    }
    func headCommit() async throws -> String { "base123" }
    func isDirty() async -> Bool { false }
}

// MARK: - Tests

@MainActor
final class OrchestratorTests: XCTestCase {
    private var store: FlowStore!
    private var host: FakeSessionHost!
    private var reviewer: FakeReviewer!
    private var ws: FakeWorkspace!
    private var orch: FlowOrchestrator!
    private var history: [UUID: [FlowStatus]] = [:]

    private let planChoice = FlowStageChoice(profileID: "p-plan", model: "plan-model")
    private let codeChoice = FlowStageChoice(profileID: "p-code", model: "code-model")
    private let reviewChoice = FlowStageChoice(profileID: "p-review")

    override func setUp() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("orch-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        store = FlowStore(directory: dir)
        host = FakeSessionHost()
        reviewer = FakeReviewer()
        ws = FakeWorkspace()
        orch = makeOrchestrator()
    }

    private func makeOrchestrator() -> FlowOrchestrator {
        let o = FlowOrchestrator(store: store, sessions: host, reviewer: reviewer, workspace: ws)
        o.onChange = { [unowned self, unowned o] id in
            guard let s = o.flows.first(where: { $0.id == id })?.status else { return }
            if self.history[id]?.last != s { self.history[id, default: []].append(s) }
        }
        return o
    }

    private func flow(_ id: UUID) -> Flow { orch.flows.first { $0.id == id }! }

    private func high(_ title: String = "Null deref") -> ReviewFinding {
        ReviewFinding(id: title, file: "A.swift", line: 3, title: title, comment: "c", rationale: "r",
                      nextAction: "guard it", severity: .high, category: .correctness, anchored: true)
    }

    private func low(_ title: String) -> ReviewFinding {
        ReviewFinding(id: title, file: "B.swift", line: 1, title: title, comment: "c", rationale: "r",
                      nextAction: "n", severity: .low, category: .maintainability, anchored: true)
    }

    private func waitUntil(_ what: String = "condition", timeout: TimeInterval = 2,
                           file: StaticString = #filePath, line: UInt = #line,
                           _ cond: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !cond(), Date() < deadline { try? await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertTrue(cond(), "Timed out waiting for \(what)", file: file, line: line)
    }

    /// Lets queued tasks run.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }

    private func create(pause: Bool = false, maxRounds: Int = 3) async throws -> UUID {
        try await orch.create(title: "Dark mode", task: "Add dark mode", taskOrigin: nil,
                              choices: [.plan: planChoice, .code: codeChoice, .review: reviewChoice],
                              maxRounds: maxRounds, pause: pause)
    }

    private func writeSpec(_ id: UUID, _ spec: String) async {
        host.complete(host.planner, spec)
        await waitUntil("spec approval") { flow(id).status == .needsUser(.specApproval) }
    }

    /// Plan → spec → approve; returns once the coder session exists.
    private func reachCoding(_ id: UUID, spec: String = "## Goal\nDark mode") async {
        await writeSpec(id, spec)
        orch.approveSpec(id)
        await waitUntil("coder start") { host.starts.count == 2 }
    }

    private func finishCoderTurn(_ id: UUID) {
        host.complete(host.coder, "Implemented.")
    }

    /// The raw `flows.json` (the store's directory is the spec folders' parent).
    private func storeFile() -> Data? {
        let dir = store.specURL(flow: UUID(), version: 1).deletingLastPathComponent().deletingLastPathComponent()
        return try? Data(contentsOf: dir.appendingPathComponent("flows.json"))
    }

    func testSuspendDropsAReviewThatFinishesLater() async throws {
        let id = try await create()
        await reachCoding(id)
        reviewer.holdReviews = true
        reviewer.fallback = [high()]
        finishCoderTurn(id)
        await waitUntil("review running") { reviewer.pendingReviews.count == 1 }
        let saved = try XCTUnwrap(storeFile())
        let sends = host.sends.count

        orch.suspend()
        reviewer.releaseReview()
        await settle()

        XCTAssertEqual(storeFile(), saved, "nothing is written after suspend")
        XCTAssertEqual(host.sends.count, sends, "no findings are sent to the coder")
        XCTAssertEqual(store.load().first?.status, .reviewing)
    }

    func testSuspendIgnoresLateSessionChanges() async throws {
        let id = try await create()
        await reachCoding(id)
        let saved = try XCTUnwrap(storeFile())
        let cancelled = host.cancelled

        orch.suspend()
        finishCoderTurn(id)
        await settle()

        XCTAssertEqual(storeFile(), saved)
        XCTAssertTrue(reviewer.calls.isEmpty)
        XCTAssertEqual(host.cancelled, cancelled, "suspending leaves the agent sessions alone")
        XCTAssertEqual(store.load().first?.status, .coding)
    }

    func testHappyPathPlanApproveCodeReviewPasses() async throws {
        let id = try await create()
        XCTAssertEqual(host.starts.count, 1)
        XCTAssertEqual(host.starts[0].worktree, .readOnlyAt(path: "/planner/1"))
        XCTAssertTrue(host.starts[0].readOnly)
        XCTAssertEqual(host.starts[0].choice, planChoice)
        XCTAssertTrue(host.starts[0].prompt.contains("Add dark mode"))
        XCTAssertEqual(flow(id).plannerWorktree, "/planner/1")
        XCTAssertEqual(flow(id).baseCommit, "base123")

        await reachCoding(id)
        XCTAssertEqual(host.starts[1].worktree, .isolatedFrom(commit: "base123"))
        XCTAssertFalse(host.starts[1].readOnly)
        XCTAssertEqual(host.starts[1].choice, codeChoice)
        await waitUntil("planner worktree removed") { ws.removed == ["/planner/1"] }
        XCTAssertEqual(host.closed, [host.planner])
        XCTAssertNil(flow(id).plannerWorktree)
        XCTAssertEqual(flow(id).stage(.plan)?.state, .done)

        finishCoderTurn(id)
        await waitUntil("passed") { flow(id).status == .passed }
        XCTAssertEqual(reviewer.calls, [FakeReviewer.Call(key: "flow|\(id.uuidString)|1", title: "Dark mode",
                                                          base: "base123", worktree: "/wt/\(host.coder.uuidString)",
                                                          choice: reviewChoice)])
        XCTAssertEqual(history[id], [.planning, .needsUser(.specApproval), .coding, .reviewing, .passed])
        XCTAssertEqual(flow(id).stage(.review)?.state, .done)
        XCTAssertEqual(flow(id).stage(.code)?.state, .done)
        XCTAssertTrue(flow(id).events.contains { $0.text == "Plan started · plan-model" })
        XCTAssertEqual(store.load().first?.status, .passed)
    }

    func testPlannerIsClosedRightAfterApproval() async throws {
        let id = try await create(pause: true)
        await writeSpec(id, "## Goal\nDark mode")
        XCTAssertTrue(host.closed.isEmpty)
        orch.approveSpec(id)
        XCTAssertEqual(host.closed, [host.planner])
        XCTAssertEqual(flow(id).status, .paused)
    }

    func testSendThatStartsNoTurnFailsTheStage() async throws {
        let id = try await create()
        await reachCoding(id)
        reviewer.results = [.success([high()])]
        host.rejectSends = true
        finishCoderTurn(id)
        await waitUntil("code failed") { if case .failed = flow(id).status { return true }; return false }
        XCTAssertEqual(flow(id).stage(.code)?.state, .failed)
    }

    func testCreateClampsMaxRounds() async throws {
        let id = try await create(maxRounds: 0)
        XCTAssertEqual(flow(id).maxRounds, 1)
    }

    func testQuestionsRoundThenSpec() async throws {
        let id = try await create()
        host.complete(host.planner, "## Questions\n1. Which DB? — Guess: SQLite\n2. Migrate? — Guess: no")
        await waitUntil("questions") { flow(id).status == .needsUser(.questions) }
        XCTAssertEqual(flow(id).questions.map(\.text), ["Which DB?", "Migrate?"])
        XCTAssertEqual(flow(id).stage(.plan)?.state, .needsUser)

        orch.answerQuestions(id, answers: ["Postgres", nil])
        await waitUntil("answers sent") { host.sends.count == 1 }
        XCTAssertEqual(host.sends[0].id, host.planner)
        var answered = flow(id).questions
        XCTAssertEqual(answered.map(\.answer), ["Postgres", nil])
        answered[1].answer = nil
        XCTAssertEqual(host.sends[0].prompt, FlowPrompts.answers(answered))
        XCTAssertEqual(flow(id).status, .planning)

        let second = "## Questions\n1. One more? — Guess: yes"
        host.complete(host.planner, second)
        await waitUntil("spec approval") { flow(id).status == .needsUser(.specApproval) }
        XCTAssertEqual(orch.spec(id), second)
        XCTAssertEqual(flow(id).specVersions, 1)
    }

    func testRequestChangesKeepsPreviousSpec() async throws {
        let id = try await create()
        await writeSpec(id, "spec one")
        orch.requestChanges(id, feedback: "shorter please")
        await waitUntil("revise sent") { host.sends.count == 1 }
        XCTAssertEqual(host.sends[0].id, host.planner)
        XCTAssertEqual(host.sends[0].prompt, FlowPrompts.revise(feedback: "shorter please"))
        XCTAssertEqual(flow(id).status, .planning)
        host.complete(host.planner, "spec two")
        await waitUntil("v2") { flow(id).specVersions == 2 && flow(id).status == .needsUser(.specApproval) }
        XCTAssertEqual(store.spec(flow: id, version: 1), "spec one")
        XCTAssertEqual(store.spec(flow: id, version: 2), "spec two")
        XCTAssertEqual(orch.spec(id), "spec two")
    }

    func testApproveUsesTheEditedSpecFile() async throws {
        let id = try await create()
        await writeSpec(id, "original spec")
        try store.writeSpec("EDITED SPEC", flow: id, version: 1)
        orch.approveSpec(id)
        await waitUntil("coder start") { host.starts.count == 2 }
        XCTAssertTrue(host.starts[1].prompt.contains("EDITED SPEC"))
        XCTAssertFalse(host.starts[1].prompt.contains("original spec"))
    }

    func testBlockingFindingsLoopUntilClean() async throws {
        reviewer.results = [.success([high(), low("nit")]), .success([])]
        let id = try await create()
        await reachCoding(id, spec: "THE SPEC")
        finishCoderTurn(id)
        await waitUntil("fix prompt") { host.sends.count == 1 }
        XCTAssertEqual(host.sends[0].id, host.coder)
        XCTAssertTrue(host.sends[0].prompt.contains("Null deref"))
        XCTAssertFalse(host.sends[0].prompt.contains("nit"))
        XCTAssertFalse(host.sends[0].prompt.contains("THE SPEC"))
        XCTAssertEqual(flow(id).status, .coding)
        XCTAssertEqual(flow(id).stage(.review)?.rounds,
                       [FlowReviewRound(key: "flow|\(id.uuidString)|1", blocking: 1, advisory: 1, sentBack: true)])

        finishCoderTurn(id)
        await waitUntil("passed") { flow(id).status == .passed }
        XCTAssertEqual(reviewer.calls.map(\.key), ["flow|\(id.uuidString)|1", "flow|\(id.uuidString)|2"])
        XCTAssertEqual(flow(id).stage(.review)?.rounds.count, 2)
        XCTAssertEqual(flow(id).stage(.review)?.rounds.last?.sentBack, false)
        XCTAssertTrue(flow(id).events.contains { $0.text == "Review round 1 · 1 blocking → sent to coder" })

        // Advisory-only review passes at once.
        let host2 = FakeSessionHost(), rev2 = FakeReviewer()
        rev2.results = [.success([low("a"), low("b")])]
        host = host2; reviewer = rev2
        orch = makeOrchestrator()
        let id2 = try await create()
        await reachCoding(id2)
        finishCoderTurn(id2)
        await waitUntil("passed") { flow(id2).status == .passed }
        XCTAssertTrue(host2.sends.isEmpty)
        XCTAssertEqual(flow(id2).stage(.review)?.rounds,
                       [FlowReviewRound(key: "flow|\(id2.uuidString)|1", blocking: 0, advisory: 2, sentBack: false)])
    }

    func testFixAdvisoryFindingsAfterRelaunch() async throws {
        let kept = low("Keep this")
        var rejected = low("Dismiss this")
        rejected.status = .rejected
        reviewer.results = [.success([kept, rejected]), .success([])]
        let id = try await create(maxRounds: 1)
        await reachCoding(id)
        finishCoderTurn(id)
        await waitUntil("passed") { flow(id).status == .passed }
        orch.suspend()
        orch = makeOrchestrator()
        let key = try XCTUnwrap(flow(id).stage(.review)?.rounds.last?.key)
        orch.fixReviewFindings(id, roundKey: key, findings: [rejected])
        orch.fixReviewFindings(id, roundKey: "historical", findings: [kept])
        XCTAssertEqual(flow(id).status, .passed)
        orch.fixReviewFindings(id, roundKey: key, findings: [kept, rejected])
        orch.fixReviewFindings(id, roundKey: key, findings: [kept])
        await waitUntil("fix prompt") { host.sends.count == 1 }
        XCTAssertEqual(host.sends.first?.id, host.coder)
        XCTAssertTrue(host.sends.first?.prompt.contains("Keep this") == true)
        XCTAssertFalse(host.sends.first?.prompt.contains("Dismiss this") == true)
        XCTAssertEqual(flow(id).stage(.review)?.rounds.last?.sentBack, true)
        finishCoderTurn(id)
        await waitUntil("passed again") { flow(id).status == .passed }
        XCTAssertEqual(flow(id).stage(.review)?.rounds.count, 2)
        XCTAssertEqual(host.sends.count, 1)
    }

    func testRoundLimitNeedsUser() async throws {
        reviewer.fallback = [high()]
        let id = try await create(maxRounds: 2)
        await reachCoding(id)
        finishCoderTurn(id)
        await waitUntil("round 1 sent back") { host.sends.count == 1 }
        finishCoderTurn(id)
        await waitUntil("round limit") { flow(id).status == .needsUser(.roundLimit) }
        XCTAssertEqual(host.sends.count, 1)
        XCTAssertEqual(flow(id).stage(.review)?.rounds.map(\.sentBack), [true, false])
        XCTAssertEqual(flow(id).stage(.review)?.state, .needsUser)

        orch.sendBackAgain(id)
        await waitUntil("round 2 sent back") { host.sends.count == 2 }
        XCTAssertEqual(flow(id).status, .coding)
        XCTAssertEqual(flow(id).stage(.review)?.rounds.map(\.sentBack), [true, true])
        finishCoderTurn(id)
        await waitUntil("round 3 reviewed") { reviewer.calls.count == 3 && flow(id).status == .needsUser(.roundLimit) }
        XCTAssertEqual(reviewer.calls.last?.key, "flow|\(id.uuidString)|3")
    }

    /// Reaches the round limit (max 1 round) with two blocking findings.
    private func reachRoundLimit() async throws -> UUID {
        reviewer.fallback = [high("Null deref"), high("Leak")]
        let id = try await create(maxRounds: 1)
        await reachCoding(id)
        finishCoderTurn(id)
        await waitUntil("round limit") { flow(id).status == .needsUser(.roundLimit) }
        XCTAssertTrue(host.sends.isEmpty)
        return id
    }

    func testSendBackAgainLeavesOutRejectedFindings() async throws {
        let id = try await reachRoundLimit()
        var leak = high("Leak")
        leak.status = .rejected
        orch.sendBackAgain(id, findings: [high("Null deref"), leak, low("Style")])
        await waitUntil("sent back") { host.sends.count == 1 }
        let prompt = host.sends[0].prompt
        XCTAssertTrue(prompt.contains("Null deref"), prompt)
        XCTAssertFalse(prompt.contains("Leak"), prompt)
        XCTAssertFalse(prompt.contains("Style"), prompt)
        XCTAssertEqual(flow(id).status, .coding)
    }

    func testSendBackAgainWithEveryFindingRejectedSendsNothing() async throws {
        let id = try await reachRoundLimit()
        var a = high("Null deref"), b = high("Leak")
        a.status = .rejected; b.status = .rejected
        orch.sendBackAgain(id, findings: [a, b])
        await settle()
        XCTAssertTrue(host.sends.isEmpty)
        XCTAssertEqual(flow(id).status, .needsUser(.roundLimit))
        XCTAssertEqual(flow(id).stage(.review)?.rounds.map(\.sentBack), [false])
    }

    func testObserversAreAllNotified() async throws {
        var a: [UUID] = [], b: [UUID] = []
        let tokenA = orch.addObserver { a.append($0) }
        orch.addObserver { b.append($0) }
        let id = try await create()
        XCTAssertTrue(a.contains(id))
        XCTAssertTrue(b.contains(id))
        XCTAssertFalse(history[id, default: []].isEmpty, "onChange still works")
        orch.removeObserver(tokenA)
        let before = a.count
        orch.stop(id)
        XCTAssertEqual(a.count, before)
        XCTAssertEqual(b.last, id)
    }

    func testPauseStopsBeforeCodeAndFirstReviewOnly() async throws {
        reviewer.results = [.success([high()]), .success([])]
        let id = try await create(pause: true)
        await writeSpec(id, "spec")
        orch.approveSpec(id)
        await waitUntil("paused before code") { flow(id).status == .paused }
        XCTAssertEqual(host.starts.count, 1)
        XCTAssertEqual(flow(id).stage(.code)?.state, .pending)

        orch.continueFlow(id)
        await waitUntil("coder start") { host.starts.count == 2 }
        XCTAssertEqual(flow(id).status, .coding)
        finishCoderTurn(id)
        await waitUntil("paused before review") { flow(id).status == .paused }
        XCTAssertTrue(reviewer.calls.isEmpty)

        orch.continueFlow(id)
        await waitUntil("round 1 sent back") { host.sends.count == 1 }
        finishCoderTurn(id)
        await waitUntil("passed") { flow(id).status == .passed }
        XCTAssertEqual(history[id]?.filter { $0 == .paused }.count, 2)
        XCTAssertEqual(reviewer.calls.count, 2)
    }

    func testXalCoderGetsFullContextInFixPrompt() async throws {
        host.xalProfiles = ["p-code"]
        reviewer.results = [.success([high()]), .success([])]
        let id = try await create()
        await reachCoding(id, spec: "THE SPEC")
        finishCoderTurn(id)
        await waitUntil("fix prompt") { host.sends.count == 1 }
        let p = host.sends[0].prompt
        XCTAssertTrue(p.contains("THE SPEC"))
        XCTAssertTrue(p.contains("Add dark mode"))
        XCTAssertTrue(p.contains("1 file changed, 3 insertions(+)"))
        XCTAssertTrue(p.contains("Null deref"))
    }

    func testCoderFailureFailsTheFlow() async throws {
        let id = try await create()
        await reachCoding(id, spec: "THE SPEC")
        host.set(host.coder, .failed)
        await waitUntil("failed") { if case .failed = flow(id).status { return true } else { return false } }
        XCTAssertEqual(flow(id).stage(.code)?.state, .failed)
        XCTAssertTrue(reviewer.calls.isEmpty)
        XCTAssertEqual(flow(id).events.last?.level, "error")

        host.staleCallbackOnSend = true // the old .failed status must not fail the resumed turn
        orch.resume(id)
        await waitUntil("resent") { host.sends.count == 1 }
        await settle()
        XCTAssertEqual(host.sends[0].id, host.coder)
        XCTAssertEqual(host.sends[0].prompt, host.starts[1].prompt)
        XCTAssertEqual(flow(id).status, .coding)
        XCTAssertEqual(flow(id).stage(.code)?.state, .running)

        // A reviewer error also fails the flow.
        reviewer.results = [.failure(NSError(domain: "x", code: 1, userInfo: [NSLocalizedDescriptionKey: "boom"]))]
        finishCoderTurn(id)
        await waitUntil("review failed") { flow(id).status == .failed("boom") }
        XCTAssertEqual(flow(id).stage(.review)?.state, .failed)
    }

    func testEmptyDiffNeedsUser() async throws {
        reviewer.results = [.failure(ReviewEngineError.noReviewableFiles)]
        let id = try await create()
        await reachCoding(id)
        finishCoderTurn(id)
        await waitUntil("nothing to review") { flow(id).status == .needsUser(.nothingToReview) }
        XCTAssertTrue(host.sends.isEmpty)
        XCTAssertTrue(flow(id).stage(.review)?.rounds.isEmpty ?? false)
    }

    func testRunningStageIsInterruptedAfterReload() async throws {
        let id = try await create()
        let planner = host.planner
        XCTAssertEqual(flow(id).stage(.plan)?.state, .running)

        let host2 = FakeSessionHost()
        host = host2
        orch = makeOrchestrator()
        XCTAssertEqual(flow(id).status, .stopped)
        XCTAssertEqual(flow(id).stage(.plan)?.state, .interrupted)
        XCTAssertEqual(store.load().first?.status, .stopped)

        orch.resume(id)
        await waitUntil("plan resent") { host2.sends.count == 1 }
        XCTAssertEqual(host2.sends[0].id, planner)
        XCTAssertTrue(host2.sends[0].prompt.contains("Add dark mode"))
        XCTAssertEqual(flow(id).status, .planning)
        host2.complete(planner, "spec")
        await waitUntil("spec approval") { flow(id).status == .needsUser(.specApproval) }
    }

    func testDeleteCancelsAndCleansUp() async throws {
        let id = try await create()
        await orch.delete(id)
        XCTAssertEqual(host.cancelled, [host.planner])
        XCTAssertEqual(host.closed, [host.planner])
        XCTAssertEqual(ws.removed, ["/planner/1"])
        XCTAssertTrue(orch.flows.isEmpty)
        XCTAssertTrue(store.load().isEmpty)
        // Late callbacks for the deleted flow's session are ignored.
        host.complete(host.planner, "spec")
        await Task.yield()
        XCTAssertTrue(orch.flows.isEmpty)

        // Deleting during a review cancels the review task.
        reviewer.hang = true
        let host2 = FakeSessionHost()
        host = host2
        orch = makeOrchestrator()
        let id2 = try await create()
        await reachCoding(id2)
        finishCoderTurn(id2)
        await waitUntil("reviewing") { reviewer.calls.count == 1 }
        await orch.delete(id2)
        await waitUntil("review cancelled") { reviewer.cancellations == 1 }
        XCTAssertTrue(orch.flows.isEmpty)
        XCTAssertTrue(store.load().isEmpty)
    }

    func testStopDuringReviewThenResumeRerunsIt() async throws {
        reviewer.hang = true
        let id = try await create()
        await reachCoding(id)
        finishCoderTurn(id)
        await waitUntil("reviewing") { reviewer.calls.count == 1 }
        orch.stop(id)
        XCTAssertEqual(flow(id).status, .stopped)
        XCTAssertEqual(flow(id).stage(.review)?.state, .interrupted)
        await waitUntil("review cancelled") { reviewer.cancellations == 1 }
        XCTAssertEqual(flow(id).status, .stopped)

        reviewer.hang = false
        orch.resume(id)
        await waitUntil("passed") { flow(id).status == .passed }
        XCTAssertEqual(reviewer.calls.map(\.key), ["flow|\(id.uuidString)|1", "flow|\(id.uuidString)|1"])
    }

    func testAgentWaitingIsSurfaced() async throws {
        let id = try await create()
        host.set(host.planner, .needsApproval)
        await waitUntil("agent waiting") { flow(id).status == .needsUser(.agentWaiting) }
        host.set(UUID(), .needsInput) // not this flow's session
        host.set(host.planner, .working)
        await waitUntil("planning again") { flow(id).status == .planning }

        await reachCoding(id)
        host.set(host.coder, .needsInput)
        await waitUntil("agent waiting") { flow(id).status == .needsUser(.agentWaiting) }
        host.set(host.coder, .working)
        await waitUntil("coding again") { flow(id).status == .coding }
        finishCoderTurn(id)
        await waitUntil("passed") { flow(id).status == .passed }
    }

    func testMarkFinishedRemovesPlannerWorktree() async throws {
        let id = try await create()
        orch.markFinished(id, outcome: "Discarded")
        await waitUntil("worktree removed") { ws.removed == ["/planner/1"] }
        XCTAssertEqual(flow(id).status, .finished("Discarded"))
        XCTAssertNil(flow(id).plannerWorktree)
    }

    // MARK: Fix round 1

    func testStaleIdleDuringSendDoesNotEndTheTurn() async throws {
        host.staleCallbackOnSend = true
        reviewer.results = [.success([high()]), .success([])]
        let id = try await create()
        host.complete(host.planner, "## Questions\n1. Which DB? — Guess: SQLite")
        await waitUntil("questions") { flow(id).status == .needsUser(.questions) }

        orch.answerQuestions(id, answers: [nil])
        await waitUntil("answers sent") { host.sends.count == 1 }
        await settle()
        XCTAssertEqual(flow(id).status, .planning)
        XCTAssertEqual(flow(id).specVersions, 0)
        host.complete(host.planner, "spec one")
        await waitUntil("v1") { flow(id).specVersions == 1 && flow(id).status == .needsUser(.specApproval) }

        orch.requestChanges(id, feedback: "shorter")
        await waitUntil("revise sent") { host.sends.count == 2 }
        await settle()
        XCTAssertEqual(flow(id).status, .planning)
        XCTAssertEqual(flow(id).specVersions, 1)
        host.complete(host.planner, "spec two")
        await waitUntil("v2") { flow(id).specVersions == 2 && flow(id).status == .needsUser(.specApproval) }
        XCTAssertEqual(orch.spec(id), "spec two")

        orch.approveSpec(id)
        await waitUntil("coder start") { host.starts.count == 2 }
        finishCoderTurn(id)
        await waitUntil("fix sent") { host.sends.count == 3 }
        await settle()
        XCTAssertEqual(flow(id).status, .coding)
        XCTAssertEqual(reviewer.calls.count, 1)
        finishCoderTurn(id)
        await waitUntil("passed") { flow(id).status == .passed }
        XCTAssertEqual(reviewer.calls.count, 2)
    }

    func testStaleCallbacksForNonAwaitedSessionsAreIgnored() async throws {
        reviewer.hang = true
        let id = try await create()
        await reachCoding(id)
        host.set(host.planner, .idle)
        host.set(host.planner, .failed)
        await settle()
        XCTAssertEqual(flow(id).status, .coding)
        XCTAssertEqual(host.starts.count, 2)

        finishCoderTurn(id)
        await waitUntil("reviewing") { reviewer.calls.count == 1 }
        host.set(host.coder, .idle)
        host.set(host.coder, .done)
        host.set(host.coder, .needsApproval)
        await settle()
        XCTAssertEqual(flow(id).status, .reviewing)
        XCTAssertEqual(reviewer.calls.count, 1)
        orch.stop(id)
    }

    func testRepeatedCallsAreNoOps() async throws {
        let id = try await create(pause: true)
        await writeSpec(id, "spec")
        orch.approveSpec(id)
        orch.approveSpec(id)
        XCTAssertEqual(flow(id).status, .paused)
        orch.continueFlow(id)
        orch.continueFlow(id)
        await waitUntil("coder start") { host.starts.count == 2 }
        await settle()
        XCTAssertEqual(host.starts.count, 2)

        orch.stop(id)
        orch.resume(id)
        orch.resume(id)
        await waitUntil("resent") { host.sends.count == 1 }
        await settle()
        XCTAssertEqual(host.sends.count, 1)
        XCTAssertEqual(flow(id).status, .coding)

        // Approve twice without pause starts one coder.
        host = FakeSessionHost()
        orch = makeOrchestrator()
        let id2 = try await create()
        await writeSpec(id2, "spec")
        orch.approveSpec(id2)
        orch.approveSpec(id2)
        await waitUntil("coder start") { host.starts.count == 2 }
        await settle()
        XCTAssertEqual(host.starts.count, 2)
    }

    func testStopDuringSessionStartThenResumeKeepsOneSession() async throws {
        let id = try await create()
        await writeSpec(id, "spec")
        host.holdStarts = true
        orch.approveSpec(id)
        await waitUntil("first coder starting") { host.pendingStarts.count == 1 }
        orch.stop(id)
        XCTAssertEqual(flow(id).status, .stopped)
        XCTAssertEqual(flow(id).stage(.code)?.state, .interrupted)
        orch.resume(id)
        await waitUntil("second coder starting") { host.pendingStarts.count == 2 }
        let stale = host.starts[1].id, live = host.starts[2].id

        host.releaseStart()
        await waitUntil("stale session cancelled") { host.cancelled == [stale] }
        XCTAssertNil(flow(id).stage(.code)?.sessionID)
        host.releaseStart()
        await waitUntil("live session attached") { flow(id).stage(.code)?.sessionID == live }
        XCTAssertEqual(flow(id).status, .coding)
        XCTAssertEqual(host.cancelled, [stale])

        host.complete(stale, "late")
        await settle()
        XCTAssertEqual(flow(id).status, .coding)
        host.complete(live, "done")
        await waitUntil("passed") { flow(id).status == .passed }
        XCTAssertEqual(reviewer.calls.first?.worktree, "/wt/\(live.uuidString)")
    }

    func testStopWhileXalDiffRunsSendsNoStaleFixPrompt() async throws {
        host.xalProfiles = ["p-code"]
        ws.holdDiff = true
        reviewer.results = [.success([high()]), .success([])]
        let id = try await create()
        await reachCoding(id)
        finishCoderTurn(id)
        await waitUntil("diff running") { ws.pendingDiffs.count == 1 }
        orch.stop(id)
        orch.resume(id)
        await waitUntil("resent") { host.sends.count == 1 }
        ws.releaseDiff()
        await settle()
        XCTAssertEqual(host.sends.count, 1)
        XCTAssertEqual(flow(id).status, .coding)
    }

    // MARK: Final-review fixes

    func testDeletedCoderSessionFailsTheFlow() async throws {
        let id = try await create()
        await reachCoding(id)
        host.delete(host.coder)
        await waitUntil("failed") { if case .failed = flow(id).status { return true }; return false }
        XCTAssertEqual(flow(id).status, .failed("The coder session was deleted"))
        XCTAssertEqual(flow(id).stage(.code)?.state, .failed)
    }

    func testDeletedPlannerSessionFailsTheFlow() async throws {
        let id = try await create()
        host.delete(host.planner)
        await waitUntil("failed") { if case .failed = flow(id).status { return true }; return false }
        XCTAssertEqual(flow(id).status, .failed("The planner session was deleted"))
    }

    func testFailureCarriesTheSessionError() async throws {
        let id = try await create()
        await reachCoding(id)
        host.errors[host.coder] = "Agent process exited with code 3: boom"
        host.set(host.coder, .failed)
        await waitUntil("failed") { if case .failed = flow(id).status { return true }; return false }
        XCTAssertEqual(flow(id).status, .failed("The coder session failed: Agent process exited with code 3: boom"))

        // A send the session refused also names its error.
        host.errors[host.coder] = "Could not start Xal"
        host.rejectSends = true
        host.statuses[host.coder] = .idle
        orch.resume(id)
        await waitUntil("failed again") { flow(id).status == .failed("The coder did not accept the prompt: Could not start Xal") }
    }

    func testSpecIsTakenFromTheTurnsSpecMessage() async throws {
        let id = try await create()
        let spec = "## Goal\nDark mode.\n\n## Approach\nA theme switch.\n\n## Changes\n- Theme.swift"
        host.turnReplies[host.planner] = ["Let me look around.", spec, "I couldn't write SPEC.md; the spec is above."]
        host.complete(host.planner, "I couldn't write SPEC.md; the spec is above.")
        await waitUntil("spec approval") { flow(id).status == .needsUser(.specApproval) }
        XCTAssertEqual(orch.spec(id), spec)
    }

    func testCurrentSessionAndModelComeFromTheHost() async throws {
        let id = try await create()
        await reachCoding(id)
        let fix = UUID()
        host.aliases[host.coder] = fix
        host.models[fix] = "reported-model"
        XCTAssertEqual(orch.currentSession(host.coder), fix)
        XCTAssertEqual(orch.currentModel(host.coder), "reported-model")
        XCTAssertNil(orch.currentModel(host.planner))
    }

    func testPlannerWorktreeOfAStaleLaunchIsRemoved() async throws {
        ws.holdMake = true
        let task = Task { try await create() }
        await waitUntil("first make") { ws.pendingMakes.count == 1 }
        let id = try XCTUnwrap(orch.flows.first?.id)
        orch.stop(id)
        orch.resume(id)
        await waitUntil("second make") { ws.pendingMakes.count == 2 }
        ws.releaseMake() // the stale launch's worktree
        await waitUntil("stale worktree removed") { ws.removed == ["/planner/1"] }
        XCTAssertNil(flow(id).plannerWorktree)
        ws.releaseMake()
        _ = try await task.value
        await waitUntil("planner started") { host.starts.count == 1 }
        XCTAssertEqual(flow(id).plannerWorktree, "/planner/2")
        XCTAssertEqual(host.starts[0].worktree, .readOnlyAt(path: "/planner/2"))
        XCTAssertEqual(ws.removed, ["/planner/1"])
    }

    func testStaleSendDoesNotStartTheNextTurn() async throws {
        let id = try await create()
        await reachCoding(id)
        host.set(host.coder, .failed)
        await waitUntil("failed") { if case .failed = flow(id).status { return true }; return false }
        host.holdSends = true
        orch.resume(id)
        await waitUntil("first send held") { host.pendingSends.count == 1 }
        orch.stop(id)
        host.statuses[host.coder] = .failed
        orch.resume(id)
        await waitUntil("second send held") { host.pendingSends.count == 2 }
        host.releaseSend() // the stale send: the session now looks active
        await settle()
        // The previous turn's end, reported before the live send went through, must not end the live turn.
        host.set(host.coder, .idle)
        await settle()
        XCTAssertEqual(flow(id).status, .coding)
        XCTAssertTrue(reviewer.calls.isEmpty)
        host.releaseSend()
        await settle()
        host.complete(host.coder, "done")
        await waitUntil("passed") { flow(id).status == .passed }
    }

    func testDeleteRemovesTheFlowsStoredReviews() async throws {
        let id = try await create()
        await orch.delete(id)
        XCTAssertEqual(reviewer.removedFlows, [id])
    }

    func testReviewProgressIsReported() async throws {
        reviewer.holdReviews = true
        reviewer.progress = ["Analyzing batch 1 of 2", "Analyzing batch 2 of 2"]
        let id = try await create()
        await reachCoding(id)
        finishCoderTurn(id)
        await waitUntil("review running") { reviewer.pendingReviews.count == 1 }
        XCTAssertEqual(orch.reviewProgress(id), "Analyzing batch 2 of 2")
        reviewer.releaseReview()
        await waitUntil("passed") { flow(id).status == .passed }
        XCTAssertNil(orch.reviewProgress(id))
    }

    // MARK: Token usage

    private func tokens(_ input: Int, _ output: Int, cached: Int = 0) -> TokenUsage {
        TokenUsage(input: input, output: output, cachedInput: cached)
    }

    /// The tokens each stage's entries hold (nil = a turn or review that reported none).
    private func stageTokens(_ id: UUID, _ kind: FlowStageKind) -> [TokenUsage?] {
        flow(id).stage(kind)?.usage.map(\.tokens) ?? []
    }

    func testUsageTotalsCoverPlannerFollowUpsCoderFixesAndReviewRounds() async throws {
        reviewer.results = [.success([high()]), .success([])]
        reviewer.usageReports = [tokens(300, 30), tokens(500, 50)] // two batches, as a running total
        let id = try await create()
        host.turnUsages[host.planner] = tokens(1000, 100)
        await writeSpec(id, "spec one")
        orch.requestChanges(id, feedback: "shorter")
        await waitUntil("revise sent") { host.sends.count == 1 }
        host.turnUsages[host.planner] = tokens(400, 40)
        host.complete(host.planner, "spec two")
        await waitUntil("v2") { flow(id).specVersions == 2 && flow(id).status == .needsUser(.specApproval) }
        orch.approveSpec(id)
        await waitUntil("coder start") { host.starts.count == 2 }
        host.turnUsages[host.coder] = tokens(2000, 200)
        finishCoderTurn(id)
        await waitUntil("fix prompt") { host.sends.count == 2 }
        host.turnUsages[host.coder] = tokens(600, 60)
        finishCoderTurn(id)
        await waitUntil("passed") { flow(id).status == .passed }

        XCTAssertEqual(stageTokens(id, .plan), [tokens(1000, 100), tokens(400, 40)])
        XCTAssertEqual(stageTokens(id, .code), [tokens(2000, 200), tokens(600, 60)])
        XCTAssertEqual(stageTokens(id, .review), [tokens(500, 50), tokens(500, 50)],
                       "each round keeps the running total its batches reported, not their sum")
        XCTAssertEqual(flow(id).usage(.plan).total, 1540)
        XCTAssertEqual(flow(id).usage(.code).total, 2860)
        XCTAssertEqual(flow(id).usage(.review).total, 1100)
        let total = flow(id).totalUsage
        XCTAssertEqual(total.total, 5500)
        XCTAssertEqual(total.reported, 6)
        XCTAssertFalse(total.isPartial)
        XCTAssertFalse(total.isUnavailable)
    }

    func testUsageOfAXalFixRoundComesFromTheSessionThatAnswered() async throws {
        host.xalProfiles = ["p-code"]
        reviewer.results = [.success([high()]), .success([])]
        let id = try await create()
        await reachCoding(id)
        host.turnUsages[host.coder] = tokens(2000, 200)
        finishCoderTurn(id)
        await waitUntil("fix prompt") { host.sends.count == 1 }
        // The fix round runs in a new session that answers for the coder.
        let fix = UUID()
        host.aliases[host.coder] = fix
        host.turnUsages[fix] = tokens(600, 60)
        finishCoderTurn(id)
        await waitUntil("passed") { flow(id).status == .passed }
        XCTAssertEqual(stageTokens(id, .code), [tokens(2000, 200), tokens(600, 60)])
        XCTAssertEqual(flow(id).usage(.code).total, 2860)
    }

    func testRepeatedReportsOfTheSameWorkAreNotCountedTwice() async throws {
        reviewer.results = [.success([])]
        reviewer.usageReports = [tokens(300, 30), tokens(300, 30), tokens(300, 30)] // one batch, the same total again
        let id = try await create()
        // The same turn's counts, read again after the agent reported more, replace the entry instead of adding to it.
        let turn = try XCTUnwrap(orch.awaiting[id])
        host.turnUsages[host.planner] = tokens(1000, 100)
        orch.recordTurnUsage(id, turn)
        host.turnUsages[host.planner] = tokens(1200, 120)
        orch.recordTurnUsage(id, turn)
        XCTAssertEqual(stageTokens(id, .plan), [tokens(1200, 120)])
        XCTAssertEqual(flow(id).stage(.plan)?.usage.map(\.id), ["\(host.planner.uuidString)#1"], "one entry per turn")

        await writeSpec(id, "spec")
        orch.approveSpec(id)
        await waitUntil("coder start") { host.starts.count == 2 }
        host.turnUsages[host.coder] = tokens(2000, 200)
        reviewer.holdReviews = true
        finishCoderTurn(id)
        await waitUntil("review running") { reviewer.pendingReviews.count == 1 }
        orch.stop(id) // the review is cut off with the total it had reported
        reviewer.releaseReview()
        await settle()
        XCTAssertEqual(stageTokens(id, .code), [tokens(2000, 200)])
        XCTAssertEqual(stageTokens(id, .review), [tokens(300, 30)])
        XCTAssertEqual(flow(id).stage(.review)?.usage.map(\.id), ["flow|\(id.uuidString)|1#1"])
        XCTAssertEqual(flow(id).totalUsage.total, 3850)
    }

    func testInterruptedTurnsAndReviewsKeepWhatTheyReported() async throws {
        let id = try await create()
        await reachCoding(id)
        host.turnUsages[host.coder] = tokens(2000, 200)
        orch.stop(id) // the coder's turn is cut off
        XCTAssertEqual(stageTokens(id, .code), [tokens(2000, 200)])

        // A review stopped half way keeps the counts its first batch had reported.
        orch.resume(id)
        await waitUntil("resent") { host.sends.count == 1 }
        host.turnUsages[host.coder] = tokens(500, 50)
        finishCoderTurn(id)
        reviewer.usageReports = [tokens(100, 10), tokens(250, 25)]
        reviewer.holdReviews = true
        await waitUntil("review running") { reviewer.pendingReviews.count == 1 }
        orch.stop(id)
        XCTAssertEqual(stageTokens(id, .code), [tokens(2000, 200), tokens(500, 50)])
        XCTAssertEqual(stageTokens(id, .review), [tokens(250, 25)])
        XCTAssertFalse(flow(id).usage(.review).isPartial)
        reviewer.releaseReview()
        await settle()
    }

    func testMissingCountsReadAsUnavailableAndMarkTheTotalPartial() async throws {
        reviewer.results = [.success([])]
        let id = try await create()
        await writeSpec(id, "spec")          // the planner reported nothing
        orch.approveSpec(id)
        await waitUntil("coder start") { host.starts.count == 2 }
        host.turnUsages[host.coder] = tokens(2000, 200)
        finishCoderTurn(id)                  // nor did the reviewer
        await waitUntil("passed") { flow(id).status == .passed }

        XCTAssertEqual(stageTokens(id, .plan), [nil])
        XCTAssertEqual(stageTokens(id, .review), [nil])
        XCTAssertTrue(flow(id).usage(.plan).isUnavailable)
        XCTAssertTrue(flow(id).usage(.review).isUnavailable)
        XCTAssertEqual(flow(id).usage(.code).total, 2200)
        XCTAssertFalse(flow(id).usage(.code).isPartial)
        let total = flow(id).totalUsage
        XCTAssertEqual(total.total, 2200)
        XCTAssertEqual(total.reported, 1)
        XCTAssertEqual(total.unreported, 2)
        XCTAssertTrue(total.isPartial)
        XCTAssertFalse(total.isUnavailable)
    }

    func testUsageIsSavedAndKeptAcrossAReload() async throws {
        reviewer.results = [.success([])]
        reviewer.usageReports = [tokens(300, 30)]
        let id = try await create()
        host.turnUsages[host.planner] = tokens(1000, 100)
        await writeSpec(id, "spec")
        orch.approveSpec(id)
        await waitUntil("coder start") { host.starts.count == 2 }
        host.turnUsages[host.coder] = tokens(2000, 200)
        finishCoderTurn(id)
        await waitUntil("passed") { flow(id).status == .passed }

        let saved = try XCTUnwrap(store.load().first { $0.id == id })
        XCTAssertEqual(saved.stage(.plan)?.usage, [FlowUsageEntry(id: "\(host.planner.uuidString)#1", tokens: tokens(1000, 100))])
        XCTAssertEqual(saved.stage(.review)?.usage.map(\.id), ["flow|\(id.uuidString)|1#1"])
        XCTAssertEqual(saved.totalUsage.total, 3630)

        host = FakeSessionHost(); reviewer = FakeReviewer()
        orch = makeOrchestrator()
        XCTAssertEqual(flow(id).totalUsage.total, 3630)
        XCTAssertFalse(flow(id).totalUsage.isPartial)
    }

    func testASendThatNeverRanLeavesNoEntry() async throws {
        let id = try await create()
        await reachCoding(id)
        host.set(host.coder, .failed)
        await waitUntil("failed") { if case .failed = flow(id).status { return true }; return false }
        // A resume is held, the flow is stopped and resumed again, and the stale send is released.
        host.holdSends = true
        orch.resume(id)
        await waitUntil("first send held") { host.pendingSends.count == 1 }
        orch.stop(id)
        orch.resume(id)
        await waitUntil("second send held") { host.pendingSends.count == 2 }
        host.releaseSend() // the stale send: its turn never ran
        await settle()
        host.releaseSend()
        await settle()
        host.complete(host.coder, "done")
        await waitUntil("passed") { flow(id).status == .passed }
        XCTAssertEqual(flow(id).stage(.code)?.usage.count, 2, "the initial turn and the live one, not the stale send")
        XCTAssertEqual(stageTokens(id, .code), [nil, nil])
    }

    func testAskTheCoderWhenThereIsNothingToReview() async throws {
        reviewer.results = [.failure(ReviewEngineError.noReviewableFiles), .success([])]
        let id = try await create()
        await reachCoding(id)
        orch.askCoder(id, message: "ignored while coding")
        XCTAssertTrue(host.sends.isEmpty)
        finishCoderTurn(id)
        await waitUntil("nothing to review") { flow(id).status == .needsUser(.nothingToReview) }

        orch.askCoder(id, message: "You changed nothing. Implement the spec.")
        await waitUntil("sent") { host.sends.count == 1 }
        XCTAssertEqual(host.sends[0].id, host.coder)
        XCTAssertEqual(host.sends[0].prompt, "You changed nothing. Implement the spec.")
        XCTAssertEqual(flow(id).status, .coding)
        XCTAssertEqual(flow(id).stage(.review)?.state, .pending)
        await settle()
        host.complete(host.coder, "Now implemented.")
        await waitUntil("passed") { flow(id).status == .passed }
        XCTAssertEqual(reviewer.calls.count, 2)
    }
}
