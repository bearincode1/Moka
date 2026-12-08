import Foundation
import XCTest
import MokaCore
import MokaReview
@testable import MokaWorkflows

final class SpecReviewTests: XCTestCase {
    private func review(_ id: String, _ author: String, _ state: PullRequestReview.State, at minute: Int = 0,
                        body: String = "") -> PullRequestReview {
        PullRequestReview(id: id, author: author, state: state, submittedAt: Date(timeIntervalSince1970: Double(minute * 60)),
                          body: body)
    }

    func testApprovalNodeReviewInDecodes() throws {
        let plain = try JSONDecoder().decode(ApprovalNode.self, from: Data(#"{"id":"g","artifacts":["a"],"reviseStep":"s"}"#.utf8))
        XCTAssertNil(plain.reviewIn)
        let pr = try JSONDecoder().decode(ApprovalNode.self,
                                          from: Data(#"{"id":"g","artifacts":["a"],"reviseStep":"s","reviewIn":"draftPR"}"#.utf8))
        XCTAssertEqual(pr.reviewIn, .draftPR)
        let again = try JSONDecoder().decode(ApprovalNode.self, from: try JSONEncoder().encode(pr))
        XCTAssertEqual(again, pr)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(plain), as: UTF8.self).contains("reviewIn"))

        // Runs and executions saved before the new fields existed still decode.
        let e = try JSONDecoder().decode(NodeExecution.self, from: Data(#"{"key":"g#1","nodeID":"g"}"#.utf8))
        XCTAssertNil(e.specPR); XCTAssertNil(e.specSeenReviews); XCTAssertNil(e.specRoundStart)
        let recipe = WorkflowRecipe(version: 1, name: "r", description: nil, inputs: [:],
                                    steps: [.step(StepNode(id: "a", role: "coder", prompt: "p"))])
        let run = WorkflowRun(title: "T", slug: "t", recipe: recipe, recipeText: "", recipeScope: .project, inputs: [:],
                              agents: [:], baseCommit: "abc", createdAt: Date(), updatedAt: Date(), status: .running)
        var json = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(run)) as! [String: Any]
        json["specReviewInPR"] = nil
        let old = try JSONDecoder().decode(WorkflowRun.self, from: try JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.specReviewInPR)
    }

    func testVerdictOwnRule() {
        XCTAssertEqual(SpecReview.verdict(decision: nil, reviews: [review("1", "ana", .approved)], seen: []), .approved)
        XCTAssertEqual(SpecReview.verdict(decision: nil, reviews: [review("1", "ana", .approved, at: 1),
                                                                   review("2", "bo", .changesRequested, at: 2)], seen: []),
                       .changesRequested, "one approval and another reviewer's request for changes")
        XCTAssertEqual(SpecReview.verdict(decision: nil, reviews: [review("1", "ana", .changesRequested, at: 1),
                                                                   review("2", "ana", .approved, at: 2)], seen: []),
                       .approved, "a reviewer's latest review counts")
        XCTAssertEqual(SpecReview.verdict(decision: nil, reviews: [review("1", "ana", .approved, at: 1),
                                                                   review("2", "ana", .commented, at: 2)], seen: []),
                       .approved, "a later comment does not undo an approval")
        XCTAssertEqual(SpecReview.verdict(decision: nil, reviews: [review("1", "ana", .commented)], seen: []), .pending)
        XCTAssertEqual(SpecReview.verdict(decision: nil, reviews: [review("1", "ana", .changesRequested)], seen: ["1"]),
                       .pending, "reviews seen when the round opened are ignored")
        XCTAssertEqual(SpecReview.verdict(decision: nil, reviews: [], seen: []), .pending)
    }

    func testVerdictForgeDecision() {
        XCTAssertEqual(SpecReview.verdict(decision: "approved", reviews: [review("2", "ana", .approved)], seen: ["1"]), .approved)
        XCTAssertEqual(SpecReview.verdict(decision: "approved", reviews: [], seen: []), .pending,
                       "the forge's approval needs a review of this round")
        XCTAssertEqual(SpecReview.verdict(decision: "approved", reviews: [review("1", "ana", .approved)], seen: ["1"]), .pending,
                       "an approval kept from an earlier round or gate does not approve the new revision")
        XCTAssertEqual(SpecReview.verdict(decision: "review_required", reviews: [review("1", "ana", .approved)], seen: []),
                       .pending, "branch protection wants more approvals")
        XCTAssertEqual(SpecReview.verdict(decision: "changes_requested", reviews: [review("1", "ana", .changesRequested)],
                                          seen: ["1"]),
                       .pending, "a request for changes still standing from the last round")
        XCTAssertEqual(SpecReview.verdict(decision: "changes_requested",
                                          reviews: [review("1", "ana", .changesRequested), review("2", "ana", .changesRequested)],
                                          seen: ["1"]), .changesRequested)
    }

    func testFeedbackFromComments() {
        let since = Date(timeIntervalSince1970: 100)
        let artifact = (name: "proposal", path: "openspec/changes/x/proposal.md", text: "# Proposal\n## Why\nCustomers asked.\n")
        let comments = [
            ReviewComment(id: "c1", author: "ana", body: "Which customers?", path: "openspec/changes/x/proposal.md", line: 3,
                          createdAt: Date(timeIntervalSince1970: 200)),
            ReviewComment(id: "c0", author: "ana", body: "old", path: "openspec/changes/x/proposal.md", line: 1,
                          createdAt: Date(timeIntervalSince1970: 50)),
            ReviewComment(id: "c2", author: "bo", body: "Looks big overall.", createdAt: Date(timeIntervalSince1970: 300)),
            // GitHub's details list a review's body as a comment too (same id): it is not repeated.
            ReviewComment(id: "r1", author: "ana", body: "[Changes requested] Narrow the scope.", createdAt: Date(timeIntervalSince1970: 300)),
        ]
        let reviews = [review("r1", "ana", .changesRequested, at: 5, body: "Narrow the scope."),
                       review("r0", "bo", .changesRequested, at: 1, body: "seen already")]
        let text = SpecReview.feedback(comments: comments, reviews: reviews, seen: ["r0"], since: since, artifacts: [artifact])
        let expected = StepText.gateFeedback(
            comments: [GateComment(artifact: "proposal", quote: "Customers asked.", text: "ana: Which customers?")],
            general: "ana: Narrow the scope.\n\nbo: Looks big overall.", order: ["proposal"])
        XCTAssertEqual(text, expected)
        XCTAssertFalse(text.contains("old"))
        XCTAssertFalse(text.contains("seen already"))
    }

    func testFeedbackKeepsTheBodiesOfEveryNewReview() {
        let reviews = [review("r1", "ana", .changesRequested, at: 5, body: "Narrow the scope."),
                       review("r2", "bo", .commented, at: 6, body: "Also name the error codes."),
                       review("r3", "cy", .approved, at: 7, body: "  "),
                       review("r0", "dee", .commented, at: 1, body: "seen already")]
        // GitHub lists review bodies as comments with the review's id: not repeated.
        let comments = [ReviewComment(id: "r2", author: "bo", body: "Also name the error codes.",
                                      createdAt: Date(timeIntervalSince1970: 360))]
        let text = SpecReview.feedback(comments: comments, reviews: reviews, seen: ["r0"], since: Date(timeIntervalSince1970: 0),
                                       artifacts: [])
        XCTAssertEqual(text, "ana: Narrow the scope.\n\nbo: Also name the error codes.")
    }

    func testSpecTexts() {
        let recipe = WorkflowRecipe(version: 1, name: "r", description: nil, inputs: [:],
                                    steps: [.step(StepNode(id: "a", role: "coder", prompt: "p"))])
        var run = WorkflowRun(title: "Add coupons", slug: "add-coupons", recipe: recipe, recipeText: "", recipeScope: .project,
                              inputs: ["changeId": ""], agents: [:], baseCommit: "abc", createdAt: Date(), updatedAt: Date(),
                              status: .running)
        XCTAssertEqual(SpecReview.commitMessage(run, revision: 1), "Spec: add-coupons")
        run.inputs["changeId"] = "coupon-codes"
        XCTAssertEqual(SpecReview.commitMessage(run, revision: 1), "Spec: coupon-codes")
        XCTAssertEqual(SpecReview.commitMessage(run, revision: 2), "Spec: coupon-codes (revision 2)")
        XCTAssertEqual(SpecReview.requestTitle(run), "Spec: Add coupons")
        let body = SpecReview.requestBody(firstArtifact: "# Proposal")
        XCTAssertTrue(body.hasPrefix("Spec under review. The code will follow on this pull request once the spec is approved.\n\n"))
        XCTAssertTrue(body.hasSuffix("# Proposal"))
    }
}
