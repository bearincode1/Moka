import XCTest
import MokaCore
@testable import MokaWorkflows

final class RoleTests: XCTestCase {
    func testResolutionOrder() {
        let role = WorkflowRole(id: "coder", name: "Coder", description: "", access: .write, instructions: "",
                                profile: "codex", model: "m-role")
        let all: Set<String> = ["claude", "codex", "copilot"]
        func r(_ sp: String?, _ sm: String?, _ ps: FlowStageChoice?) -> ResolvedAgent {
            RoleResolver.resolve(role: role, stepProfile: sp, stepModel: sm, projectSetting: ps, defaultProfile: "claude",
                                 profileExists: all.contains, profileName: { $0 })
        }
        XCTAssertEqual(r("copilot", "x", FlowStageChoice(profileID: "claude", model: "y")), ResolvedAgent(profileID: "copilot", model: "x", warning: nil))
        XCTAssertEqual(r(nil, nil, FlowStageChoice(profileID: "claude", model: "y")), ResolvedAgent(profileID: "claude", model: "y", warning: nil))
        XCTAssertEqual(r(nil, nil, nil), ResolvedAgent(profileID: "codex", model: "m-role", warning: nil))
    }

    func testMissingProfileFallsThroughWithWarningAndDropsItsModel() {
        let role = WorkflowRole(id: "reviewer", name: "Reviewer", description: "", access: .readOnly, instructions: "",
                                profile: "gemini", model: "g-2")
        let a = RoleResolver.resolve(role: role, stepProfile: nil, stepModel: nil, projectSetting: nil, defaultProfile: "claude",
                                     profileExists: { $0 == "claude" }, profileName: { $0 == "claude" ? "Claude Code" : $0 })
        XCTAssertEqual(a.profileID, "claude"); XCTAssertNil(a.model)
        XCTAssertEqual(a.warning, "reviewer: profile `gemini` not installed, using Claude Code")
    }

    func testBuiltInRolesDecodeAndReviewersAskForVerdict() throws {
        let roles = try BuiltInResources.roles()
        XCTAssertEqual(Set(roles.map(\.id)), ["spec-writer", "designer", "design-reviewer", "planner", "coder", "reviewer",
                                              "test-reviewer", "aggregator", "validator", "researcher", "change-proposer",
                                              "change-writer", "pr-writer"])
        for id in ["design-reviewer", "test-reviewer", "aggregator", "validator"] {
            XCTAssertTrue(roles.first { $0.id == id }!.instructions.contains("VERDICT:"), id)
        }
        XCTAssertEqual(Set(roles.filter { $0.access == .write }.map(\.id)), ["designer", "coder", "validator", "change-writer"])
    }

    func testProjectSettingsDecodeWithoutWorkflowRoleAgents() throws {
        let s = try JSONDecoder().decode(ProjectSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(s.workflowRoleAgents, [:])
    }
}
