import XCTest
import AppKit
import IDEmAgents
import IDEmCodeReview
import IDEmCore
import IDEmTasks
@testable import IDEmFlows

@MainActor
final class FlowsPanelTests: XCTestCase {
    private var store: FlowStore!
    private var host: FakeSessionHost!
    private var orch: FlowOrchestrator!
    private var workspace = FakeWorkspace()

    static let profiles: [AgentProfile] = AgentProfile.builtIns.filter { ["claude", "codex", "xal"].contains($0.id) }
    private let plan = FlowStageChoice(profileID: "claude", model: "plan-model")
    private let code = FlowStageChoice(profileID: "codex", model: "code-model")
    private let review = FlowStageChoice(profileID: "claude", model: "review-model")

    override func setUp() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("panel-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        store = FlowStore(directory: dir)
        host = FakeSessionHost()
    }

    private func flow(_ title: String, _ status: FlowStatus, plan: FlowStageState = .done, code: FlowStageState = .pending,
                      review: FlowStageState = .pending, rounds: [FlowReviewRound] = [], questions: [FlowQuestion] = [],
                      specVersions: Int = 0, ago: TimeInterval = 0) -> Flow {
        let start = Date().addingTimeInterval(-600 - ago)
        return Flow(title: title, task: "Do \(title)", baseCommit: "base123", createdAt: start, updatedAt: start.addingTimeInterval(300),
                    status: status, maxRounds: 3, pauseBetweenStages: false,
                    stages: [FlowStage(kind: .plan, choice: self.plan, sessionID: UUID(), state: plan, startedAt: start, endedAt: start.addingTimeInterval(60)),
                             FlowStage(kind: .code, choice: self.code, sessionID: code == .pending ? nil : UUID(), state: code,
                                       startedAt: code == .pending ? nil : start.addingTimeInterval(60)),
                             FlowStage(kind: .review, choice: self.review, state: review, rounds: rounds)],
                    questions: questions, specVersions: specVersions)
    }

    /// Saves the flows, then starts an orchestrator on them.
    private func seed(_ flows: [Flow], specs: [UUID: String] = [:]) -> FlowOrchestrator {
        for f in flows { try? store.save(f) }
        for (id, s) in specs {
            let n = flows.first { $0.id == id }?.specVersions ?? 1
            for v in 1...max(1, n) { try? store.writeSpec(v == n ? s : "## Goal\nOlder v\(v)", flow: id, version: v) }
        }
        orch = FlowOrchestrator(store: store, sessions: host, reviewer: FakeReviewer(), workspace: workspace)
        return orch
    }

    private func panel(_ o: FlowOrchestrator) -> FlowsPanel {
        let p = FlowsPanel(orchestrator: o, profiles: Self.profiles, defaults: ["plan": plan, "code": code, "review": review],
                           maxRounds: 3, advertisedModels: { id in id == "codex" ? ["gpt-5-codex", "o3"] : ["opus-4.5", "sonnet-4.5"] })
        p.frame = NSRect(x: 0, y: 0, width: 1100, height: 700)
        p.layoutSubtreeIfNeeded()
        return p
    }

    func testRunningRowsKeepIndependentIndicatorsAcrossRefreshes() {
        let list = FlowListView()
        var first = flow("First", .coding, code: .running)
        let second = flow("Second", .reviewing, code: .done, review: .running)
        list.set([first, second], selected: second.id)
        let firstRow = list.rows[0]
        let secondRow = list.rows[1]
        XCTAssertFalse(firstRow.spinner === secondRow.spinner)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        XCTAssertEqual(firstRow.spinner.isHidden, reduceMotion)
        XCTAssertEqual(secondRow.spinner.isHidden, reduceMotion)

        list.set([first, second], selected: first.id)
        XCTAssertTrue(list.rows[0] === firstRow)
        XCTAssertTrue(list.rows[1] === secondRow)
        XCTAssertEqual(firstRow.spinner.isHidden, reduceMotion)
        XCTAssertEqual(secondRow.spinner.isHidden, reduceMotion)

        first.status = .needsUser(.agentWaiting)
        list.set([first, second], selected: first.id)
        XCTAssertTrue(list.rows[0] === firstRow)
        XCTAssertTrue(firstRow.spinner.isHidden)
        XCTAssertTrue(list.rows[1] === secondRow)
        XCTAssertEqual(secondRow.spinner.isHidden, reduceMotion)
        for status in [FlowStatus.planning, .coding, .reviewing] {
            let row = FlowListRow(flow: flow("Working", status))
            row.updateIndicator(reduceMotion: false)
            XCTAssertFalse(row.spinner.isHidden)
            XCTAssertTrue(row.icon.isHidden)
            row.updateIndicator(reduceMotion: true)
            XCTAssertTrue(row.spinner.isHidden)
            XCTAssertFalse(row.icon.isHidden)
            XCTAssertNotNil(row.icon.image)
        }
    }

