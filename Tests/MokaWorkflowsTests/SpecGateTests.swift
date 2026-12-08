import XCTest
import MokaAgents
@testable import MokaWorkflows

/// Records what the gate publishes; throws `failure` when set.
@MainActor
final class FakeSpecPublisher: WorkflowSpecPublisher {
    struct Call: Equatable { var title: String; var body: String; var message: String }
    var calls: [Call] = []
    var failure: Error?
    var url = "https://github.com/o/r/pull/7"
    /// The review ids each call returns, in turn (the last one repeats).
    var seen: [[String]] = [[]]

    func publishSpec(run: WorkflowRun, title: String, body: String, message: String) async throws -> (url: String, seen: [String]) {
        if let failure { throw failure }
        calls.append(Call(title: title, body: body, message: message))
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
}

private struct PublishFailure: LocalizedError { var errorDescription: String? { "gh: not logged in" } }
