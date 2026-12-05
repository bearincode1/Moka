import XCTest
@testable import IDEmApp
import IDEmCore
import IDEmWorkflows

@MainActor
final class WorkflowRoleSettingsTests: XCTestCase {
    private var saved: [[String: FlowStageChoice]] = []

    private func make(_ choices: [String: FlowStageChoice] = [:]) throws -> WorkflowRoleSettingsModel {
        saved = []
        let profiles = [AgentProfile(id: "claude", name: "Claude Code", icon: "sparkles", command: "claude"),
                        AgentProfile(id: "codex", name: "Codex", icon: "terminal", command: "codex")]
        return WorkflowRoleSettingsModel(
            projectName: "Shop", roles: try BuiltInResources.roles(), profiles: profiles, choices: choices,
            advertisedModels: { $0 == "claude" ? ["opus", "sonnet"] : [] },
            save: { [unowned self] in self.saved.append($0) })
    }

    func testRowsShowEveryRoleWithItsAccess() throws {
        let model = try make()
        XCTAssertEqual(model.roles.map(\.id), ["aggregator", "coder", "design-reviewer", "designer", "planner",
                                               "researcher", "reviewer", "spec-writer", "test-reviewer", "validator"])
        let coder = try XCTUnwrap(model.roles.first { $0.id == "coder" })
        let planner = try XCTUnwrap(model.roles.first { $0.id == "planner" })
        XCTAssertEqual(model.label(coder), "Coder · write")
        XCTAssertEqual(model.label(planner), "Planner · read-only")
        XCTAssertEqual(model.profileID("coder"), "", "Default")
        XCTAssertEqual(model.model("coder"), "")
        XCTAssertEqual(model.profileOptions("coder").map(\.id), ["", "claude", "codex"])
        XCTAssertEqual(model.profileOptions("coder").map(\.name), ["Default", "Claude Code", "Codex"])
    }

    func testChoosingAProfileAndModelWritesTheRoleAgents() throws {
        let model = try make()
        model.setProfile("claude", for: "coder")
        XCTAssertEqual(saved.last, ["coder": FlowStageChoice(profileID: "claude")])
        XCTAssertEqual(model.models(for: "coder"), ["opus", "sonnet"])

        model.setModel("  opus ", for: "coder")
        XCTAssertEqual(saved.last, ["coder": FlowStageChoice(profileID: "claude", model: "opus")])
        XCTAssertEqual(model.model("coder"), "opus")

        model.setModel("", for: "coder")
        XCTAssertEqual(saved.last, ["coder": FlowStageChoice(profileID: "claude")], "an empty model is the agent's default")

        model.setModel("opus", for: "coder")
        model.setProfile("codex", for: "coder")
        XCTAssertEqual(saved.last, ["coder": FlowStageChoice(profileID: "codex")], "a model belongs to its profile")
        XCTAssertEqual(model.choices, ["coder": FlowStageChoice(profileID: "codex")])
    }

    func testDefaultRemovesTheKey() throws {
        let model = try make(["coder": FlowStageChoice(profileID: "claude", model: "opus"),
                              "reviewer": FlowStageChoice(profileID: "codex")])
        XCTAssertEqual(model.profileID("coder"), "claude")
        XCTAssertEqual(model.model("coder"), "opus")

        model.setProfile("", for: "coder")
        XCTAssertEqual(saved.last, ["reviewer": FlowStageChoice(profileID: "codex")])
        XCTAssertEqual(model.models(for: "coder"), [])

        let count = saved.count
        model.setModel("opus", for: "coder")
        model.setProfile("codex", for: "reviewer")
        XCTAssertEqual(saved.count, count, "no model without a profile, and nothing saved when nothing changed")
    }

    func testAProfileNotInstalledHereStaysListed() throws {
        let model = try make(["validator": FlowStageChoice(profileID: "gemini")])
        XCTAssertEqual(model.profileOptions("validator").map(\.id), ["", "claude", "codex", "gemini"])
        XCTAssertEqual(model.profileOptions("validator").last?.name, "gemini (not installed)")
        XCTAssertEqual(model.profileOptions("coder").map(\.id), ["", "claude", "codex"])
    }

    func testWorkflowsSectionOnlyWhenThePluginIsEnabled() {
        var settings = AppSettings()
        settings.enabledPlugins.remove(.workflows)
        XCTAssertFalse(SettingsDestination.visible(settings).contains(.workflows))
        settings.enabledPlugins.insert(.workflows)
        XCTAssertTrue(SettingsDestination.visible(settings).contains(.workflows))
        XCTAssertEqual(SettingsDestination.visible(settings).count, SettingsDestination.allCases.count)
    }
}