    func testRailShowsEachStageState() {
        let f = flow("CSV export", .stopped, code: .done, review: .pending,
                     rounds: [FlowReviewRound(key: "k1", blocking: 2, advisory: 1, sentBack: true)], specVersions: 1)
        let o = seed([f])
        o.update(f.id) { fl in
            fl.status = .reviewing
            fl.update(.review) { $0.state = .running; $0.startedAt = Date() }
        }
        let p = panel(o)
        p.select(f.id)
        let labels = p.rail.labels
        XCTAssertEqual(labels.count, 4)
        XCTAssertTrue(labels[2].contains("Review"), labels[2])
        XCTAssertTrue(labels[2].contains("2/3"), labels[2])
        XCTAssertTrue(labels[1].contains("code-model"), labels[1])
        let nodes = p.rail.nodes
        XCTAssertEqual(nodes[0].cue.symbol, "checkmark.circle")
        XCTAssertEqual(nodes[0].cue.label, "Done")
        XCTAssertEqual(nodes[2].cue.symbol, "gearshape")
        XCTAssertTrue(nodes[2].cue.spins, "a running stage shows the spinner")
        XCTAssertEqual(nodes[3].cue.symbol, "circle")
        XCTAssertTrue(p.headerButtonTitles.contains("Stop"))
    }

    func testRailShowsTheSharedCueOfEveryStageState() {
        let expected: [FlowStageState: (String, Bool)] = [
            .pending: ("circle", false), .running: ("gearshape", true), .done: ("checkmark.circle", false),
            .needsUser: ("exclamationmark.triangle", false), .failed: ("xmark.circle", false), .interrupted: ("stop.circle", false),
        ]
        for (state, cue) in expected {
            let status = FlowStatusView()
            status.show(FlowFormat.stageCue(state), reduceMotion: false)
            XCTAssertEqual(status.cue?.symbol, cue.0)
            XCTAssertEqual(status.spinner.isHidden, !cue.1)
            XCTAssertEqual(status.icon.isHidden, cue.1)
            XCTAssertEqual(status.icon.image?.accessibilityDescription, status.cue?.label)
            if cue.1 { status.show(FlowFormat.stageCue(state), reduceMotion: true); XCTAssertFalse(status.icon.isHidden) }
        }
        for status in [FlowStatus.planning, .coding, .reviewing] {
            XCTAssertTrue(FlowFormat.statusCue(status).spins)
        }
        for status in [FlowStatus.needsUser(.questions), .paused, .passed, .finished("Merged"), .stopped, .failed("boom")] {
            XCTAssertFalse(FlowFormat.statusCue(status).spins, "\(status)")
        }
    }

    func testUsageOverviewShowsEveryStageAndTheTotal() {
        var f = flow("Tokens", .passed, code: .done, review: .done, specVersions: 1)
        f.update(.plan) { $0.usage = [FlowUsageEntry(id: "p#1", tokens: TokenUsage(input: 1000, output: 100))] }
        // The coder's first turn reported nothing, the second did.
        f.update(.code) { $0.usage = [FlowUsageEntry(id: "c#1"), FlowUsageEntry(id: "c#2", tokens: TokenUsage(input: 2000, output: 200))] }
        f.update(.review) { $0.usage = [FlowUsageEntry(id: "r#1", tokens: TokenUsage(input: 300, output: 30))] }
        let p = panel(seed([f]))
        p.select(f.id)
        XCTAssertEqual(p.usageView.text, "Plan 1,100  ·  Code 2,200 (partial)  ·  Review 330  ·  Total 3,630 (partial)")
        XCTAssertTrue(p.usageView.isPartial)
        // It lives in the header: the same line whichever tab is open.
        for tab in 0..<4 {
            p.showTab(tab)
            XCTAssertEqual(p.usageView.text, "Plan 1,100  ·  Code 2,200 (partial)  ·  Review 330  ·  Total 3,630 (partial)")
        }
    }

