import XCTest
import MokaAgents
import MokaReview
@testable import MokaWorkflows

/// Records what the gate publishes; throws `failure` when set.
@MainActor
final class FakeSpecPublisher: WorkflowSpecPublisher {
    struct Call: Equatable { var title: String; var body: String; var message: String; var seenBefore: Date? = nil }
    var calls: [Call] = []
    var failure: Error?
    var url = "https://github.com/o/r/pull/7"
    /// The review ids each call returns, in turn (the last one repeats).
    var seen: [[String]] = [[]]

    func publishSpec(run: WorkflowRun, title: String, body: String, message: String,
                     seenBefore: Date?) async throws -> (url: String, seen: [String]) {
        if let failure { throw failure }
        calls.append(Call(title: title, body: body, message: message, seenBefore: seenBefore))
        return (url, seen[min(calls.count - 1, seen.count - 1)])
    }
}

@MainActor
final class SpecGateTests: XCTestCase {
    private let gate = "approve-spec"
    private let t = Date(timeIntervalSince1970: 1_700_000_000)

    private func gated() -> WorkflowRecipe {
        recipe(step("requirements", role: "spec-writer", artifacts: ["requirements": "{{run.dir}}/requirements.md"]),
               .approval(ApprovalNode(id: gate, artifacts: ["requirements"], reviseStep: "requirements")),
               step("after", role: "planner"))
    }

    private func launch(inPR: Bool?, publisher: FakeSpecPublisher, inputs: [String: String] = ["changeId": "coupons"])
        async throws -> (WorkflowRunner, FakeSessionHost, WorkflowStore, UUID) {
        let (runner, host, _, _, _, store) = makeRunner()
        runner.specPublisher = publisher
        var r = request(gated(), inputs: inputs)
        if let inPR { r.specReviewInPR = inPR }
        let id = try await runner.launch(r)
        await settle()
        host.complete(host.starts[0].id, "# Req v1"); await settle()
        return (runner, host, store, id)
    }

