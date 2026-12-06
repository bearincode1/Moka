import XCTest
@testable import IDEmCore

final class SettingsTests: XCTestCase {
    func testFlowSettingsDecodeWithDefaults() throws {
        let empty = try JSONDecoder().decode(ProjectSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(empty.flowDefaults, [:])
        XCTAssertEqual(empty.flowMaxRounds, 3)

        var s = ProjectSettings()
        s.flowDefaults["code"] = FlowStageChoice(profileID: "xal", model: "m")
        s.flowMaxRounds = 5
        let back = try JSONDecoder().decode(ProjectSettings.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back, s)
        XCTAssertEqual(back.flowDefaults["code"], FlowStageChoice(profileID: "xal", model: "m"))

        XCTAssertEqual(PluginID.flows.title, "Flows")
        XCTAssertFalse(PluginID.defaultEnabled.contains(.flows))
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
}