    func testUsageOverviewShowsUnavailableAndNotStartedStages() {
        let older = flow("Older", .stopped, plan: .done, code: .pending)   // ran before counts were kept
        let fresh = flow("Fresh", .planning, plan: .running)
        let p = panel(seed([older, fresh]))
        p.select(older.id)
        XCTAssertEqual(p.usageView.text, "Plan Unavailable  ·  Code —  ·  Review —  ·  Total Unavailable")
        XCTAssertFalse(p.usageView.isPartial)
        p.select(fresh.id)
        XCTAssertEqual(p.usageView.text, "Plan Unavailable  ·  Code —  ·  Review —  ·  Total Unavailable")
    }

    func testSpecTabShowsApproveForPendingSpec() {
        let f = flow("Dark mode", .needsUser(.specApproval), plan: .needsUser, specVersions: 2)
        let p = panel(seed([f], specs: [f.id: "## Goal\nDark mode everywhere"]))
        p.select(f.id)
        p.showTab(0)
        let titles = p.specView.buttonTitles
        for t in ["Approve", "Edit…", "Ask for changes"] { XCTAssertTrue(titles.contains(t), "\(t) missing from \(titles)") }
        XCTAssertTrue(p.specView.shownSpec.contains("Dark mode everywhere"))
        XCTAssertEqual(p.specView.versionTitles.count, 2)
    }

    func testQuestionsFormHasOneFieldPerQuestion() {
        let qs = [FlowQuestion(text: "Which formats?", guess: "CSV only"), FlowQuestion(text: "Where?", guess: "Reports page"),
                  FlowQuestion(text: "Limit?", guess: "None")]
        let f = flow("Export", .needsUser(.questions), plan: .needsUser, questions: qs)
        let p = panel(seed([f]))
        p.select(f.id)
        XCTAssertEqual(p.specView.questionFields.count, 3)
        XCTAssertEqual(p.specView.questionFields.map { $0.placeholderAttributedString?.string }, ["CSV only", "Reports page", "None"])
        XCTAssertTrue(p.specView.buttonTitles.contains("Use best guesses"))
        XCTAssertTrue(p.specView.buttonTitles.contains("Send answers"))
    }

