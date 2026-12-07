import AppKit
import XCTest
import IDEmCore
import IDEmGit
import IDEmReview
@testable import IDEmAgents

final class PullRequestLifecycleTests: SessionGitTestCase {
    func testOldRecordDecodes() throws {
        let json = """
        {"id":"\(UUID().uuidString)","title":"t","profileID":"fake","worktreePath":"/w","branch":"b","baseBranch":"main",
         "createdAt":0,"lastActivity":0,"status":"done","finish":{"mrOpened":{"_0":"https://github.com/o/r/pull/3"}},
         "unread":false,"reviewed":true,"interrupted":false}
        """
        let r = try JSONDecoder().decode(AgentSessionRecord.self, from: Data(json.utf8))
        XCTAssertNil(r.pr)
        XCTAssertNil(r.baseCommit)
        XCTAssertNil(r.tipCommit)
        XCTAssertNil(r.reviewPhase)
        XCTAssertEqual(r.status, .done)
    }

    func testStartRecordsBaseCommit() async throws {
        let m = try manager(); let id = try await session(m)
        let main = try await git(["rev-parse", "main"]).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(rec(m, id)?.baseCommit, main)
    }

    func testMROpenedStartsReview() async throws {
        let m = try manager(); let id = try await session(m)
        m.markFinished(id, .mrOpened("https://github.com/o/r/pull/3"))
        let r = try XCTUnwrap(rec(m, id))
        XCTAssertEqual(r.pr?.number, 3)
        XCTAssertEqual(r.pr?.url, "https://github.com/o/r/pull/3")
        XCTAssertEqual(r.pr?.watching, true)
        XCTAssertEqual(r.reviewPhase, .inReview)
        XCTAssertNotEqual(r.status, .done)
        XCTAssertEqual(m.watchedPullRequests.map(\.id), [id])
    }

    func testMROpenedWithUnparseableURLIsDoneAsToday() async throws {
        let m = try manager(); let id = try await session(m)
        m.markFinished(id, .mrOpened("https://example.com/x"))
        XCTAssertNil(rec(m, id)?.pr)
        XCTAssertEqual(rec(m, id)?.status, .done)
    }

    func testMergedStatusMarksDone() async throws {
        let m = try manager(); let id = try await session(m)
        m.markFinished(id, .mrOpened("https://github.com/o/r/pull/3"))
        let t = Date(timeIntervalSince1970: 1000)
        m.updatePullRequest(id, status: .mock(.merged), error: nil, at: t)
        let r = try XCTUnwrap(rec(m, id))
        XCTAssertEqual(r.reviewPhase, .merged)
        XCTAssertEqual(r.status, .done)
        XCTAssertEqual(r.pr?.watching, false)
        XCTAssertEqual(r.pr?.lastPolled, t)
        XCTAssertTrue(m.watchedPullRequests.isEmpty)
    }

    func testClosedStatusMarksDone() async throws {
        let m = try manager(); let id = try await session(m)
        m.markFinished(id, .mrOpened("https://github.com/o/r/pull/3"))
        m.updatePullRequest(id, status: .mock(.closed), error: nil, at: Date())
        XCTAssertEqual(rec(m, id)?.reviewPhase, .closed)
        XCTAssertEqual(rec(m, id)?.status, .done)
    }

    /// Closing and reopening a PR (to rerun CI, say) must not end the review for good: a closed PR stays followed until
    /// it is cleaned up, and reopening it puts the session back in review.
    func testClosedThenReopenedReturnsToReview() async throws {
        let m = try manager(); let id = try await session(m)
        m.markFinished(id, .mrOpened("https://github.com/o/r/pull/3"))
        m.updatePullRequest(id, status: .mock(.closed), error: nil, at: Date())
        XCTAssertEqual(rec(m, id)?.pr?.watching, true, "still followed while closed")
        m.updatePullRequest(id, status: .mock(.open), error: nil, at: Date())
        XCTAssertEqual(rec(m, id)?.reviewPhase, .inReview)
        XCTAssertNotEqual(rec(m, id)?.status, .done)
        m.updatePullRequest(id, status: .mock(.merged), error: nil, at: Date())
        XCTAssertEqual(rec(m, id)?.status, .done)
        XCTAssertEqual(rec(m, id)?.pr?.watching, false)
    }

    func testOpenStatusStaysInReview() async throws {
        let m = try manager(); let id = try await session(m)
        m.markFinished(id, .mrOpened("https://github.com/o/r/pull/3"))
        m.updatePullRequest(id, status: .mock(.open, checks: "failure"), error: nil, at: Date())
        XCTAssertEqual(rec(m, id)?.reviewPhase, .inReview)
        XCTAssertEqual(rec(m, id)?.pr?.status?.checksStatus, "failure")
        XCTAssertNotEqual(rec(m, id)?.status, .done)
    }

    func testErrorKeepsLastStatus() async throws {
        let m = try manager(); let id = try await session(m)
        m.markFinished(id, .mrOpened("https://github.com/o/r/pull/3"))
        m.updatePullRequest(id, status: .mock(.open, decision: "approved"), error: nil, at: Date())
        m.updatePullRequest(id, status: nil, error: "x", at: Date())
        XCTAssertEqual(rec(m, id)?.pr?.status?.reviewDecision, "approved")
        XCTAssertEqual(rec(m, id)?.pr?.lastError, "x")
        m.updatePullRequest(id, status: .mock(.open), error: nil, at: Date())
        XCTAssertNil(rec(m, id)?.pr?.lastError)
    }

