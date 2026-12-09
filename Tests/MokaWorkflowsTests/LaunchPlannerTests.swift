import XCTest
import MokaCore
@testable import MokaWorkflows

final class LaunchPlannerTests: XCTestCase {
    func testPlanResolvesEveryRoleAndRequiresInputs() {
        let r = try! builtInRecipe("investigate")
        var p = LaunchPlanner.plan(recipe: r, inputs: [:], role: builtInRole, projectSettings: [:], defaultProfile: "claude",
                                   profileExists: { _ in true }, profileName: { $0 })
        XCTAssertFalse(p.canStart); XCTAssertEqual(p.issues.first?.message, "Input “brief” is required")
        p = LaunchPlanner.plan(recipe: r, inputs: ["brief": "why slow"], role: builtInRole, projectSettings: ["researcher": FlowStageChoice(profileID: "codex", model: "m")],
                               defaultProfile: "claude", profileExists: { _ in true }, profileName: { $0 })
        XCTAssertTrue(p.canStart); XCTAssertEqual(p.agents["researcher"], ResolvedAgent(profileID: "codex", model: "m", warning: nil))
    }

    func testBlankInputIsMissingAndADefaultCountsAsProvided() {
        var r = recipe(step("a", prompt: "{{task}} {{mode}}"))
        r.inputs = ["task": WorkflowInput(kind: .prompt, required: true),
                    "mode": WorkflowInput(kind: .string, required: true, defaultValue: "fast")]
        let blank = plan(r, inputs: ["task": "  \n"])
        XCTAssertEqual(blank.issues, [ValidationIssue(nodeID: nil, message: "Input “task” is required")])
        XCTAssertFalse(blank.canStart)
        XCTAssertTrue(plan(r, inputs: ["task": "T"]).canStart)
    }

    func testStepOverrideIsKeyedByStep() {
        var b = StepNode(id: "b", role: "coder", prompt: "x", profile: "codex", model: "gpt")
        b.title = "B"
        let r = recipe(step("a"), .step(b), .review(ReviewNode(id: "rv", role: "reviewer")))
        let p = plan(r, projectSettings: ["coder": FlowStageChoice(profileID: "claude", model: "opus")])
        XCTAssertEqual(p.agents, [
            "coder": ResolvedAgent(profileID: "claude", model: "opus", warning: nil),
            "step:b": ResolvedAgent(profileID: "codex", model: "gpt", warning: nil),
            "reviewer": ResolvedAgent(profileID: "claude", model: nil, warning: nil),
        ])
    }

    func testWarningsSurfaceMissingProfiles() {
        let r = recipe(step("a", role: "researcher"), .step(StepNode(id: "b", role: "coder", prompt: "x", profile: "gemini")))
        let p = plan(r, projectSettings: ["researcher": FlowStageChoice(profileID: "codex", model: "m")],
                     profileExists: { $0 == "claude" })
        XCTAssertEqual(p.warnings, ["researcher: profile `codex` not installed, using Claude Code",
                                    "coder: profile `gemini` not installed, using Claude Code"])
        XCTAssertEqual(p.agents["researcher"], ResolvedAgent(profileID: "claude", model: nil,
                                                             warning: "researcher: profile `codex` not installed, using Claude Code"))
        XCTAssertTrue(p.canStart, "warnings do not block a launch")
    }

    /// A project that set a role to Xal (no longer an agent) launches with the default agent, like any role naming
    /// an agent that is not installed.
    func testRoleNamingXalFallsThrough() {
        let installed = Set(AgentProfile.builtIns.map(\.id))
        let p = plan(recipe(step("a", role: "coder")), projectSettings: ["coder": FlowStageChoice(profileID: "xal", model: "m1")],
                     profileExists: installed.contains)
        XCTAssertEqual(p.agents["coder"], ResolvedAgent(profileID: "claude", model: nil,
                                                        warning: "coder: profile `xal` not installed, using Claude Code"))
        XCTAssertTrue(p.canStart)
    }

    func testValidatorErrorsBlockStart() {
        let p = plan(recipe(step("a", role: "nobody")))
        XCTAssertEqual(p.issues.map(\.message), ["Step \"a\" uses unknown role \"nobody\"."])
        XCTAssertFalse(p.canStart)
        XCTAssertNil(p.agents["nobody"])
    }

    // MARK: Helpers

    private func plan(_ r: WorkflowRecipe, inputs: [String: String] = [:], projectSettings: [String: FlowStageChoice] = [:],
                      profileExists: @escaping (String) -> Bool = { _ in true }) -> LaunchPlan {
        LaunchPlanner.plan(recipe: r, inputs: inputs, role: builtInRole, projectSettings: projectSettings,
                           defaultProfile: "claude", profileExists: profileExists,
                           profileName: { $0 == "claude" ? "Claude Code" : $0 })
    }
}
