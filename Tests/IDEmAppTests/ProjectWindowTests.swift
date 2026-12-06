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

    func testStructureCollapsesToOneRowBelowProjectFiles() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let record = ProjectRecord(name: "scratch", rootPath: root.path)
        let controller = ProjectWindowController(project: record)
        defer {
            controller.close()
            UserDefaults.standard.removeObject(forKey: controller.leftToolKey)
            let projects = AppEnvironment.shared.store.baseURL.appendingPathComponent("projects")
            for suffix in [".json", "-agents", "-tasks"] {
                try? FileManager.default.removeItem(at: projects.appendingPathComponent(record.id.uuidString + suffix))
            }
            try? FileManager.default.removeItem(at: root)
        }
        let tree = controller.fileTree
        for _ in 0..<200 {
            if controller.leftTool == .project { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(controller.leftTool, .project)
        let button = try XCTUnwrap(tree.subviews.compactMap { $0 as? NSButton }.first { $0.title == "Structure" })
        let list = try XCTUnwrap(tree.subviews.compactMap { $0 as? NSScrollView }.first)
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertFalse(tree.structureExpanded)
        XCTAssertEqual(button.frame.minY, tree.bounds.minY, accuracy: 1)
        let collapsedListHeight = list.frame.height
        XCTAssertGreaterThan(collapsedListHeight, 0)

        button.performClick(nil)
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(tree.structureExpanded)
        XCTAssertEqual(controller.leftTool, .project)
        XCTAssertGreaterThan(tree.structurePanel.frame.height, 0)
        XCTAssertEqual(tree.structurePanel.frame.maxY, button.frame.minY, accuracy: 1)
        XCTAssertGreaterThan(list.frame.height, 0)
        XCTAssertLessThan(list.frame.height, collapsedListHeight)

        controller.showTool(.git)
        XCTAssertNil(tree.structurePanel.window)
        controller.showStructureTool(nil)
        XCTAssertEqual(controller.leftTool, .project)
        XCTAssertTrue(tree.structureExpanded)
        controller.showStructureTool(nil)
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertFalse(tree.structureExpanded)
        XCTAssertEqual(list.frame.height, collapsedListHeight, accuracy: 1)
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

    /// Roast extras are built-in only and need islands (pure decision, no settings or registry involved).
    func testRoastGating() {
        var on = ThemeStyle(); on.islands = true
        var off = ThemeStyle(); off.islands = false
        XCTAssertNotNil(ProjectWindowController.roastForWindow(theme: BuiltInThemes.darkRoast, style: on))
        XCTAssertNotNil(ProjectWindowController.roastForWindow(theme: BuiltInThemes.lightRoast, style: on))
        XCTAssertNil(ProjectWindowController.roastForWindow(theme: BuiltInThemes.darkRoast, style: off))
        let user = Theme(id: BuiltInThemes.darkRoastID, name: "Mine", isDark: true, style: on)
        XCTAssertNil(user.source)
        XCTAssertNil(ProjectWindowController.roastForWindow(theme: user, style: on))
    }
}
