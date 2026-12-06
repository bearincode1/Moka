import XCTest
import IDEmCore
@testable import IDEmWorkflows

@MainActor
final class ReviewerHintTests: XCTestCase {
    func testReviewingRolesComeFromReviewBlocksAndVerdictLoops() throws {
        let r = try builtInRecipe("feature-pipeline")
        XCTAssertEqual(ReviewerHint.reviewingRoles(r, role: builtInRole), ["design-reviewer", "reviewer", "test-reviewer", "aggregator"])
        XCTAssertEqual(ReviewerHint.writingRoles(r, role: builtInRole), ["designer", "coder", "validator"])
    }

    func testLoopWithoutOfUsesItsLastStep() {
        let loop = WorkflowNode.loop(RepeatNode(id: "l", steps: [step("code", role: "coder"), step("check", role: "planner")],
                                                maxIterations: 3, stopCondition: .verdict(.approved, of: nil)))
        XCTAssertEqual(ReviewerHint.reviewingRoles(recipe(loop), role: builtInRole), ["planner"])
    }

    func testClashNeedsSameProfileAndModel() {
        let a = ["coder": ResolvedAgent(profileID: "claude", model: "opus", warning: nil),
                 "reviewer": ResolvedAgent(profileID: "claude", model: "opus", warning: nil)]
        XCTAssertEqual(ReviewerHint.clash(reviewer: "reviewer", agents: a, writers: ["coder"]), "coder")
        var b = a; b["reviewer"]?.model = "sonnet"
        XCTAssertNil(ReviewerHint.clash(reviewer: "reviewer", agents: b, writers: ["coder"]))
        var c = a; c["coder"]?.model = nil; c["reviewer"]?.model = ""
        XCTAssertEqual(ReviewerHint.clash(reviewer: "reviewer", agents: c, writers: ["coder"]), "coder")
        var d = a; d["reviewer"]?.profileID = "codex"
        XCTAssertNil(ReviewerHint.clash(reviewer: "reviewer", agents: d, writers: ["coder"]))
        XCTAssertNil(ReviewerHint.clash(reviewer: "reviewer", agents: a, writers: ["reviewer"]), "a role never clashes with itself")
    }

    func testSuggestionPrefersVerifiedOtherAgentThenOtherModel() {
        let cur = ResolvedAgent(profileID: "claude", model: "opus", warning: nil)
        XCTAssertEqual(ReviewerHint.suggestion(for: cur, profiles: AgentProfile.builtIns, verified: ["claude", "codex"],
                                               models: { _ in [] })?.profileID, "codex")
        XCTAssertEqual(ReviewerHint.suggestion(for: cur, profiles: AgentProfile.builtIns, verified: ["claude"],
                                               models: { _ in ["opus", "sonnet"] }),
                       ResolvedAgent(profileID: "claude", model: "sonnet", warning: nil))
        XCTAssertNil(ReviewerHint.suggestion(for: cur, profiles: AgentProfile.builtIns, verified: [], models: { _ in ["opus"] }))
        XCTAssertNil(ReviewerHint.suggestion(for: cur, profiles: AgentProfile.builtIns, verified: ["gone"], models: { _ in [] }),
                     "a verified id with no profile is not suggested")
    }
}
