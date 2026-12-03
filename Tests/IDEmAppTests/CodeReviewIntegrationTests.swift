import XCTest
import AppKit
@testable import IDEmApp
import IDEmCore
import IDEmCodeReview

@MainActor
final class CodeReviewIntegrationTests: XCTestCase {
    func testPluginDisabledHidesReview() {
        var app = AppSettings()
        var project = ProjectSettings()
        XCTAssertTrue(ProjectWindowController.codeReviewEnabled(settings: app, projectSettings: project))

        project.disabledPlugins = [.codeReview]
        XCTAssertFalse(ProjectWindowController.codeReviewEnabled(settings: app, projectSettings: project))
        project.disabledPlugins = []
        app.enabledPlugins.remove(.codeReview)
        XCTAssertFalse(ProjectWindowController.codeReviewEnabled(settings: app, projectSettings: project))

        let stripe = ToolStripe(top: [.review, .project], bottom: [], edge: .minX)
        XCTAssertFalse(stripe.isToolHidden(.review))
        stripe.setHidden(.review, true)
        XCTAssertTrue(stripe.isToolHidden(.review))
        XCTAssertFalse(stripe.isToolHidden(.project))
        XCTAssertEqual(StatusBar.Tool.review.anchor, .left)
        XCTAssertEqual(StatusBar.Tool.review.shortcutHint, "⌃⌘P")
    }

    func testPluginIsOnByDefaultAndMigratesOldSettings() throws {
        XCTAssertTrue(PluginID.defaultEnabled.contains(.codeReview))
        XCTAssertEqual(PluginID.codeReview.title, "Code Review")
        let old = #"{"enabledPlugins": ["phpIntelligence"], "someFutureKey": 1}"#
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(old.utf8))
        XCTAssertTrue(s.enabledPlugins.contains(.codeReview))
        XCTAssertNil(s.reviewAgentProfileID)
        XCTAssertTrue(s.codeReviewPluginMigrated)
    }

    func testReviewWorktreesAreRecognised() {
        let id = UUID()
        let root = ReviewEngine.defaultWorktreeRoot.appendingPathComponent(id.uuidString, isDirectory: true).path
        XCTAssertTrue(ProjectWindowController.isReviewWorktree(root + "/pr-12-abcdef12/src/a.php", projectID: id))
        XCTAssertFalse(ProjectWindowController.isReviewWorktree(root, projectID: id))
        XCTAssertFalse(ProjectWindowController.isReviewWorktree("/Users/me/project/src/a.php", projectID: id))
    }

    func testBannerIsHiddenUntilAReviewWorktreeIsActive() {
        let id = UUID()
        let root = ReviewEngine.defaultWorktreeRoot.appendingPathComponent(id.uuidString, isDirectory: true).path
        XCTAssertFalse(ProjectWindowController.shouldShowReviewBanner(activeWorktree: nil, enabled: true, projectID: id))
        XCTAssertFalse(ProjectWindowController.shouldShowReviewBanner(activeWorktree: "", enabled: true, projectID: id))
        XCTAssertFalse(ProjectWindowController.shouldShowReviewBanner(activeWorktree: "/Users/me/project", enabled: true, projectID: id))
        XCTAssertFalse(ProjectWindowController.shouldShowReviewBanner(activeWorktree: root + "/pr-1-abcdef12", enabled: false, projectID: id))
        XCTAssertTrue(ProjectWindowController.shouldShowReviewBanner(activeWorktree: root + "/pr-1-abcdef12", enabled: true, projectID: id))
    }

    func testReviewAgentDefaultsToTheDefaultAgentProfile() throws {
        var s = AppSettings()
        XCTAssertNil(s.reviewAgentProfileID)
        s.reviewAgentProfileID = "codex"
        let data = try JSONEncoder().encode(s)
        let again = try JSONDecoder().decode(AppSettings.self, from: data)
        XCTAssertEqual(again.reviewAgentProfileID, "codex")
        XCTAssertTrue(again.effectiveAgentProfiles.contains { $0.id == "codex" })
    }
}