    func testDraftPRGatePublishesOnEachRevision() async throws {
        let publisher = FakeSpecPublisher()
        publisher.seen = [["r1"], ["r1", "r2"]]
        let (runner, host, _, id) = try await launch(inPR: true, publisher: publisher)
        XCTAssertEqual(runner.run(id)?.specReviewInPR, true)
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))
        XCTAssertEqual(publisher.calls, [.init(title: "Spec: My run", body: SpecReview.requestBody(firstArtifact: "# Req v1"),
                                               message: "Spec: coupons")])
        var e = try XCTUnwrap(runner.run(id)?.executions[gate])
        XCTAssertEqual(e.specPR, "https://github.com/o/r/pull/7")
        XCTAssertEqual(e.specSeenReviews, ["r1"])
        XCTAssertEqual(e.specRoundStart, t)
        let anchor = try XCTUnwrap(runner.run(id)?.anchorSession)
        XCTAssertEqual(runner.waitingSpecGate(anchor: anchor),
                       SpecGate(runID: id, key: gate, url: "https://github.com/o/r/pull/7", seen: ["r1"], since: t,
                                artifacts: ["requirements"]))
        XCTAssertNil(runner.waitingSpecGate(anchor: UUID()))

        runner.requestChanges(id, key: gate, feedback: "Narrow it")
        XCTAssertNil(runner.waitingSpecGate(anchor: anchor), "not waiting while the step revises")
        await settle()
        host.complete(host.starts[0].id, "# Req v2"); await settle()
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))
        XCTAssertEqual(publisher.calls.count, 2)
        XCTAssertEqual(publisher.calls.last?.message, "Spec: coupons (revision 2)")
        XCTAssertNil(publisher.calls.first?.seenBefore, "a new draft: everything on it is seen")
        XCTAssertEqual(publisher.calls.last?.seenBefore, t,
                       "reviews made after the gate was answered (while the step revised) count in the next round")
        XCTAssertEqual(publisher.calls.last?.body, SpecReview.requestBody(firstArtifact: "# Req v2"))
        e = try XCTUnwrap(runner.run(id)?.executions[gate])
        XCTAssertEqual(e.specSeenReviews, ["r1", "r2"])
        XCTAssertEqual(runner.waitingSpecGate(anchor: anchor)?.seen, ["r1", "r2"])

        runner.approve(id, key: gate)
        XCTAssertNil(runner.waitingSpecGate(anchor: anchor))
    }

    func testLocalGateDoesNotPublish() async throws {
        for inPR in [false, nil] as [Bool?] {
            let publisher = FakeSpecPublisher()
            let (runner, _, _, id) = try await launch(inPR: inPR, publisher: publisher)
            XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))
            XCTAssertTrue(publisher.calls.isEmpty)
            XCTAssertNil(runner.run(id)?.executions[gate]?.specPR)
            XCTAssertNil(runner.run(id)?.specReviewInPR, "a local run stores nothing")
            XCTAssertNil(runner.waitingSpecGate(anchor: try XCTUnwrap(runner.run(id)?.anchorSession)))
        }
    }

    func testPublishFailureWaitsLocally() async throws {
        let publisher = FakeSpecPublisher()
        publisher.failure = PublishFailure()
        let (runner, host, _, id) = try await launch(inPR: true, publisher: publisher)
        let run = try XCTUnwrap(runner.run(id))
        XCTAssertEqual(run.status, .needsUser(.approval))
        XCTAssertNil(run.executions[gate]?.specPR)
        XCTAssertTrue(run.events.contains { $0.text == "Could not open the draft PR: gh: not logged in" && $0.level == "warn" },
                      "\(run.events.map(\.text))")
        XCTAssertNil(runner.waitingSpecGate(anchor: try XCTUnwrap(run.anchorSession)))

        runner.approve(id, key: gate); await settle()
        XCTAssertEqual(runner.run(id)?.approvals.count, 1)
        XCTAssertEqual(host.starts.last?.title, "My run · after")
    }

    func testRetryOpensTheDraftAfterAFailure() async throws {
        let publisher = FakeSpecPublisher()
        publisher.failure = PublishFailure()
        let (runner, _, _, id) = try await launch(inPR: true, publisher: publisher)
        XCTAssertEqual(runner.run(id)?.executions[gate]?.specPublishError, "gh: not logged in")

        publisher.failure = nil
        let opened = await runner.retrySpecPublish(id, key: gate)
        XCTAssertTrue(opened)
        let e = try XCTUnwrap(runner.run(id)?.executions[gate])
        XCTAssertEqual(e.specPR, "https://github.com/o/r/pull/7")
        XCTAssertNil(e.specPublishError)
        XCTAssertEqual(e.state, .needsUser, "the gate still waits, now in the draft too")
        XCTAssertEqual(publisher.calls, [.init(title: "Spec: My run", body: SpecReview.requestBody(firstArtifact: "# Req v1"),
                                               message: "Spec: coupons")])
        XCTAssertEqual(runner.waitingSpecGate(anchor: try XCTUnwrap(runner.run(id)?.anchorSession))?.url,
                       "https://github.com/o/r/pull/7")
        XCTAssertTrue(runner.run(id)?.events.contains { $0.text == "Opened draft PR #7 for approve-spec" } == true)
        let again = await runner.retrySpecPublish(id, key: gate)
        XCTAssertFalse(again, "a gate already in a draft is not published again")
        XCTAssertEqual(publisher.calls.count, 1)
    }

    func testRetryThatFailsAgainKeepsTheReason() async throws {
        let publisher = FakeSpecPublisher()
        publisher.failure = PublishFailure()
        let (runner, _, _, id) = try await launch(inPR: true, publisher: publisher)
        let opened = await runner.retrySpecPublish(id, key: gate)
        XCTAssertFalse(opened)
        XCTAssertEqual(runner.run(id)?.executions[gate]?.specPublishError, "gh: not logged in")
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))
    }

    func testApprovalViewOffersRetryWhenTheDraftFailed() async throws {
        let publisher = FakeSpecPublisher()
        publisher.failure = PublishFailure()
        let (runner, _, _, id) = try await launch(inPR: true, publisher: publisher)
        let view = RunView(runner: runner, runID: id, git: FakeGit())
        view.tapArtifact("requirements")
        let detail = try XCTUnwrap(view.detailView as? ApprovalDetailView)
        XCTAssertEqual(detail.prLineText, "Could not open the draft PR: gh: not logged in")
        XCTAssertEqual(detail.prButtonTitle, "Retry")

        publisher.failure = nil
        detail.tapOpenPR()
        try await waitUntil { runner.run(id)?.executions[self.gate]?.specPR != nil }
        view.tapArtifact("requirements")
        let after = try XCTUnwrap(view.detailView as? ApprovalDetailView)
        XCTAssertEqual(after.prLineText, "In review in draft PR #7")
        XCTAssertEqual(after.prButtonTitle, "Open PR")
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            await settle()
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("timed out")
    }

    func testReplayDoesNotPublishAgain() async throws {
        let publisher = FakeSpecPublisher()
        publisher.seen = [["r1"]]
        let (_, host, store, id) = try await launch(inPR: true, publisher: publisher)
        XCTAssertEqual(publisher.calls.count, 1)

        let relaunched = makeRunner(store: store, host: host)
        relaunched.specPublisher = publisher
        relaunched.resume(id); await settle()
        XCTAssertEqual(relaunched.run(id)?.status, .needsUser(.approval))
        XCTAssertEqual(publisher.calls.count, 1, "a gate already asked is not published again")
        let anchor = try XCTUnwrap(relaunched.run(id)?.anchorSession)
        XCTAssertEqual(relaunched.waitingSpecGate(anchor: anchor),
                       SpecGate(runID: id, key: gate, url: "https://github.com/o/r/pull/7", seen: ["r1"], since: t,
                                artifacts: ["requirements"]))
    }

    // MARK: Answered from the PR

    private func status(_ state: PullRequestStatus.State = .open, decision: String? = nil) -> PullRequestStatus {
        PullRequestStatus(state: state, title: "T", isDraft: true, reviewDecision: decision, checksStatus: nil,
                          hasConflicts: false, headSHA: "h", unresolvedThreads: 0)
    }

    /// A run waiting at its spec gate, in draft PR #7 with review r0 from an earlier round.
    private func inPR(_ given: FakeSpecPublisher? = nil) async throws -> (WorkflowRunner, FakeSessionHost, UUID, UUID) {
        let publisher = given ?? FakeSpecPublisher()
        if given == nil { publisher.seen = [["r0"]] }
        let (runner, host, _, id) = try await launch(inPR: true, publisher: publisher, inputs: [:])
        return (runner, host, id, try XCTUnwrap(runner.run(id)?.anchorSession))
    }

    func testPRApprovalApprovesTheGate() async throws {
        let (runner, host, id, anchor) = try await inPR()
        let backend = SpecBackend()
        backend.reviewList = [PullRequestReview(id: "r0", author: "bo", state: .changesRequested),
                              PullRequestReview(id: "r1", author: "ana", state: .approved)]
        await runner.checkSpecGate(anchor: anchor, status: status(), backend: backend)
        XCTAssertEqual(backend.reviewCalls, [7])
        XCTAssertEqual(runner.run(id)?.approvals.map(\.revision), [1])
        XCTAssertEqual(runner.run(id)?.executions[gate]?.state, .done)
        await settle()
        XCTAssertEqual(host.starts.last?.title, "My run · after")
    }

    func testPRChangesRequestedRevises() async throws {
        let (runner, host, id, anchor) = try await inPR()
        let s0 = host.starts[0].id
        let backend = SpecBackend()
        backend.reviewList = [PullRequestReview(id: "r1", author: "ana", state: .changesRequested,
                                                submittedAt: t.addingTimeInterval(60), body: "Narrow it.")]
        let path = ".moka/specs/my-run/requirements.md"
        backend.comments = [ReviewComment(id: "c1", author: "ana", body: "Which version?", path: path, line: 1,
                                          createdAt: t.addingTimeInterval(30))]
        await runner.checkSpecGate(anchor: anchor, status: status(decision: "changes_requested"), backend: backend)
        let expected = SpecReview.feedback(comments: backend.comments, reviews: backend.reviewList, seen: ["r0"], since: t,
                                           artifacts: [("requirements", path, "# Req v1")])
        XCTAssertTrue(expected.contains("Which version?") && expected.contains("Narrow it."), expected)
        XCTAssertEqual(runner.run(id)?.executions[gate]?.pendingFeedback, expected)
        await settle()
        XCTAssertEqual(host.sends.last?.id, s0)
        XCTAssertEqual(host.sends.last?.prompt, "Revise requirements based on this feedback:\n\n" + expected)
    }

    func testChangesRequestedWithoutWordsStillRevises() async throws {
        let (runner, _, id, anchor) = try await inPR()
        let backend = SpecBackend()
        backend.reviewList = [PullRequestReview(id: "r1", author: "ana", state: .changesRequested)]
        await runner.checkSpecGate(anchor: anchor, status: status(), backend: backend)
        XCTAssertEqual(runner.run(id)?.executions[gate]?.pendingFeedback,
                       "ana requested changes on the draft PR without a comment. Review the spec and improve it.")
    }

    func testApprovalViewShowsThePR() async throws {
        let (runner, _, id, _) = try await inPR()
        let view = RunView(runner: runner, runID: id, git: FakeGit())
        var opened: [URL] = []
        view.onOpenURL = { opened.append($0) }
        view.tapArtifact("requirements")
        let detail = try XCTUnwrap(view.detailView as? ApprovalDetailView)
        XCTAssertEqual(detail.prLineText, "In review in draft PR #7")
        detail.tapOpenPR()
        XCTAssertEqual(opened, [URL(string: "https://github.com/o/r/pull/7")!])

        runner.approve(id, key: gate)
        XCTAssertNil(detail.prLineText, "an answered gate is not in review any more")

        let (local, _, localID) = try await { () async throws -> (WorkflowRunner, FakeSessionHost, UUID) in
            let (r, h, _, i) = try await launch(inPR: false, publisher: FakeSpecPublisher())
            return (r, h, i)
        }()
        let localView = RunView(runner: local, runID: localID, git: FakeGit())
        localView.tapArtifact("requirements")
        XCTAssertNil(try XCTUnwrap(localView.detailView as? ApprovalDetailView).prLineText)
    }

    func testReviewsActedOnStaySeenWhenTheNextReadFails() async throws {
        let publisher = FakeSpecPublisher()
        publisher.seen = [["r0"], []]   // the second read failed: nothing comes back
        let (runner, host, id, anchor) = try await inPR(publisher)
        let backend = SpecBackend()
        backend.reviewList = [PullRequestReview(id: "r0", author: "bo", state: .commented),
                              PullRequestReview(id: "r1", author: "ana", state: .changesRequested, body: "Narrow it.")]
        await runner.checkSpecGate(anchor: anchor, status: status(decision: "changes_requested"), backend: backend)
        XCTAssertEqual(runner.run(id)?.executions[gate]?.pendingFeedback, "ana: Narrow it.")
        await settle()
        host.complete(host.starts[0].id, "# Req v2"); await settle()
        XCTAssertEqual(publisher.calls.count, 2)
        XCTAssertEqual(runner.run(id)?.executions[gate]?.specSeenReviews, ["r0", "r1"])

        // ana's request still stands (she has not looked again): not sent a second time.
        await runner.checkSpecGate(anchor: anchor, status: status(decision: "changes_requested"), backend: backend)
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))
        XCTAssertNil(runner.run(id)?.executions[gate]?.pendingFeedback)
    }

    func testClosedDraftHandsTheGateBack() async throws {
        for state in [PullRequestStatus.State.closed, .merged] {
            let publisher = FakeSpecPublisher()
            let (runner, host, id, anchor) = try await inPR(publisher)
            let backend = SpecBackend()
            backend.reviewList = [PullRequestReview(id: "r1", author: "ana", state: .approved)]
            await runner.checkSpecGate(anchor: anchor, status: status(state, decision: "approved"), backend: backend)
            XCTAssertEqual(backend.reviewCalls, [], "a closed or merged draft is not read")
            let run = try XCTUnwrap(runner.run(id))
            XCTAssertEqual(run.status, .needsUser(.approval), "nothing is answered for the user")
            XCTAssertTrue(run.approvals.isEmpty)
            XCTAssertNil(run.executions[gate]?.specPR)
            XCTAssertNil(runner.waitingSpecGate(anchor: anchor))
            XCTAssertEqual(run.specReviewInPR, false, "later revisions are not published again")
            XCTAssertEqual(run.events.last?.text, "Draft PR #7 was \(state.rawValue). Answer \(gate) here.")
            XCTAssertEqual(run.events.last?.level, "warn")

            runner.requestChanges(id, key: gate, feedback: "More")
            await settle()
            host.complete(host.starts[0].id, "# Req v2"); await settle()
            XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))
            XCTAssertEqual(publisher.calls.count, 1)
        }
    }

    func testPendingVerdictsLeaveTheGateWaiting() async throws {
        let (runner, _, id, anchor) = try await inPR()
        let backend = SpecBackend()

        // Open, but nothing decisive yet: a comment, a request for changes from the last round, branch protection.
        backend.reviewList = [PullRequestReview(id: "r0", author: "bo", state: .changesRequested),
                              PullRequestReview(id: "r1", author: "ana", state: .commented)]
        await runner.checkSpecGate(anchor: anchor, status: status(decision: "changes_requested"), backend: backend)
        backend.reviewList = [PullRequestReview(id: "r2", author: "ana", state: .approved)]
        await runner.checkSpecGate(anchor: anchor, status: status(decision: "review_required"), backend: backend)
        XCTAssertEqual(runner.run(id)?.status, .needsUser(.approval))
        XCTAssertTrue(runner.run(id)?.approvals.isEmpty == true)
        XCTAssertNil(runner.run(id)?.executions[gate]?.pendingFeedback)

        // Not a spec gate: another session, or a run already answered.
        await runner.checkSpecGate(anchor: UUID(), status: status(decision: "approved"), backend: backend)
        runner.approve(id, key: gate)
        let calls = backend.reviewCalls.count
        await runner.checkSpecGate(anchor: anchor, status: status(decision: "approved"), backend: backend)
        XCTAssertEqual(backend.reviewCalls.count, calls)
    }
}

