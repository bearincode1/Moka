import Foundation
import XCTest
import MokaCore
import MokaReview
@testable import MokaAgents

@MainActor
final class FixRoundsTests: SessionGitTestCase {
    final class Clock { var t = Date(timeIntervalSince1970: 1_000_000) }
    private var bare = ""
    private let clock = Clock()

    private func fixer(copy: [String]? = nil) throws -> SessionManager {
        let path = try XCTUnwrap(Bundle.module.path(forResource: "fake_acp_agent", ofType: "py", inDirectory: "Fixtures"))
        let p = AgentProfile(id: "fake", name: "Fake", icon: "x", command: "/usr/bin/env", args: ["python3", path, "fixer"])
        var ps = ProjectSettings()
        if let copy { ps.worktreeCopyFiles = copy }
        let m = SessionManager(projectRoot: repo, store: SessionStore(directory: URL(fileURLWithPath: storeDir)),
                               settings: AppSettings(), projectSettings: ps, profiles: [p])
        managers.append(m)
        return m
    }

    /// A session whose work was pushed and whose request (#4) is open.
    private func inReview(_ m: SessionManager, _ mock: MockBackend, origin: SessionOrigin = .agents) async throws -> UUID {
        bare = try await addOrigin()
        let id = try await m.start(title: "Add a file", prompt: "go", attachments: [], profileID: "fake", origin: origin)
        try await waitFor("done") { m.sessions.first { $0.id == id }?.status.isActive == false && m.sessions.first { $0.id == id }?.status != .starting }
        let f = Finisher(manager: m, mainWorktree: repo, backend: mock)
        try await f.commitPending(id, message: "work")
        mock.createdURL = "https://github.com/o/r/pull/4"
        _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: false)
        return id
    }

    private func rounds(_ m: SessionManager) -> FixRounds {
        FixRounds(manager: m, mainWorktree: repo, now: { [clock] in clock.t })
    }

    private func status(_ m: SessionManager, _ id: UUID, head: String? = nil, checks: String? = nil,
                        conflicts: Bool = false, state: PullRequestStatus.State = .open) -> PullRequestStatus {
        .mock(state, checks: checks, conflicts: conflicts, head: head ?? rec(m, id)?.tipCommit ?? "")
    }

    private func poll(_ f: FixRounds, _ m: SessionManager, _ id: UUID, _ mock: MockBackend, _ s: PullRequestStatus? = nil) async {
        await f.polled(id, status: s ?? status(m, id), backend: mock)
        await f.idle()
    }

    private func comment(_ id: String, review: String? = "r1", author: String = "ana", body: String = "Rename this.") -> ReviewComment {
        ReviewComment(id: id, author: author, body: body, path: "a.php", line: 1, threadID: id, reviewID: review)
    }

    private func pr(_ m: SessionManager, _ id: UUID) -> SessionPullRequest? { rec(m, id)?.pr }

    private func userTexts(_ m: SessionManager, _ id: UUID) -> [String] {
        m.transcript(id).items.compactMap { if case .user(_, let text, _) = $0 { return text } else { return nil } }
    }

    private func originTip(_ m: SessionManager, _ id: UUID) async throws -> String {
        try await git(["rev-parse", rec(m, id)!.branch], cwd: bare).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func wt(_ m: SessionManager, _ id: UUID) -> String { rec(m, id)!.worktreePath }

    /// Baseline poll, then the given comments arrive.
    private func comments(_ mock: MockBackend, _ f: FixRounds, _ m: SessionManager, _ id: UUID, _ cs: [ReviewComment]) async {
        if pr(m, id)?.seenItems == nil { mock.comments = []; await poll(f, m, id, mock) }
        mock.comments = (mock.comments ?? []) + cs
        await poll(f, m, id, mock)
    }

    func testPrepareRoundStopsAtFixesReady() async throws {
        let m = try fixer(); let mock = MockBackend(); let id = try await inReview(m, mock)
        let f = rounds(m)
        var notices: [FixNotice] = []
        f.onNotice = { _, n in notices.append(n) }
        let pushed = try await originTip(m, id)
        await comments(mock, f, m, id, [comment("c1")])
        XCTAssertEqual(pr(m, id)?.round?.phase, .ready)
        XCTAssertTrue(userTexts(m, id).last?.hasPrefix("Review round 1: 1 comment") == true)
        let st = try await git(["status", "--porcelain"], cwd: wt(m, id))
        XCTAssertTrue(st.contains("a.php"), "fixes stay uncommitted until Push")
        XCTAssertEqual(notices, [.fixesReady("1 comment")])
        let now = try await originTip(m, id)
        XCTAssertEqual(now, pushed)
    }

    func testQuietPeriodHoldsLooseComments() async throws {
        let m = try fixer(); let mock = MockBackend(); let id = try await inReview(m, mock)
        let f = rounds(m)
        await comments(mock, f, m, id, [comment("c1", review: nil)])
        XCTAssertNil(pr(m, id)?.round)
        clock.t += 301
        await poll(f, m, id, mock)
        XCTAssertEqual(pr(m, id)?.round?.phase, .ready)
    }

    func testPushFixesCommitsAndPushes() async throws {
        let m = try fixer(); let mock = MockBackend(); let id = try await inReview(m, mock)
        let f = rounds(m)
        await comments(mock, f, m, id, [comment("c1")])
        try await f.pushFixes(id)
        let subject = try await git(["log", "-1", "--format=%s"], cwd: wt(m, id))
        XCTAssertEqual(subject.trimmingCharacters(in: .whitespacesAndNewlines), "Address review: 1 comment")
        let origin = try await originTip(m, id)
        XCTAssertEqual(origin, rec(m, id)?.tipCommit)
        XCTAssertEqual(pr(m, id)?.round?.phase, .pushed)
        XCTAssertEqual(pr(m, id)?.autoRounds, 0)
    }

    func testNoNewRoundWhileFixesReadyAndPushIncludesLaterTurn() async throws {
        let m = try fixer(); let mock = MockBackend(); let id = try await inReview(m, mock)
        let f = rounds(m)
        await comments(mock, f, m, id, [comment("c1")])
        mock.comments = (mock.comments ?? []) + [comment("c3")]
        await poll(f, m, id, mock)
        XCTAssertEqual(pr(m, id)?.round?.number, 1)
        XCTAssertEqual(pr(m, id)?.inbox?.map(\.id), ["c3"])
        await m.send(id, prompt: "also tidy up", attachments: [])
        _ = await m.awaitTurnEnd(id, timeout: 15)
        try await f.pushFixes(id)
        let content = try String(contentsOfFile: wt(m, id) + "/a.php", encoding: .utf8)
        let committed = try await git(["show", "HEAD:a.php"], cwd: wt(m, id))
        XCTAssertEqual(committed.trimmingCharacters(in: .whitespacesAndNewlines), content.trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertTrue(content.contains("// fix 3"), "start, the round and the user's turn")
        XCTAssertEqual(pr(m, id)?.inbox?.map(\.id), ["c3"])
    }

    func testFullAutoPushesAndLimitsRounds() async throws {
        let m = try fixer(); let mock = MockBackend(); let id = try await inReview(m, mock)
        m.setFixMode(id, .auto)
        let f = rounds(m)
        for n in 1...3 {
            await comments(mock, f, m, id, [comment("c\(n)")])
            XCTAssertEqual(pr(m, id)?.round?.phase, .pushed, "round \(n)")
            let origin = try await originTip(m, id)
            XCTAssertEqual(origin, rec(m, id)?.tipCommit)
        }
        XCTAssertEqual(pr(m, id)?.autoRounds, 3)
        await comments(mock, f, m, id, [comment("c4")])
        XCTAssertEqual(pr(m, id)?.roundCount, 3)
        XCTAssertTrue(pr(m, id)?.attention?.hasPrefix("Stopped after 3 automatic rounds") == true)
        f.setMode(id, .auto)
        await poll(f, m, id, mock)
        XCTAssertEqual(pr(m, id)?.roundCount, 4)
        XCTAssertEqual(pr(m, id)?.round?.phase, .pushed)
    }

    func testSameFailureTwiceStops() async throws {
        let m = try fixer(); let mock = MockBackend(); let id = try await inReview(m, mock)
        m.setFixMode(id, .auto)
        let f = rounds(m)
        mock.comments = []
        await poll(f, m, id, mock)   // baseline
        mock.checkList = [ReviewCheck(name: "lint", state: "fail", logTail: "took 12s\nfail")]
        await poll(f, m, id, mock, status(m, id, checks: "failure"))
        XCTAssertEqual(pr(m, id)?.round?.phase, .pushed)
        mock.checkList = [ReviewCheck(name: "lint", state: "fail", logTail: "took 99s\nfail")]
        await poll(f, m, id, mock, status(m, id, checks: "failure"))
        XCTAssertEqual(pr(m, id)?.roundCount, 1)
        XCTAssertEqual(pr(m, id)?.attention, "lint failed the same way after the last round.")
    }

    func testManualOnlySendsOnClick() async throws {
        let m = try fixer(); let mock = MockBackend(); let id = try await inReview(m, mock)
        m.setFixMode(id, .manual)
        let f = rounds(m)
        await comments(mock, f, m, id, [comment("c1"), comment("c2")])
        XCTAssertNil(pr(m, id)?.round)
        XCTAssertEqual(pr(m, id)?.inbox?.map(\.id), ["c1", "c2"])
        await f.send(id, itemIDs: ["c1"])
        XCTAssertEqual(pr(m, id)?.round?.items.map(\.id), ["c1"])
        XCTAssertEqual(pr(m, id)?.round?.phase, .ready)
        XCTAssertEqual(pr(m, id)?.inbox?.map(\.id), ["c2"])
    }

    func testConflictMergesBaseCleanly() async throws {
        let m = try fixer(); let mock = MockBackend(); let id = try await inReview(m, mock)
        let f = rounds(m)
        mock.comments = []
        await poll(f, m, id, mock)
        try "other\n".write(toFile: repo + "/b.txt", atomically: true, encoding: .utf8)
        try await git(["add", "b.txt"]); try await git(["commit", "-m", "main moves"]); try await git(["push", "origin", "main"])
        let before = userTexts(m, id).count
        await poll(f, m, id, mock, status(m, id, conflicts: true))
        XCTAssertEqual(pr(m, id)?.round?.phase, .ready)
        XCTAssertEqual(userTexts(m, id).count, before, "a clean merge needs no agent")
        let ahead = try await git(["rev-list", "--count", "\(rec(m, id)!.tipCommit!)..HEAD"], cwd: wt(m, id))
        XCTAssertEqual(ahead.trimmingCharacters(in: .whitespacesAndNewlines), "2", "the main commit and the merge")
    }

    func testConflictMarkersLeftStops() async throws {
        let m = try fixer(); let mock = MockBackend(); let id = try await inReview(m, mock)
        let f = rounds(m)
        mock.comments = []
        await poll(f, m, id, mock)
        try "<?php main();\n".write(toFile: repo + "/a.php", atomically: true, encoding: .utf8)
        try await git(["add", "a.php"]); try await git(["commit", "-m", "main a.php"]); try await git(["push", "origin", "main"])
        await poll(f, m, id, mock, status(m, id, conflicts: true))
        XCTAssertEqual(pr(m, id)?.round?.phase, .stopped)
        XCTAssertEqual(pr(m, id)?.attention, "Conflict markers left in a.php.")
    }

    func testHeadMovedByOthersFastForwards() async throws {
        let m = try fixer(); let mock = MockBackend(); let id = try await inReview(m, mock)
        let f = rounds(m)
        mock.comments = []
        await poll(f, m, id, mock)
        let other = tempRoot + "/other"
        let branch = rec(m, id)!.branch
        _ = try await Shell.output("git", ["clone", "-q", "-b", branch, bare, other], cwd: tempRoot)
        for args in [["config", "user.name", "O"], ["config", "user.email", "o@example.com"], ["config", "commit.gpgsign", "false"]] {
            try await git(args, cwd: other)
        }
        try "theirs\n".write(toFile: other + "/c.txt", atomically: true, encoding: .utf8)
        try await git(["add", "c.txt"], cwd: other); try await git(["commit", "-m", "theirs"], cwd: other)
        try await git(["push", "-q", "origin", branch], cwd: other)
        let theirs = try await git(["rev-parse", "HEAD"], cwd: other).trimmingCharacters(in: .whitespacesAndNewlines)
        mock.comments = [comment("c1")]
        await poll(f, m, id, mock, status(m, id, head: theirs))
        XCTAssertEqual(pr(m, id)?.round?.phase, .ready)
        XCTAssertTrue(FileManager.default.fileExists(atPath: wt(m, id) + "/c.txt"))
        XCTAssertEqual(rec(m, id)?.tipCommit, theirs)
    }

    func testRepliesDraftedSentAndSkipped() async throws {
        let m = try fixer(); let mock = MockBackend(); let id = try await inReview(m, mock)
        let f = rounds(m)
        await comments(mock, f, m, id, [comment("c1"), comment("c2", author: "bo")])
        XCTAssertEqual(pr(m, id)?.replies?.map(\.comment.id), ["c2"])
        XCTAssertEqual(pr(m, id)?.replies?.first?.body, "I'd keep it.")
        try await f.sendReply(id, commentID: "c2", body: "I'd keep it.", backend: mock)
        XCTAssertEqual(mock.replies.map(\.id), ["c2"])
        XCTAssertEqual(mock.replies.map(\.body), ["I'd keep it."])
        XCTAssertEqual(pr(m, id)?.replies, [])
        m.updateFixes(id) { $0.replies = [FixReply(comment: FixItem(id: "c9", kind: .comment, text: "x"), body: "y")] }
        f.skipReply(id, commentID: "c9")
        XCTAssertEqual(pr(m, id)?.replies, [])
        XCTAssertEqual(mock.replies.count, 1)
    }

    func testWorkflowAndSpecDraftSessionsIgnored() async throws {
        let m = try fixer(); let mock = MockBackend()
        let id = try await inReview(m, mock, origin: .workflow)
        let f = rounds(m)
        await comments(mock, f, m, id, [comment("c1")])
        XCTAssertNil(pr(m, id)?.inbox); XCTAssertNil(pr(m, id)?.round)
        m.updateFixes(id) { $0.specDraft = true }
        await comments(mock, f, m, id, [comment("c2")])
        XCTAssertNil(pr(m, id)?.inbox)
    }

    func testNoRoundOnClosedRequestOrRemovedWorktree() async throws {
        let m = try fixer(); let mock = MockBackend(); let id = try await inReview(m, mock)
        let f = rounds(m)
        mock.comments = []
        await poll(f, m, id, mock)
        mock.comments = [comment("c1")]
        await poll(f, m, id, mock, status(m, id, state: .closed))
        XCTAssertEqual(pr(m, id)?.inbox, [])
        XCTAssertNil(pr(m, id)?.round)
        _ = try await m.removeWorktree(id, branch: .keep)
        await poll(f, m, id, mock)
        XCTAssertEqual(pr(m, id)?.inbox, [])
        XCTAssertNil(pr(m, id)?.round)
    }

    func testAutoPushRefusedByGateStaysReady() async throws {
        try "KEY-7f3a9c1e\n".write(toFile: repo + "/secret.pem", atomically: true, encoding: .utf8)
        let m = try fixer(copy: ["*.pem"]); let mock = MockBackend(); let id = try await inReview(m, mock)
        m.setFixMode(id, .auto)
        let f = rounds(m)
        let pushed = try await originTip(m, id)
        mock.comments = []
        await poll(f, m, id, mock)
        try "KEY-7f3a9c1e\n".write(toFile: wt(m, id) + "/leak.txt", atomically: true, encoding: .utf8)
        mock.comments = [comment("c1")]
        await poll(f, m, id, mock)
        XCTAssertEqual(pr(m, id)?.round?.phase, .ready)
        XCTAssertNotNil(pr(m, id)?.attention)
        let now = try await originTip(m, id)
        XCTAssertEqual(now, pushed)
    }

    func testRunningRoundStoppedOnLoad() async throws {
        let m = try fixer(); let mock = MockBackend(); let id = try await inReview(m, mock)
        m.updateFixes(id) { p in
            p.round = FixRound(number: 1, items: [], phase: .running, automatic: true, startedAt: Date())
        }
        let again = try fixer()
        XCTAssertEqual(again.sessions.first { $0.id == id }?.pr?.round?.phase, .stopped)
        XCTAssertEqual(again.sessions.first { $0.id == id }?.pr?.attention, "Moka quit during review round 1.")
    }

    func testAwaitTurnEndReturnsAfterTurn() async throws {
        let m = try fixer(); let mock = MockBackend(); let id = try await inReview(m, mock)
        let none = await m.awaitTurnEnd(id, timeout: 0.2)
        XCTAssertNil(none)
        await m.send(id, prompt: "again", attachments: [])
        let end = await m.awaitTurnEnd(id, timeout: 15)
        XCTAssertTrue(end == .doneUnreviewed || end == .idle)
    }
    // MARK: Final review fixes

    func testStopDuringAutoRoundPushesNothing() async throws {
        let m = try fixer(); let mock = MockBackend(); let id = try await inReview(m, mock)
        m.setFixMode(id, .auto)
        let f = rounds(m)
        let pushed = try await originTip(m, id)
        mock.comments = []
        await poll(f, m, id, mock)
        mock.comments = [comment("c1", body: "WAIT")]
        await f.polled(id, status: status(m, id), backend: mock)
        try await waitFor("working") { self.rec(m, id)?.status == .working }
        m.stop(id)
        await f.idle()
        XCTAssertEqual(pr(m, id)?.round?.phase, .stopped)
        XCTAssertEqual(pr(m, id)?.attention, "You stopped the agent.")
        let now = try await originTip(m, id)
        XCTAssertEqual(now, pushed)
    }

    func testSendingLastReplyClearsAttention() async throws {
        let m = try fixer(); let mock = MockBackend(); let id = try await inReview(m, mock)
        let f = rounds(m)
        await comments(mock, f, m, id, [comment("c2", author: "bo", body: "Why? REPLYONLY")])
        XCTAssertEqual(pr(m, id)?.round?.phase, .nothingToPush)
        XCTAssertEqual(pr(m, id)?.attention, "1 drafted reply to send")
        try await f.sendReply(id, commentID: "c2", body: "I'd keep it.", backend: mock)
        XCTAssertNil(pr(m, id)?.attention)
    }

    func testPushFromFinishClearsWaitingRound() async throws {
        let m = try fixer(); let mock = MockBackend(); let id = try await inReview(m, mock)
        let f = rounds(m)
        await comments(mock, f, m, id, [comment("c1")])
        XCTAssertEqual(pr(m, id)?.round?.phase, .ready)
        let fin = Finisher(manager: m, mainWorktree: repo, backend: mock)
        try await fin.commitPending(id, message: "mine")
        _ = try await fin.run(id, .pushToOpenRequest, removeWorktree: false)
        XCTAssertEqual(pr(m, id)?.round?.phase, .pushed)
        XCTAssertEqual(pr(m, id)?.round?.pushedSHA, rec(m, id)?.tipCommit)
        m.updateFixes(id) { p in p.round?.phase = .stopped; p.attention = "The agent's turn failed." }
        try "more\n".write(toFile: wt(m, id) + "/d.txt", atomically: true, encoding: .utf8)
        try await fin.commitPending(id, message: "more")
        _ = try await fin.run(id, .pushToOpenRequest, removeWorktree: false)
        XCTAssertEqual(pr(m, id)?.round?.phase, .pushed)
        XCTAssertNil(pr(m, id)?.attention)
    }

    func testPushFixesOnStoppedRound() async throws {
        let m = try fixer(); let mock = MockBackend(); let id = try await inReview(m, mock)
        let f = rounds(m)
        await comments(mock, f, m, id, [comment("c1")])
        m.updateFixes(id) { p in p.round?.phase = .stopped; p.attention = "The agent's turn failed." }
        try await f.pushFixes(id)
        XCTAssertEqual(pr(m, id)?.round?.phase, .pushed)
        XCTAssertNil(pr(m, id)?.attention)
        let origin = try await originTip(m, id)
        XCTAssertEqual(origin, rec(m, id)?.tipCommit)
    }

    func testPushFixesMergesSomeoneElsesPush() async throws {
        let m = try fixer(); let mock = MockBackend(); let id = try await inReview(m, mock)
        let f = rounds(m)
        await comments(mock, f, m, id, [comment("c1")])
        let other = tempRoot + "/other"
        let branch = rec(m, id)!.branch
        _ = try await Shell.output("git", ["clone", "-q", "-b", branch, bare, other], cwd: tempRoot)
        for args in [["config", "user.name", "O"], ["config", "user.email", "o@example.com"], ["config", "commit.gpgsign", "false"]] {
            try await git(args, cwd: other)
        }
        try "theirs\n".write(toFile: other + "/c.txt", atomically: true, encoding: .utf8)
        try await git(["add", "c.txt"], cwd: other); try await git(["commit", "-m", "theirs"], cwd: other)
        try await git(["push", "-q", "origin", branch], cwd: other)
        let theirs = try await git(["rev-parse", "HEAD"], cwd: other).trimmingCharacters(in: .whitespacesAndNewlines)
        await poll(f, m, id, mock, status(m, id, head: theirs))
        XCTAssertTrue(pr(m, id)?.attention?.hasPrefix("Someone else pushed") == true)
        try await f.pushFixes(id)
        let origin = try await originTip(m, id)
        XCTAssertEqual(origin, rec(m, id)?.tipCommit)
        XCTAssertTrue(FileManager.default.fileExists(atPath: wt(m, id) + "/c.txt"))
        XCTAssertNil(pr(m, id)?.attention)
    }

    func testLeftoverMarkersNeverCommitted() async throws {
        let m = try fixer(); let mock = MockBackend(); let id = try await inReview(m, mock)
        let f = rounds(m)
        mock.comments = []
        await poll(f, m, id, mock)
        try "<?php main();\n".write(toFile: repo + "/a.php", atomically: true, encoding: .utf8)
        try await git(["add", "a.php"]); try await git(["commit", "-m", "main a.php"]); try await git(["push", "origin", "main"])
        await poll(f, m, id, mock, status(m, id, conflicts: true))
        XCTAssertEqual(pr(m, id)?.attention, "Conflict markers left in a.php.")
        let pushed = try await originTip(m, id)
        do { try await f.pushFixes(id); XCTFail("pushed conflict markers") } catch {}
        f.setMode(id, .auto)
        mock.comments = [comment("c1")]
        await poll(f, m, id, mock, status(m, id, conflicts: true))
        XCTAssertEqual(pr(m, id)?.round?.phase, .stopped)
        XCTAssertEqual(pr(m, id)?.attention, "Conflict markers left in a.php.")
        let now = try await originTip(m, id)
        XCTAssertEqual(now, pushed)
    }

    func testAutoRoundChecksLiveStateBeforePush() async throws {
        let m = try fixer(); let mock = MockBackend(); let id = try await inReview(m, mock)
        m.setFixMode(id, .auto)
        let f = rounds(m)
        let pushed = try await originTip(m, id)
        mock.comments = []
        await poll(f, m, id, mock)
        mock.statuses = [.success(.mock(.merged))]
        mock.comments = [comment("c1")]
        await poll(f, m, id, mock)
        XCTAssertEqual(pr(m, id)?.round?.phase, .stopped)
        let now = try await originTip(m, id)
        XCTAssertEqual(now, pushed)
    }

    func testReplyBeforeToolCallKept() async throws {
        let m = try fixer(); let mock = MockBackend(); let id = try await inReview(m, mock)
        let f = rounds(m)
        await comments(mock, f, m, id, [comment("c2", author: "bo", body: "Why? TOOLAFTER")])
        XCTAssertEqual(pr(m, id)?.replies?.map(\.comment.id), ["c2"])
    }
    func testAwaitTurnEndCountsATurnThatEndedBeforeTheFirstLook() async throws {
        let m = try fixer(); let mock = MockBackend(); let id = try await inReview(m, mock)
        let ended = m.turnsEnded[id] ?? 0
        await m.send(id, prompt: "quick", attachments: [])
        try await waitFor("turn ended") { (m.turnsEnded[id] ?? 0) > ended && m.sessions.first { $0.id == id }?.status.isActive == false }
        let missed = await m.awaitTurnEnd(id, timeout: 0.3)
        XCTAssertNil(missed, "without `since`, a turn already over is not seen")
        let end = await m.awaitTurnEnd(id, since: ended, timeout: 2)
        XCTAssertNotNil(end)
    }

    // MARK: Workflow runs (4b)

    final class FakeRunHooks: FixRoundRunHooks {
        var anchor: UUID?
        var target: UUID?
        var prepareError: String?
        var findings: String?
        var reviewStop: String?
        var verifyFailure: String?
        var ended: [(FixRound.Phase, String?)] = []
        var reviewBases: [String] = []
        struct Failure: LocalizedError { let errorDescription: String? }
        func isRunInReview(anchor: UUID) -> Bool { anchor == self.anchor }
        func roundSession(anchor: UUID) -> UUID? { target }
        func prepareRound(anchor: UUID, number: Int) async throws -> UUID {
            if let prepareError { throw Failure(errorDescription: prepareError) }
            return target ?? anchor
        }
        func reviewRound(anchor: UUID, number: Int, base: String) async -> RoundReview {
            reviewBases.append(base)
            defer { findings = nil }
            return RoundReview(findings: findings, stop: reviewStop)
        }
        func verifyRound(anchor: UUID, number: Int) async -> String? { verifyFailure }
        func roundEnded(anchor: UUID, round: FixRound, reason: String?) { ended.append((round.phase, reason)) }
    }

    /// A run in review: its anchor holds request #4; its coder works in place in the anchor's worktree.
    private func run(_ m: SessionManager, _ mock: MockBackend) async throws -> (anchor: UUID, step: UUID, hooks: FakeRunHooks, f: FixRounds) {
        let anchor = try await inReview(m, mock, origin: .workflow)
        // As the run's steps do: started with its prompt (the fixer adds a line, which the run's work keeps).
        let step = try await m.start(title: "apply", prompt: "REPLYONLY", attachments: [], profileID: "fake", isolate: false,
                                     inPlaceRoot: wt(m, anchor), origin: .workflow)
        try await waitFor("step done") { self.rec(m, step)?.status.isActive == false && self.rec(m, step)?.status != .starting }
        let hooks = FakeRunHooks(); hooks.anchor = anchor; hooks.target = step
        let f = rounds(m); f.runs = { hooks }
        return (anchor, step, hooks, f)
    }

    func testRunRoundGoesToStepSession() async throws {
        let m = try fixer(); let mock = MockBackend()
        let (anchor, step, hooks, f) = try await run(m, mock)
        await comments(mock, f, m, anchor, [comment("c1")])
        XCTAssertEqual(userTexts(m, step).last?.hasPrefix("Review round 1: 1 comment"), true)
        XCTAssertFalse(userTexts(m, anchor).contains { $0.hasPrefix("Review round") })
        XCTAssertEqual(pr(m, anchor)?.round?.phase, .ready)
        XCTAssertEqual(hooks.ended.map(\.0), [.ready])
    }

    func testRunReviewFindingsGetOneMoreTurn() async throws {
        let m = try fixer(); let mock = MockBackend()
        let (anchor, step, hooks, f) = try await run(m, mock)
        let tip = try XCTUnwrap(rec(m, anchor)?.tipCommit)
        hooks.findings = "a.php:1 [high] Wrong name"
        await comments(mock, f, m, anchor, [comment("c1")])
        let texts = userTexts(m, step).filter { $0.hasPrefix("Review round 1") }
        XCTAssertEqual(texts.count, 2)
        XCTAssertEqual(texts.last, FixRoundText.findings(number: 1, findings: "a.php:1 [high] Wrong name"))
        XCTAssertEqual(hooks.reviewBases, [tip])
    }

    func testARoundWhoseReviewIsIncompleteIsNotPushed() async throws {
        let m = try fixer(); let mock = MockBackend()
        let (anchor, step, hooks, f) = try await run(m, mock)
        m.setFixMode(anchor, .auto)
        let pushed = try await originTip(m, anchor)
        hooks.findings = "a.php:1 [high] Wrong name"
        hooks.reviewStop = "review did not review all of round 1: big.php (diff too large)."
        await comments(mock, f, m, anchor, [comment("c1")])
        XCTAssertEqual(userTexts(m, step).filter { $0.hasPrefix("Review round 1") }.count, 2, "its findings are fixed first")
        XCTAssertEqual(pr(m, anchor)?.round?.phase, .stopped)
        XCTAssertEqual(pr(m, anchor)?.attention, hooks.reviewStop)
        let now = try await originTip(m, anchor)
        XCTAssertEqual(now, pushed)
        try await f.pushFixes(anchor)   // the user looked and pushes them
        XCTAssertEqual(pr(m, anchor)?.round?.phase, .pushed)
    }

    func testARoundThatMergesTheTargetIsReviewedWithoutTheTargetsChanges() async throws {
        let m = try fixer(); let mock = MockBackend()
        let (anchor, _, hooks, f) = try await run(m, mock)
        let tip = try XCTUnwrap(rec(m, anchor)?.tipCommit)
        // The target moves on with a file of its own.
        try "<?php // theirs\n".write(toFile: repo + "/theirs.php", atomically: true, encoding: .utf8)
        try await git(["add", "theirs.php"]); try await git(["commit", "-m", "theirs"]); try await git(["push", "origin", "main"])
        mock.comments = []
        await poll(f, m, anchor, mock)
        mock.comments = [comment("c1")]
        await poll(f, m, anchor, mock, status(m, anchor, conflicts: true))
        let base = try XCTUnwrap(hooks.reviewBases.first)
        XCTAssertNotEqual(base, tip)
        let changed = try await git(["diff", "--name-only", base], cwd: wt(m, anchor))
        XCTAssertEqual(changed.trimmingCharacters(in: .whitespacesAndNewlines), "a.php", "only what the agent did in the round")
    }

    func testRunVerificationFailureStops() async throws {
        let m = try fixer(); let mock = MockBackend()
        let (anchor, _, hooks, f) = try await run(m, mock)
        m.setFixMode(anchor, .auto)
        let pushed = try await originTip(m, anchor)
        hooks.verifyFailure = "run-tests failed after review round 1."
        await comments(mock, f, m, anchor, [comment("c1")])
        XCTAssertEqual(pr(m, anchor)?.round?.phase, .stopped)
        XCTAssertEqual(pr(m, anchor)?.attention, "run-tests failed after review round 1.")
        let now = try await originTip(m, anchor)
        XCTAssertEqual(now, pushed)
        XCTAssertEqual(hooks.ended.last?.1, "run-tests failed after review round 1.")
    }

    func testRunRoundWaitsForStepTurn() async throws {
        let m = try fixer(); let mock = MockBackend()
        let (anchor, step, _, f) = try await run(m, mock)
        mock.comments = []
        await poll(f, m, anchor, mock)
        await m.send(step, prompt: "HOLD REPLYONLY", attachments: [])
        try await waitFor("working") { self.rec(m, step)?.status == .working }
        mock.comments = [comment("c1")]
        await poll(f, m, anchor, mock)
        XCTAssertNil(pr(m, anchor)?.round)
        try "".write(toFile: wt(m, anchor) + "/.release", atomically: true, encoding: .utf8)
        try await waitFor("turn over") { self.rec(m, step)?.status.isActive == false }
        await poll(f, m, anchor, mock)
        XCTAssertEqual(pr(m, anchor)?.round?.phase, .ready)
    }

    func testPrepareRoundErrorStops() async throws {
        let m = try fixer(); let mock = MockBackend()
        let (anchor, _, hooks, f) = try await run(m, mock)
        hooks.prepareError = "This run has no step that writes code."
        await comments(mock, f, m, anchor, [comment("c1")])
        XCTAssertEqual(pr(m, anchor)?.round?.phase, .stopped)
        XCTAssertEqual(pr(m, anchor)?.attention, "This run has no step that writes code.")
    }
}
