import XCTest
@testable import MokaCore

final class SettingsTests: XCTestCase {
    /// Flows are gone: a project's Flows agents carry over to the matching workflow roles (plan → planner, code →
    /// coder, review → reviewer), without replacing a role the user already set.
    func testFlowAgentsCarryOverToWorkflowRoles() throws {
        let json = """
        {"flowDefaults": {"plan": {"profileID": "xal", "model": "m1"}, "code": {"profileID": "codex"},
                          "review": {"profileID": "claude", "model": "opus"}},
         "flowMaxRounds": 5,
         "workflowRoleAgents": {"coder": {"profileID": "claude"}}}
        """
        let s = try JSONDecoder().decode(ProjectSettings.self, from: Data(json.utf8))
        XCTAssertEqual(s.workflowRoleAgents["planner"], FlowStageChoice(profileID: "xal", model: "m1"))
        XCTAssertEqual(s.workflowRoleAgents["coder"], FlowStageChoice(profileID: "claude", model: nil), "already set: kept")
        XCTAssertEqual(s.workflowRoleAgents["reviewer"], FlowStageChoice(profileID: "claude", model: "opus"))
        let back = try JSONDecoder().decode(ProjectSettings.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back, s)
        let written = String(decoding: try JSONEncoder().encode(s), as: UTF8.self)
        XCTAssertFalse(written.contains("flowDefaults") || written.contains("flowMaxRounds"), "the old keys are not written back")

        let empty = try JSONDecoder().decode(ProjectSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(empty.workflowRoleAgents, [:])
    }

    /// A plugin that no longer exists (Flows) is skipped: the other plugins keep their state.
    func testUnknownPluginsAreSkippedNotReset() throws {
        let app = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"enabledPlugins": ["flows", "workflows", "agents"]}"#.utf8))
        XCTAssertTrue(app.enabledPlugins.contains(.workflows))
        XCTAssertTrue(app.enabledPlugins.contains(.agents))
        let project = try JSONDecoder().decode(ProjectSettings.self, from: Data(#"{"disabledPlugins": ["flows", "workflows"]}"#.utf8))
        XCTAssertEqual(project.disabledPlugins, [.workflows])
        XCTAssertNil(PluginID(rawValue: "flows"))
    }

    func testReviewerHintSettingsDecodeDefaults() throws {
        let s = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        XCTAssertTrue(s.suggestReviewerModel)
        XCTAssertEqual(s.verifiedAgentProfiles, [])
        var t = AppSettings(); t.suggestReviewerModel = false; t.verifiedAgentProfiles = ["codex"]
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(t))
        XCTAssertFalse(back.suggestReviewerModel)
        XCTAssertEqual(back.verifiedAgentProfiles, ["codex"])
    }

    func testWithVerifiedKeepsProfilesVerifiedElsewhere() {
        var s = AppSettings(); s.verifiedAgentProfiles = ["claude"]
        XCTAssertEqual(s.withVerified(["codex"]).verifiedAgentProfiles, ["claude", "codex"])
    }

    func testReviewLevelDefaultsToBalanced() throws {
        XCTAssertEqual(ProjectSettings().reviewLevel, .balanced)
        let old = try JSONDecoder().decode(ProjectSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(old.reviewLevel, .balanced)
        var s = ProjectSettings(); s.reviewLevel = .thorough
        let back = try JSONDecoder().decode(ProjectSettings.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back.reviewLevel, .thorough)
        let unknown = try JSONDecoder().decode(ProjectSettings.self, from: Data(#"{"reviewLevel":"nitpicky"}"#.utf8))
        XCTAssertEqual(unknown.reviewLevel, .balanced)
        XCTAssertEqual(ReviewLevel.allCases.map(\.title), ["Essential", "Balanced", "Thorough"])
    }

    func testProjectInstructionsOffSurvivesSaving() throws {
        var s = ProjectSettings(); s.projectInstructions = false
        let back = try JSONDecoder().decode(ProjectSettings.self, from: JSONEncoder().encode(s))
        XCTAssertFalse(back.projectInstructions)
    }

    func testGitBlamePluginEnabledByDefault() {
        XCTAssertTrue(AppSettings().isEnabled(.gitBlame))
        XCTAssertFalse(AppSettings().blameAnnotations)
        XCTAssertEqual(PluginID.gitBlame.title, "Git Blame")
    }

    /// A settings file saved before Git Blame existed gets the new default-on plugin once.
    func testOldSettingsFileGetsGitBlameEnabled() throws {
        let json = #"{"enabledPlugins":["gitIntegration","agents"]}"#
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
        XCTAssertTrue(s.isEnabled(.gitBlame))
        XCTAssertTrue(s.isEnabled(.agents))
    }

    func testDisabledGitBlameStaysDisabledAfterRoundTrip() throws {
        var s = AppSettings()
        s.enabledPlugins.remove(.gitBlame)
        s.blameAnnotations = true
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        XCTAssertFalse(back.isEnabled(.gitBlame))
        XCTAssertTrue(back.blameAnnotations)
    }
}
