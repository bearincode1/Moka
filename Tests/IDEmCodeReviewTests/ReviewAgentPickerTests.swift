import XCTest
import IDEmCore
@testable import IDEmCodeReview

@MainActor
final class ReviewAgentPickerTests: XCTestCase {
    private let profiles = [
        AgentProfile(id: "claude", name: "Claude", icon: "c", command: "claude"),
        AgentProfile(id: "copilot", name: "GitHub Copilot", icon: "g", command: "copilot"),
        AgentProfile(id: "codex", name: "Codex", icon: "x", command: "codex"),
    ]

    func testTheConfiguredReviewerIsPreselectedWhenInstalled() {
        let i = CodeReviewPanel.preselectedReviewAgent(profiles: profiles, preferredID: "copilot") { _ in true }
        XCTAssertEqual(i, 1)
    }

    func testAMissingReviewerFallsBackToTheFirstInstalledAgent() {
        let i = CodeReviewPanel.preselectedReviewAgent(profiles: profiles, preferredID: "copilot") { $0.id == "codex" }
        XCTAssertEqual(i, 2)
    }

    func testWithNothingInstalledTheConfiguredReviewerStaysSelected() {
        let i = CodeReviewPanel.preselectedReviewAgent(profiles: profiles, preferredID: "copilot") { _ in false }
        XCTAssertEqual(i, 1)
        XCTAssertEqual(CodeReviewPanel.preselectedReviewAgent(profiles: profiles, preferredID: nil) { _ in false }, 0)
    }

    func testTheMessageNamesTheChosenAgent() {
        let m = CodeReviewPanel.reviewMessage(agent: "Codex", source: "agent/fix", target: "main")
        XCTAssertTrue(m.hasPrefix("Codex reviews agent/fix → main read-only"))
    }
}
