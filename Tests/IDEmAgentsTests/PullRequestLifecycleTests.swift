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
}
