import AppKit
import XCTest
import MokaCore
import MokaReview
@testable import MokaAgents

final class PRWatcherTests: SessionGitTestCase {
    private func inReview(_ m: SessionManager, title: String = "Add a file", number: Int = 3) async throws -> UUID {
        let id = try await session(m, title: title)
        m.markFinished(id, .mrOpened("https://github.com/o/r/pull/\(number)"))
        return id
    }

    func testEventsFromTransitions() {
        typealias W = PRWatcher
        XCTAssertEqual(W.events(old: nil, new: .mock(.open)), [])
        XCTAssertEqual(W.events(old: nil, new: .mock(.merged)), [.merged])
        XCTAssertEqual(W.events(old: .mock(.open), new: .mock(.open, decision: "changes_requested")), [.changesRequested])
        XCTAssertEqual(W.events(old: .mock(.open), new: .mock(.open, decision: "approved")), [.approved])
        XCTAssertEqual(W.events(old: .mock(.open, decision: "approved"), new: .mock(.open, decision: "approved")), [])
        XCTAssertEqual(W.events(old: .mock(.open, checks: "pending"), new: .mock(.open, checks: "failure")), [.checksFailed])
        XCTAssertEqual(W.events(old: .mock(.open, checks: "failure"), new: .mock(.open, checks: "failure")), [])
        XCTAssertEqual(W.events(old: .mock(.open, checks: "failure", head: "a"), new: .mock(.open, checks: "failure", head: "b")), [.checksFailed])
        XCTAssertEqual(W.events(old: .mock(.open), new: .mock(.open, conflicts: true)), [.conflict])
        XCTAssertEqual(W.events(old: .mock(.open, unresolved: 1), new: .mock(.open, unresolved: 3)), [.newComments(2)])
        XCTAssertEqual(W.events(old: .mock(.open, unresolved: 3), new: .mock(.open, unresolved: 1)), [])
        XCTAssertEqual(W.events(old: .mock(.open, unresolved: nil), new: .mock(.open, unresolved: 3)), [])
        XCTAssertEqual(W.events(old: .mock(.open), new: .mock(.merged)), [.merged])
        XCTAssertEqual(W.events(old: .mock(.open), new: .mock(.closed)), [.closed])
    }

    func testPollUpdatesRecordAndStopsAfterMerge() async throws {
        let m = try manager(); let id = try await inReview(m)
        let mock = MockBackend(); mock.statuses = [.success(.mock(.open)), .success(.mock(.merged))]
        let w = PRWatcher(manager: m, backend: { mock })
        var events: [PREvent] = []
        w.onEvent = { _, e in events.append(e) }
        await w.pollNow()
        XCTAssertEqual(rec(m, id)?.reviewPhase, .inReview)
        await w.pollNow()
        XCTAssertEqual(rec(m, id)?.reviewPhase, .merged)
        XCTAssertEqual(rec(m, id)?.status, .done)
        XCTAssertEqual(events, [.merged])
        await w.pollNow()
        XCTAssertEqual(mock.statusCalls, 2)
    }

    func testPollReachesFixRounds() async throws {
        let m = try manager(); let id = try await inReview(m)
        let mock = MockBackend(); mock.comments = []
        let w = PRWatcher(manager: m, backend: { mock })
        w.fixRounds = FixRounds(manager: m, mainWorktree: repo)
        await w.pollNow()   // the first sighting
        mock.comments = [ReviewComment(id: "c1", author: "ana", body: "Rename this.", reviewID: "r1")]
        m.setFixMode(id, .manual)   // collect only
        await w.pollNow()
        XCTAssertEqual(rec(m, id)?.pr?.inbox?.map(\.id), ["c1"])
    }

    func testOnPolledAfterEachSuccessfulPoll() async throws {
        let m = try manager(); let id = try await inReview(m)
        let mock = MockBackend()
        mock.statuses = [.success(.mock(.open, decision: "approved")), .failure(ReviewError.failed("offline")), .success(.mock(.closed))]
        let w = PRWatcher(manager: m, backend: { mock })
        var polled: [(UUID, PullRequestStatus.State, String?)] = []
        w.onPolled = { sid, status, backend in
            XCTAssertTrue(backend is MockBackend)
            polled.append((sid, status.state, status.reviewDecision))
        }
        await w.pollNow(); await w.pollNow(); await w.pollNow()
        XCTAssertEqual(polled.map(\.0), [id, id], "not after a failed poll")
        XCTAssertEqual(polled.map(\.1), [.open, .closed])
        XCTAssertEqual(polled.first?.2, "approved")
    }

    func testPollsSequentially() async throws {
        let m = try manager()
        _ = try await inReview(m, title: "One", number: 1)
        _ = try await inReview(m, title: "Two", number: 2)
        let mock = MockBackend(); mock.statusDelay = 50_000_000
        let w = PRWatcher(manager: m, backend: { mock })
        async let a: Void = w.pollNow()
        async let b: Void = w.pollNow()
        _ = await (a, b)
        XCTAssertEqual(mock.maxInFlight, 1)
        XCTAssertEqual(mock.statusCalls, 2)
    }

    func testNotAuthenticatedPauses() async throws {
        let m = try manager(); let id = try await inReview(m)
        let mock = MockBackend(); mock.statuses = [.failure(ReviewError.notAuthenticated(.github)), .success(.mock(.open))]
        let w = PRWatcher(manager: m, backend: { mock })
        await w.pollNow()
        XCTAssertNotNil(w.pausedReason)
        XCTAssertNotNil(rec(m, id)?.pr?.lastError)
        await w.pollNow()
        XCTAssertEqual(mock.statusCalls, 1)
        await w.pollNow(force: true)
        XCTAssertEqual(mock.statusCalls, 2)
        XCTAssertNil(w.pausedReason)
        XCTAssertNil(rec(m, id)?.pr?.lastError)
    }

    func testNetworkErrorRetries() async throws {
        let m = try manager(); let id = try await inReview(m)
        let mock = MockBackend(); mock.statuses = [.failure(ReviewError.failed("offline")), .success(.mock(.open))]
        let w = PRWatcher(manager: m, backend: { mock })
        await w.pollNow()
        XCTAssertEqual(rec(m, id)?.pr?.lastError, "offline")
        XCTAssertNil(w.pausedReason)
        await w.pollNow()
        XCTAssertEqual(mock.statusCalls, 2)
        XCTAssertNil(rec(m, id)?.pr?.lastError)
    }

    func testNoBackend() async throws {
        let m = try manager(); _ = try await inReview(m)
        let w = PRWatcher(manager: m, backend: { nil })
        await w.pollNow()
        XCTAssertEqual(w.pausedReason, "No GitHub or GitLab remote")
    }

    func testNothingWatchedMakesNoCall() async throws {
        let m = try manager(); _ = try await session(m)
        var asked = false
        let w = PRWatcher(manager: m, backend: { asked = true; return MockBackend() })
        await w.pollNow()
        XCTAssertFalse(asked)
    }

    func testIntervals() {
        XCTAssertEqual(PRWatcher.activeInterval, 90)
        XCTAssertEqual(PRWatcher.inactiveInterval, 300)
    }
}