/// A forge holding the draft's reviews and comments.
final class SpecBackend: ReviewBackend, @unchecked Sendable {
    var reviewList: [PullRequestReview] = []
    var comments: [ReviewComment] = []
    private(set) var reviewCalls: [Int] = []
    var provider: ReviewProvider { .github }
    func reviews(number: Int) async throws -> [PullRequestReview] { reviewCalls.append(number); return reviewList }
    func details(number: Int) async throws -> PullRequestDetails {
        let s = PullRequestSummary(number: number, title: "T", author: "me", sourceBranch: "h", targetBranch: "main", state: "OPEN",
                                   isDraft: true, url: "", updatedAt: nil)
        return (s, "", comments, [])
    }
    func list(state: ReviewListFilter) async throws -> [PullRequestSummary] { [] }
    func summary(number: Int) async throws -> PullRequestSummary { throw ReviewError.failed("unused") }
    func diff(number: Int) async throws -> String { "" }
    func revisions(number: Int) async throws -> (base: String?, head: String) { (nil, "h") }
    func comment(number: Int, body: String) async throws {}
    func lineComment(number: Int, path: String, line: Int, body: String) async throws {}
    func approve(number: Int) async throws {}
    func merge(number: Int, method: MergeMethod) async throws {}
    func checkout(number: Int) async throws {}
    func createRequest(title: String, body: String, source: String, target: String) async throws -> String { "" }
    func status(number: Int) async throws -> PullRequestStatus { throw ReviewError.failed("unused") }
    func close(number: Int) async throws {}
}

private struct PublishFailure: LocalizedError { var errorDescription: String? { "gh: not logged in" } }
