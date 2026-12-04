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

    func testInlineCardButtonsSendTheirStatus() {
        let finding = ReviewFinding(id: "f1", file: "src/a.php", line: 3, title: "T", comment: "C", rationale: "",
                                    nextAction: "", severity: .high, category: .security, anchored: true)
        var received: FindingStatus?
        let card = ReviewCards.inline(finding: finding, file: nil, stale: true, width: 420,
                                      onStatus: { received = $0 }, onEdit: {})
        func buttons(_ view: NSView) -> [NSButton] {
            (view as? NSButton).map { [$0] } ?? [] + view.subviews.flatMap { buttons($0) }
        }
        let all = buttons(card).filter { !($0 is ToolbarIconButton) }
        XCTAssertEqual(all.map(\.title), ["Accept", "Edit…", "Dismiss"])
        XCTAssertTrue(all.allSatisfy(\.isEnabled), "a stale review must not disable the decisions")
        all[0].performClick(nil)
        XCTAssertEqual(received, .accepted)
        all[2].performClick(nil)
        XCTAssertEqual(received, .rejected)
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

    func testDefaultReviewModelSurvivesEncodingAndIsOptional() throws {
        var s = AppSettings()
        XCTAssertNil(s.reviewModel)
        XCTAssertEqual(s.reviewAgentProfile?.id, s.defaultAgentProfileID)
        s.reviewModel = "model-a"
        let again = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(again.reviewModel, "model-a")
        let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"enabledPlugins": ["phpIntelligence"]}"#.utf8))
        XCTAssertNil(old.reviewModel)
    }
}
