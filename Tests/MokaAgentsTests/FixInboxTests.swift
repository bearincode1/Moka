import Foundation
import XCTest
import MokaCore
import MokaReview
@testable import MokaAgents

final class FixInboxTests: SessionGitTestCase {
    private let now = Date(timeIntervalSince1970: 10_000)

    private func pr(seen: [String]? = [], quietSince: Date? = nil) -> SessionPullRequest {
        var p = SessionPullRequest(url: "https://github.com/o/r/pull/4", number: 4)
        p.seenItems = seen; p.quietSince = quietSince
        return p
    }

    private func status(head: String = "h2", conflicts: Bool = false, checks: String? = nil) -> PullRequestStatus {
        PullRequestStatus(state: .open, title: "T", isDraft: false, reviewDecision: nil, checksStatus: checks,
                          hasConflicts: conflicts, headSHA: head, unresolvedThreads: 0)
    }

    private func comment(_ id: String, _ author: String = "ana", _ body: String = "Rename this.", resolved: Bool? = nil,
                         review: String? = nil) -> ReviewComment {
        ReviewComment(id: id, author: author, body: body, path: "a.php", line: 3, isResolved: resolved, threadID: id, reviewID: review)
    }

    private func update(_ p: SessionPullRequest, _ s: PullRequestStatus, comments: [ReviewComment] = [],
                        checks: [ReviewCheck] = []) -> FixInbox.Update {
        FixInbox.update(pr: p, status: s, comments: comments, checks: checks, requestAuthor: "me", base: "main", tip: "h2", now: now)
    }

    func testOldRecordsDecode() throws {
        let old = try JSONDecoder().decode(SessionPullRequest.self, from: Data(#"{"url":"u","number":4,"watching":true}"#.utf8))
        XCTAssertEqual(old.mode, .prepare)
        XCTAssertNil(old.inbox)
        var p = old
        p.fixMode = .auto
        let item = FixItem(id: "c1", kind: .comment, author: "ana", path: "a.php", line: 3, text: "x")
        p.round = FixRound(number: 1, items: [item], phase: .ready, automatic: true, startedAt: now)
        p.replies = [FixReply(comment: item, body: "No")]
        let again = try JSONDecoder().decode(SessionPullRequest.self, from: try JSONEncoder().encode(p))
        XCTAssertEqual(again, p)
        XCTAssertEqual(again.mode, .auto)
    }

    func testFirstSightingIsBaseline() {
        let u = update(pr(seen: nil), status(conflicts: true),
                       comments: [comment("1"), comment("2")], checks: [ReviewCheck(name: "lint", state: "fail", logTail: "boom")])
        XCTAssertEqual(u.added, [])
        XCTAssertEqual(Set(u.seen), ["1", "2", "check:lint@h2", "conflict@h2"])
    }

    func testNewCommentsAdded() {
        let u = update(pr(seen: ["1"]), status(), comments: [comment("1"), comment("2", review: "r9")])
        XCTAssertEqual(u.added, [FixItem(id: "2", kind: .comment, author: "ana", path: "a.php", line: 3, text: "Rename this.",
                                         threadID: "2", reviewID: "r9")])
        XCTAssertEqual(u.seen, ["2"])
        XCTAssertEqual(u.quietSince, now)
        let earlier = Date(timeIntervalSince1970: 5)
        XCTAssertEqual(update(pr(seen: ["1"], quietSince: earlier), status(), comments: [comment("1")]).quietSince, earlier)
    }

    func testSkipsAuthorBotsResolvedAndApprovals() {
        let u = update(pr(), status(), comments: [
            comment("a", "me"), comment("b", "ci[bot]"), comment("c", resolved: true),
            comment("d", "bo", "[Approved] LGTM"), comment("e", "bo", "  \n"), comment("f", "bo", "[Changes requested] Split it"),
        ])
        XCTAssertEqual(u.added.map(\.id), ["f"])
    }

    func testChecksOnlyOnPushedHeadAndConflict() {
        let checks = [ReviewCheck(name: "lint", state: "fail", logTail: "boom"), ReviewCheck(name: "unit", state: "failed"),
                      ReviewCheck(name: "build", state: "pass")]
        let u = update(pr(), status(conflicts: true), checks: checks)
        XCTAssertEqual(u.added.map(\.id), ["check:lint@h2", "check:unit@h2", "conflict@h2"])
        XCTAssertEqual(u.added[0].log, "boom")
        XCTAssertEqual(u.added[0].text, "lint")
        XCTAssertEqual(u.added[2].text, "Conflicts with main")
        XCTAssertEqual(update(pr(), status(head: "other"), checks: checks).added, [], "checks of a head Moka did not push")
        XCTAssertEqual(update(pr(seen: ["check:lint@h2", "check:unit@h2", "conflict@h2"]), status(conflicts: true), checks: checks).added, [])
    }

    func testMayStart() {
        let loose = FixItem(id: "c", kind: .comment, text: "x")
        let reviewed = FixItem(id: "c", kind: .comment, text: "x", reviewID: "r")
        let check = FixItem(id: "check:lint@h", kind: .check, text: "lint")
        let conflict = FixItem(id: "conflict@h", kind: .conflict, text: "Conflicts with main")
        XCTAssertFalse(FixInbox.mayStart(inbox: [], quietSince: nil, status: status(), now: now))
        XCTAssertFalse(FixInbox.mayStart(inbox: [loose], quietSince: now.addingTimeInterval(-299), status: status(), now: now))
        XCTAssertTrue(FixInbox.mayStart(inbox: [loose], quietSince: now.addingTimeInterval(-300), status: status(), now: now))
        XCTAssertTrue(FixInbox.mayStart(inbox: [loose, reviewed], quietSince: now, status: status(), now: now))
        XCTAssertFalse(FixInbox.mayStart(inbox: [check], quietSince: nil, status: status(checks: "pending"), now: now))
        XCTAssertTrue(FixInbox.mayStart(inbox: [check], quietSince: nil, status: status(checks: "failure"), now: now))
        XCTAssertTrue(FixInbox.mayStart(inbox: [conflict], quietSince: nil, status: status(), now: now))
    }

    func testSignatureIgnoresNumbers() {
        let a = FixItem(id: "check:lint@1", kind: .check, text: "lint", log: "took 12s\nerror at 10:01\nfail")
        let b = FixItem(id: "check:lint@2", kind: .check, text: "lint", log: "took 98s\nerror at 11:47\nfail")
        let c = FixItem(id: "check:lint@3", kind: .check, text: "lint", log: "took 98s\nerror at 11:47\nother")
        XCTAssertEqual(FixInbox.signature(a), FixInbox.signature(b))
        XCTAssertNotEqual(FixInbox.signature(a), FixInbox.signature(c))
    }

    func testSetFixModeResetsLimit() async throws {
        let m = try manager()
        let id = try await session(m)
        m.markFinished(id, .mrOpened("https://github.com/o/r/pull/4"))
        m.updateFixes(id) { $0.autoRounds = 3; $0.attention = "x" }
        m.setFixMode(id, .manual)
        let p = try XCTUnwrap(rec(m, id)?.pr)
        XCTAssertEqual(p.mode, .manual)
        XCTAssertEqual(p.autoRounds, 0)
        XCTAssertNil(p.attention)
    }
}
