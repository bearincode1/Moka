import XCTest
import AppKit
@testable import IDEmApp
import IDEmAgents
import IDEmCore

@MainActor
final class ProjectWindowTests: XCTestCase {
    /// Opening a project must survive the window setup. The review banner and the inline review cards both run there,
    /// and both used to read the active worktree before it existed.
    func testOpeningAProjectBuildsTheWindow() {
        let root = NSTemporaryDirectory() + "idem-window-" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        let record = ProjectRecord(name: "scratch", rootPath: root)
        defer {
            try? FileManager.default.removeItem(atPath: root)
            let state = AppEnvironment.shared.store.baseURL
                .appendingPathComponent("projects/\(record.id.uuidString).json")
            try? FileManager.default.removeItem(at: state)
        }
        let controller = ProjectWindowController(project: record)
        XCTAssertNotNil(controller.window)
        controller.close()
    }

    /// The conversation pane, the session review and the task board are created on demand and the review banner is
    /// shown on demand, so they must take the island radius like the fixed islands and the details sidebar do.
    func testOnDemandPanelsGetTheIslandRadius() throws {
        let root = NSTemporaryDirectory() + "idem-window-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        let record = ProjectRecord(name: "scratch", rootPath: root)
        let registry = ThemeRegistry.shared
        let savedThemes = registry.userThemes
        defer {
            registry.userThemes = savedThemes
            try? FileManager.default.removeItem(atPath: root)
            let projects = AppEnvironment.shared.store.baseURL.appendingPathComponent("projects")
            for suffix in [".json", "-agents", "-tasks"] {
                try? FileManager.default.removeItem(at: projects.appendingPathComponent(record.id.uuidString + suffix))
            }
        }
        let controller = ProjectWindowController(project: record)
        defer { controller.close() }

        // Islands on: shadow the active theme of this window's appearance with one that has rounded surfaces.
        let dark = try XCTUnwrap(controller.window).effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        var style = ThemeStyle()
        style.islands = true
        style.cornerRadius = 8
        registry.userThemes = [Theme(id: registry.resolvedTheme(dark: dark).id, name: "Islands", isDark: dark, style: style)]
        let resolved = registry.resolvedStyle(dark: dark, settings: AppEnvironment.shared.settings)
        try XCTSkipUnless(resolved.islands, "islands are switched off in Settings")
        let radius = CGFloat(resolved.cornerRadius)
        XCTAssertEqual(controller.leftDock.cornerRadius, 0)
        XCTAssertFalse(controller.leftDock.isOpaque)
        XCTAssertFalse(controller.leftStripe.isOpaque)
        XCTAssertEqual(controller.rightDock.cornerRadius, radius)

        // The banner above the editor is a surface of its own: rounded, and one gap above the editor while it shows.
        XCTAssertEqual(controller.reviewBanner.cornerRadius, radius)
        XCTAssertFalse(controller.reviewBanner.bottomBorder)
        XCTAssertEqual(controller.reviewBannerGap.constant, 0, "no gap while the banner is hidden")
        controller.reviewBanner.isHidden = false
        controller.applyIslands()
        XCTAssertEqual(controller.reviewBannerGap.constant, CGFloat(resolved.gap))
        controller.reviewBanner.isHidden = true
        controller.applyIslands()

        // The task board takes the place of the whole split and is styled as it is created.
        try XCTSkipUnless(controller.taskManagerEnabled, "the task manager plugin is switched off in Settings")
        controller.showTool(.taskManager)
        XCTAssertEqual(try XCTUnwrap(controller.taskManagerController?.panel).cornerRadius, radius)

        // The conversation pane is styled as the panel is created, not only on the next theme change.
        try XCTSkipUnless(controller.agentsEnabled, "the agents plugin is switched off in Settings")
        let panel = try XCTUnwrap(controller.makeAgentsPanel())
        let pane = try XCTUnwrap(panel.detailPane as? ThemedView)
        XCTAssertEqual(pane.cornerRadius, radius)

        // The review opens beside the conversation and is created on demand too.
        let manager = try XCTUnwrap(controller.agentManager)
        let review = ReviewChangesView(manager: manager, sessionID: UUID(), settings: controller.settings)
        controller.agentReview = review
        controller.applyIslands()
        XCTAssertEqual(review.cornerRadius, radius)
    }

    private func backdropCount(_ c: ProjectWindowController) -> Int {
        (c.window?.contentView?.subviews ?? []).filter { $0 is PaintedBackdropView }.count
    }

    /// Roast extras are built-in only and need islands: islands off, or a user theme shadowing the id, gets no backdrop.
    func testRoastBackdropNeedsIslandsAndBuiltInSource() throws {
        let root = NSTemporaryDirectory() + "idem-window-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        let record = ProjectRecord(name: "scratch", rootPath: root)
        let registry = ThemeRegistry.shared
        let savedUser = registry.userThemes
        let env = AppEnvironment.shared
        let savedSettings = env.settings
        // `update` also writes settings.json; put the original bytes back so the test leaves no trace on disk.
        let settingsFile = env.store.baseURL.appendingPathComponent("settings.json")
        let savedFile = try? Data(contentsOf: settingsFile)
        defer {
            env.update { $0 = savedSettings }
            if let savedFile { try? savedFile.write(to: settingsFile) }
            registry.userThemes = savedUser
            registry.apply(settings: env.settings)
            try? FileManager.default.removeItem(atPath: root)
            let projects = env.store.baseURL.appendingPathComponent("projects")
            for suffix in [".json", "-agents", "-tasks"] {
                try? FileManager.default.removeItem(at: projects.appendingPathComponent(record.id.uuidString + suffix))
            }
        }
        let controller = ProjectWindowController(project: record)
        defer { controller.close() }
        let window = try XCTUnwrap(controller.window)
        window.appearance = NSAppearance(named: .darkAqua)
        // Select Dark Roast with no appearance overrides (restored in the defer above).
        env.update {
            $0.darkThemeID = BuiltInThemes.darkRoastID
            $0.islandsOverride = nil; $0.materialOverride = nil
        }

        controller.applyIslands()
        XCTAssertEqual(backdropCount(controller), 1, "built-in Dark Roast with islands paints the backdrop")

        // The Settings overrides win: islands off, or a material, means no painted backdrop.
        env.update { $0.islandsOverride = false }
        controller.applyIslands()
        XCTAssertEqual(backdropCount(controller), 0, "islands off removes the backdrop")
        env.update { $0.islandsOverride = nil; $0.materialOverride = "sidebar" }
        controller.applyIslands()
        XCTAssertEqual(backdropCount(controller), 0, "a material removes the backdrop")
        env.update { $0.materialOverride = nil }
        controller.applyIslands()
        XCTAssertEqual(backdropCount(controller), 1)

        // A user theme shadowing the built-in id has no source, so it gets no backdrop.
        var style = ThemeStyle(); style.islands = true
        registry.userThemes = [Theme(id: BuiltInThemes.darkRoastID, name: "Mine", isDark: true, style: style)]
        controller.applyIslands()
        XCTAssertEqual(backdropCount(controller), 0, "a user theme with the roast id is not a roast")
    }
}