    func testStopWatching() async throws {
        let m = try manager(); let id = try await session(m)
        m.markFinished(id, .mrOpened("https://github.com/o/r/pull/3"))
        m.stopWatching(id)
        XCTAssertTrue(m.watchedPullRequests.isEmpty)
        XCTAssertEqual(rec(m, id)?.pr?.watching, false)
    }

    func testPRSurvivesReload() async throws {
        let m = try manager(); let id = try await session(m)
        m.markFinished(id, .mrOpened("https://github.com/o/r/pull/3"))
        m.updatePullRequest(id, status: .mock(.open, conflicts: true), error: nil, at: Date())
        m.shutdown()
        let m2 = try manager()
        XCTAssertEqual(rec(m2, id)?.pr?.status?.hasConflicts, true)
        XCTAssertEqual(m2.watchedPullRequests.map(\.id), [id])
    }

    // MARK: Clean up (Task 5)

    /// A session pushed to a bare origin with an open PR #1.
    private func pushedSession(_ m: SessionManager, backend: MockBackend) async throws -> (UUID, String) {
        let bare = try await addOrigin()
        let id = try await session(m)
        backend.createdURL = "https://github.com/o/r/pull/1"
        let f = Finisher(manager: m, mainWorktree: repo, backend: backend)
        try await f.commitPending(id, message: "x")
        _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: false)
        return (id, bare)
    }

    private func branchExists(_ name: String, in dir: String) async throws -> Bool {
        try await git(["branch", "--list", name], cwd: dir).contains(name)
    }

    func testCleanUpAfterMerge() async throws {
        let m = try manager(); let mock = MockBackend()
        let (id, bare) = try await pushedSession(m, backend: mock)
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        m.updatePullRequest(id, status: .mock(.merged), error: nil, at: Date())
        let warnings = try await Finisher(manager: m, mainWorktree: repo, backend: mock).cleanUp(id, deleteRemoteBranch: true)
        XCTAssertEqual(warnings, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: wt))
        let local = try await branchExists("agent/add-a-file", in: repo)
        let remote = try await branchExists("agent/add-a-file", in: bare)
        XCTAssertFalse(local)
        XCTAssertFalse(remote)
        let ref = try await Shell.run("git", ["rev-parse", "--verify", "-q", SessionManager.historyRef(id)], cwd: repo)
        XCTAssertTrue(ref.succeeded)
        XCTAssertEqual(rec(m, id)?.worktreeRemoved, true)
    }

    func testCleanUpKeepsRemoteBranchWhenAsked() async throws {
        let m = try manager(); let mock = MockBackend()
        let (id, bare) = try await pushedSession(m, backend: mock)
        m.updatePullRequest(id, status: .mock(.closed), error: nil, at: Date())
        _ = try await Finisher(manager: m, mainWorktree: repo, backend: mock).cleanUp(id, deleteRemoteBranch: false)
        let remote = try await branchExists("agent/add-a-file", in: bare)
        XCTAssertTrue(remote)
        XCTAssertEqual(rec(m, id)?.pr?.watching, false, "cleaned up: no longer followed")
    }

    func testCleanUpRefusesOpenPR() async throws {
        let m = try manager(); let mock = MockBackend()
        let (id, bare) = try await pushedSession(m, backend: mock)
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        do { _ = try await Finisher(manager: m, mainWorktree: repo, backend: mock).cleanUp(id, deleteRemoteBranch: true); XCTFail("must refuse") } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: wt))
        let remote = try await branchExists("agent/add-a-file", in: bare)
        XCTAssertTrue(remote)
    }

    func testCleanUpRemoteAlreadyDeleted() async throws {
        let m = try manager(); let mock = MockBackend()
        let (id, _) = try await pushedSession(m, backend: mock)
        try await git(["push", "origin", "--delete", "agent/add-a-file"])
        m.updatePullRequest(id, status: .mock(.merged), error: nil, at: Date())
        let warnings = try await Finisher(manager: m, mainWorktree: repo, backend: mock).cleanUp(id, deleteRemoteBranch: true)
        XCTAssertEqual(warnings, [])
    }

    func testLetGoClosesPR() async throws {
        let m = try manager(); let mock = MockBackend()
        let (id, _) = try await pushedSession(m, backend: mock)
        try await Finisher(manager: m, mainWorktree: repo, backend: mock).letGoOfOpenRequest(id, close: true)
        XCTAssertEqual(mock.closed, [1])
        XCTAssertEqual(rec(m, id)?.pr?.watching, false)
    }

    func testLetGoLeavesPROpen() async throws {
        let m = try manager(); let mock = MockBackend()
        let (id, _) = try await pushedSession(m, backend: mock)
        try await Finisher(manager: m, mainWorktree: repo, backend: mock).letGoOfOpenRequest(id, close: false)
        XCTAssertEqual(mock.closed, [])
        XCTAssertTrue(m.watchedPullRequests.isEmpty)
    }

    func testDefaultDeleteRemote() {
        XCTAssertTrue(Finisher.defaultDeleteRemote(.merged))
        XCTAssertFalse(Finisher.defaultDeleteRemote(.closed))
        XCTAssertFalse(Finisher.defaultDeleteRemote(.inReview))
    }
}