    func testAnsweringOpenQuestionsUnderTheSpecRequestsChanges() async {
        let f = flow("Tenant filter", .needsUser(.specApproval), plan: .needsUser, specVersions: 1)
        let spec = "## Goal\nFilter by tenant\n\n## Open questions\n- Should admins see all tenants?"
        let p = panel(seed([f], specs: [f.id: spec]))
        p.select(f.id)
        guard let box = p.specView.openAnswersView else { return XCTFail("no answer box under the open questions") }
        box.string = "Yes, admins see all."
        p.specView.submitOpenAnswers()
        let planner = f.stage(.plan)!.sessionID!
        let deadline = Date().addingTimeInterval(2)
        while host.sends.isEmpty, Date() < deadline { try? await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(host.sends.first?.id, planner)
        XCTAssertTrue(host.sends.first?.prompt.contains("Yes, admins see all.") ?? false)
        XCTAssertEqual(orch.flows.first?.status, .planning)
    }

    func testNewFlowSheetOffersXalForEveryStage() {
        let p = panel(seed([]))
        let task = TaskRecord(key: "T-1", title: "Add CSV export", description: "Reports need CSV.")
        p.showNewFlow(task: task)
        guard let sheet = p.newFlowSheet else { return XCTFail("no sheet") }
        XCTAssertTrue(sheet.profileIDs(for: .plan).contains("xal"))
        XCTAssertTrue(sheet.profileIDs(for: .review).contains("xal"))
        XCTAssertTrue(sheet.profileIDs(for: .code).contains("xal"))
        XCTAssertEqual(sheet.titleText, "Add CSV export")
        XCTAssertEqual(sheet.taskText, "Reports need CSV.")
        XCTAssertEqual(sheet.modelChoices(for: .code), ["gpt-5-codex", "o3"])
        XCTAssertEqual(sheet.modelText(for: .code), "code-model")
        XCTAssertEqual(sheet.maxRounds, 3)
    }

    func testModelDiscoveryPreservesOverridesAndIgnoresOldProfileResults() async throws {
        var pending: [String: [CheckedContinuation<[String], Never>]] = [:]
        let sheet = NewFlowSheet(profiles: Self.profiles,
                                 defaults: ["plan": plan, "code": code, "review": review], maxRounds: 3,
                                 advertisedModels: { _ in [] }, discoverModels: { id in
            await withCheckedContinuation { pending[id, default: []].append($0) }
        }, task: nil, isDirty: { false })
        defer {
            for calls in pending.values { for call in calls { call.resume(returning: []) } }
        }
        try await waitFor { pending["claude"]?.count == 2 && pending["codex"]?.count == 1 }
        let picker = try XCTUnwrap(sheet.popups[.code])
        let xal = try XCTUnwrap(sheet.profileIDs(for: .code).firstIndex(of: "xal"))
        picker.selectItem(at: xal)
        _ = picker.sendAction(picker.action, to: picker.target)
        sheet.models[.code]?.stringValue = "typed-model"
        try await waitFor { pending["xal"]?.count == 1 }

        for call in pending.removeValue(forKey: "codex") ?? [] { call.resume(returning: ["stale-model"]) }
        for call in pending.removeValue(forKey: "xal") ?? [] { call.resume(returning: []) }
        for call in pending.removeValue(forKey: "claude") ?? [] { call.resume(returning: ["model-a", "model-b"]) }
        try await waitFor { sheet.modelChoices(for: .review) == ["model-a", "model-b"] }
        XCTAssertEqual(sheet.modelChoices(for: .plan), ["model-a", "model-b"])
        XCTAssertTrue(sheet.modelChoices(for: .code).isEmpty)
        XCTAssertEqual(sheet.modelText(for: .plan), "plan-model")
        XCTAssertEqual(sheet.modelText(for: .code), "typed-model")
        sheet.taskText = "Task"
        for (stage, model) in [(FlowStageKind.plan, "model-a"), (.review, "model-b")] {
            sheet.models[stage]?.stringValue = model
            XCTAssertEqual(sheet.request?.choices[stage]?.model, model)
        }
        XCTAssertEqual(sheet.request?.choices[.code], FlowStageChoice(profileID: "xal", model: "typed-model"))
        sheet.models[.code]?.stringValue = "Agent default"
        XCTAssertNil(sheet.request?.choices[.code]?.model)
    }

    func testNeedsUserCount() {
        let flows = [flow("a", .needsUser(.questions), plan: .needsUser), flow("b", .needsUser(.specApproval), plan: .needsUser),
                     flow("c", .passed, code: .done, review: .done), flow("d", .stopped, plan: .interrupted)]
        let o = seed(flows)
        let p = panel(o)
        XCTAssertEqual(p.needsUserCount, 2)
        o.markFinished(flows[1].id, outcome: "discarded")
        XCTAssertEqual(p.needsUserCount, 1)
    }

    func testListIsNewestFirstWithStatusLines() {
        let older = flow("Older", .passed, code: .done, review: .done, ago: 3600)
        let newer = flow("Newer", .needsUser(.specApproval), plan: .needsUser)
        let p = panel(seed([older, newer]))
        XCTAssertEqual(p.listedFlowIDs, [newer.id, older.id])
        XCTAssertEqual(p.statusLines.first, "Needs your OK")
        XCTAssertTrue(p.statusLines[1].hasPrefix("Passed · "), p.statusLines[1])
    }

    func testReviewTabShowsTheRoundsReviewAndSendBackAtTheLimit() throws {
        let rounds = [FlowReviewRound(key: "flow|a|1", blocking: 1, advisory: 0, sentBack: true),
                      FlowReviewRound(key: "flow|a|2", blocking: 1, advisory: 0, sentBack: false)]
        let f = flow("Limit", .needsUser(.roundLimit), code: .done, review: .needsUser, rounds: rounds, specVersions: 1)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("reviews-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let reviews = ReviewStore(directory: dir)
        let finding = ReviewFinding(id: "x", file: "A.swift", line: 1, title: "Boom", comment: "c", rationale: "r",
                                    nextAction: "n", severity: .high, category: .correctness, anchored: true)
        var stored = StoredReview(
            key: "flow|a|2", provider: "flow", number: 0, headSHA: "h", baseSHA: "b", summary: ReviewSummary(), risk: 1,
            riskRationale: "", findings: [finding], coverage: ReviewCoverage(totalFiles: 1, reviewedFiles: 1),
            stats: ReviewDiffStats(files: 1, additions: 1, deletions: 0, testFiles: 0),
            run: ReviewRunMetadata(runID: "r", profileID: "claude", profileName: "R", startedAt: Date(), completedAt: Date(),
                                   batchCount: 1, contextMode: "x", inputCharacters: 1), ciStatus: nil)
        try reviews.save(stored)
        stored.key = "flow|a|1"
        try reviews.save(stored)
        let p = FlowsPanel(orchestrator: seed([f]), profiles: Self.profiles, defaults: [:], maxRounds: 3, reviews: reviews)
        p.frame = NSRect(x: 0, y: 0, width: 1100, height: 700)
        p.select(f.id)
        XCTAssertEqual(p.reviewView.roundTitles, ["Round 2 · 1 blocking", "Round 1 · 1 blocking · sent back"])
        XCTAssertTrue(p.reviewView.sendBackVisible)
        XCTAssertFalse(p.reviewView.overview.isHidden, "the stored review of the latest round is shown")
        func titles(_ v: NSView) -> [String] {
            guard !v.isHidden else { return [] }
            return ((v as? FlatButton).map { [$0.title] } ?? []) + v.subviews.flatMap(titles)
        }
        let shown = titles(p.reviewView.overview)
        XCTAssertTrue(shown.contains("Dismiss"), "\(shown)")
        XCTAssertFalse(shown.contains("Edit…"), "flows have no finding editing: \(shown)")
        XCTAssertFalse(shown.contains("Re-run"), "\(shown)")

        XCTAssertFalse(p.reviewView.fixFindingsVisible)
        orch.update(f.id) { $0.status = .passed }
        XCTAssertTrue(p.reviewView.fixFindingsVisible)
        p.reviewView.selectRound(1)
        XCTAssertFalse(p.reviewView.fixFindingsVisible)
        p.reviewView.selectRound(2)
        XCTAssertTrue(p.reviewView.fixFindingsVisible)
        p.reviewView.onStatus?("flow|a|2", finding.id, .rejected)
        XCTAssertFalse(p.reviewView.fixFindingsVisible)
        try reviews.update(key: "flow|a|2") { $0.findings = [] }
        p.reviewView.reloadRound()
        XCTAssertFalse(p.reviewView.fixFindingsVisible)
    }

    func testRejectedFindingIsLeftOutWhenSentBackAgain() async throws {
        // A real round limit through the orchestrator, then the user dismisses one finding in the Review tab.
        let reviewer = FakeReviewer()
        func f(_ t: String) -> ReviewFinding {
            ReviewFinding(id: t, file: "A.swift", line: 1, title: t, comment: "c", rationale: "r", nextAction: "n",
                          severity: .high, category: .correctness, anchored: true)
        }
        reviewer.fallback = [f("Keep me"), f("Drop me")]
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("reviews-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let reviews = ReviewStore(directory: dir)
        let recording = RecordingReviewer(inner: reviewer, store: reviews)
        let o = FlowOrchestrator(store: store, sessions: host, reviewer: recording, workspace: FakeWorkspace())
        let id = try await o.create(title: "T", task: "t", taskOrigin: nil, choices: [.plan: plan, .code: code, .review: review],
                                    maxRounds: 1, pause: false)
        host.complete(host.planner, "## Goal\nx")
        try await waitFor { o.flows.first?.status == .needsUser(.specApproval) }
        o.approveSpec(id)
        try await waitFor { self.host.starts.count == 2 }
        host.complete(host.coder, "done")
        try await waitFor { o.flows.first?.status == .needsUser(.roundLimit) }

        let p = FlowsPanel(orchestrator: o, profiles: Self.profiles, defaults: [:], maxRounds: 3, reviews: reviews)
        p.frame = NSRect(x: 0, y: 0, width: 1100, height: 700)
        p.select(id)
        p.reviewView.onStatus?("flow|\(id.uuidString)|1", "Drop me", .rejected)
        p.reviewView.sendBackAgain()
        try await waitFor { !self.host.sends.isEmpty }
        XCTAssertTrue(host.sends[0].prompt.contains("Keep me"))
        XCTAssertFalse(host.sends[0].prompt.contains("Drop me"))
    }

    func testPanelDoesNotTakeTheOrchestratorsOnChange() {
        let f = flow("x", .stopped, plan: .interrupted)
        let o = seed([f])
        var calls = 0
        o.onChange = { _ in calls += 1 }
        let p = panel(o)
        o.markFinished(f.id, outcome: "discarded")
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(p.statusLines, ["Finished · discarded"])
    }

    private func waitFor(_ cond: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(2)
        while !cond(), Date() < deadline { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertTrue(cond())
    }

    func testRailTimerRunsOnlyWhileAStageRunsInAWindow() {
        let f = flow("Busy", .stopped, code: .interrupted)
        let o = seed([f])
        let p = panel(o)
        let window = NSWindow(contentRect: p.frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = p
        p.select(f.id)
        XCTAssertFalse(p.railTimerRunning)
        o.update(f.id) { fl in fl.status = .coding; fl.update(.code) { $0.state = .running; $0.startedAt = Date() } }
        XCTAssertTrue(p.railTimerRunning)
        o.stop(f.id)
        XCTAssertFalse(p.railTimerRunning)
        o.update(f.id) { fl in fl.status = .coding; fl.update(.code) { $0.state = .running } }
        XCTAssertTrue(p.railTimerRunning)
        window.contentView = NSView()
        XCTAssertFalse(p.railTimerRunning, "invalidated when the panel leaves the window")
    }

    func testDeleteRemovesTheFlow() async {
        let f = flow("Gone", .stopped, plan: .interrupted)
        let o = seed([f])
        let p = panel(o)
        await p.deleteFlow(f.id)
        XCTAssertTrue(o.flows.isEmpty)
        XCTAssertTrue(p.listedFlowIDs.isEmpty)
    }

    func testCodeTabFollowsTheCurrentSessionAndShowsItsModel() {
        let f = flow("Xal fix", .coding, code: .running, specVersions: 1)
        let coder = f.stage(.code)!.sessionID!
        let round2 = UUID()
        host.aliases[coder] = round2
        host.models[round2] = "xal-large"
        let p = panel(seed([f]))
        var shown: [UUID] = []
        p.makeSessionView = { id in shown.append(id); return NSView() }
        var opened: UUID?
        p.onOpenSession = { opened = $0 }
        p.select(f.id)
        p.showTab(1)
        XCTAssertEqual(p.codeView.currentSessionID, round2)
        XCTAssertEqual(shown.last, round2)
        XCTAssertTrue(p.rail.labels[1].contains("xal-large"), p.rail.labels[1])
        p.codeView.onOpenSession?(round2)
        XCTAssertEqual(opened, round2)
    }

    func testCodeTabListsTheChangedFiles() async throws {
        workspace.changes = [FlowChangedFile(status: "M", path: "Sources/A.swift", additions: 3, deletions: 1),
                             FlowChangedFile(status: "A", path: "B.swift", additions: 9, deletions: 0)]
        let f = flow("Changes", .reviewing, code: .done, review: .running, specVersions: 1)
        let p = panel(seed([f]))
        p.select(f.id)
        p.showTab(1)
        p.codeView.showMode(.changes)
        try await waitFor { p.codeView.changedFiles.count == 2 }
        XCTAssertEqual(p.codeView.changesView.fileCount, 2)
        XCTAssertFalse(p.codeView.changesView.isHidden)
    }

    func testReviewTabShowsTheRunningReviewsProgress() {
        let f = flow("Progress", .reviewing, code: .done, review: .running, specVersions: 1)
        let o = seed([f])
        o.update(f.id) { fl in fl.status = .reviewing; fl.update(.review) { $0.state = .running } }
        o.reviewProgress[f.id] = "Analyzing batch 2 of 4"
        let p = panel(o)
        p.select(f.id)
        p.showTab(2)
        XCTAssertEqual(p.reviewView.captionText, "round 1 running · Analyzing batch 2 of 4")
    }

    func testApprovingAReplyThatIsNotASpecAsksFirst() async throws {
        let f = flow("No spec", .needsUser(.specApproval), plan: .needsUser, specVersions: 1)
        let p = panel(seed([f], specs: [f.id: "I wrote the spec to docs/spec.md."]))
        p.select(f.id)
        p.showTab(0)
        XCTAssertTrue(p.specView.showsUnlikelySpecWarning)
        var asked = 0
        var answer = false
        p.specView.confirmUnlikelySpec = { done in asked += 1; done(answer) }
        p.specView.tapApprove()
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(orch.flows.first?.status, .needsUser(.specApproval), "cancelled: not approved")
        answer = true
        p.specView.tapApprove()
        try await waitFor { self.orch.flows.first?.status == .coding }
    }

    func testARealSpecIsApprovedWithoutAsking() {
        let f = flow("Spec", .needsUser(.specApproval), plan: .needsUser, specVersions: 1)
        let p = panel(seed([f], specs: [f.id: "## Goal\nDo it"]))
        p.select(f.id)
        XCTAssertFalse(p.specView.showsUnlikelySpecWarning)
        p.specView.confirmUnlikelySpec = { _ in XCTFail("asked for a real spec") }
        p.specView.tapApprove()
    }

    func testAskTheCoderWhenItChangedNothing() async throws {
        let f = flow("Nothing", .needsUser(.nothingToReview), code: .done, review: .needsUser, specVersions: 1)
        let p = panel(seed([f]))
        p.select(f.id)
        XCTAssertTrue(p.noticeButtonTitles.contains("Ask the Coder…"), "\(p.noticeButtonTitles)")
        p.promptForCoderMessage = { done in done("Please add the export button.") }
        p.tapAskCoder()
        try await waitFor { !self.host.sends.isEmpty }
        XCTAssertEqual(host.sends.first?.id, f.stage(.code)!.sessionID)
        XCTAssertTrue(host.sends.first?.prompt.contains("Please add the export button.") ?? false)
    }

    func testNewRoundLimitIsReported() {
        let p = panel(seed([]))
        var saved: [Int] = []
        p.onMaxRoundsChange = { saved.append($0) }
        p.showNewFlow(task: nil)
        let req = NewFlowRequest(title: "T", task: "t", taskOrigin: nil,
                                 choices: [.plan: plan, .code: code, .review: review], maxRounds: 5, pause: false)
        p.newFlowSheet?.onStart?(req)
        p.newFlowSheet?.onStart?(req)
        XCTAssertEqual(saved, [5])
        XCTAssertEqual(p.maxRounds, 5)
    }
}

/// Saves each review to a `ReviewStore`, like the real adapter.
@MainActor
final class RecordingReviewer: FlowReviewer {
    let inner: FakeReviewer
    let store: ReviewStore
    init(inner: FakeReviewer, store: ReviewStore) { self.inner = inner; self.store = store }
    func removeReviews(flowID: UUID) { inner.removeReviews(flowID: flowID) }
    func review(key: String, title: String, base: String, worktree: String, choice: FlowStageChoice,
                onProgress: @escaping @MainActor (String) -> Void,
                onUsage: @escaping @MainActor (TokenUsage) -> Void) async throws -> StoredReview {
        let r = try await inner.review(key: key, title: title, base: base, worktree: worktree, choice: choice,
                                       onProgress: onProgress, onUsage: onUsage)
        try store.save(r)
        return r
    }
}
