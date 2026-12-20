import XCTest
import AppKit
@testable import MokaApp
import MokaAgents
import MokaCore

@MainActor
final class ProjectWindowTests: XCTestCase {
    func testEditorSplitCanChangeDirectionWithoutReplacingTheClone() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("moka-split-\(UUID())")
        let root = temp.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let file = root.appendingPathComponent("sample.txt")
        try "sample".write(to: file, atomically: true, encoding: .utf8)

        let environment = AppEnvironment(store: ProjectStore(baseURL: temp.appendingPathComponent("app-data")))
        let controller = ProjectWindowController(project: ProjectRecord(name: "Split", rootPath: root.path),
                                                 environment: environment)
        defer { controller.close() }
        await controller.bootstrapTask?.value
        controller.openFile(file.path)
        let document = try XCTUnwrap(controller.current?.activeDocument)

        controller.openInSplitDown(nil)
        XCTAssertFalse(controller.editorSplit.isVertical)
        XCTAssertFalse(controller.editorArea2.isHidden)
        let clone = try XCTUnwrap(document.clone)
        XCTAssertTrue(controller.focusedEditor === clone)

        controller.openInOtherSplit(nil)
        XCTAssertTrue(controller.editorSplit.isVertical)
        XCTAssertTrue(document.clone === clone)

        controller.splitDown(nil)
        XCTAssertFalse(controller.editorSplit.isVertical)
        XCTAssertEqual(controller.current.pane[document.path], 1)
        XCTAssertNil(document.clone)

        controller.unsplit(nil)
        XCTAssertTrue(controller.editorArea2.isHidden)
        XCTAssertEqual(controller.current.pane[document.path], 0)
    }

    func testWindowBecomingKeySchedulesGitRefresh() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("moka-window-\(UUID())")
        let root = temp.appendingPathComponent("repository")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        _ = try await Shell.output("git", ["init", "-b", "main"], cwd: root.path)
        let environment = AppEnvironment(store: ProjectStore(baseURL: temp.appendingPathComponent("app-data")))
        let controller = ProjectWindowController(project: ProjectRecord(name: "Repository", rootPath: root.path),
                                                 environment: environment)
        defer { controller.close() }
        for _ in 0..<200 where controller.current == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(controller.current)
        XCTAssertNotNil(controller.repository)
        let before = controller.gitRefreshCount
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: try XCTUnwrap(controller.window))
        XCTAssertEqual(controller.gitRefreshCount, before + 1)
    }

    /// A window's toolbar is its own. AppKit keeps toolbars that share an identifier in step, so New Session, added
    /// when a window finds its repository, also appeared in every other project window (closed ones included).
    func testNewSessionButtonStaysInItsOwnWindow() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("moka-window-\(UUID())")
        let plain = temp.appendingPathComponent("plain")
        let root = temp.appendingPathComponent("repository")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        _ = try await Shell.output("git", ["init", "-b", "main"], cwd: root.path)
        func open(_ name: String, _ path: URL) -> ProjectWindowController {
            let store = ProjectStore(baseURL: temp.appendingPathComponent("app-data-\(name)"))
            return ProjectWindowController(project: ProjectRecord(name: name, rootPath: path.path),
                                           environment: AppEnvironment(store: store))
        }
        func items(_ c: ProjectWindowController) -> [NSToolbarItem.Identifier] {
            c.topBar.identifiers   // Folio II top bar
        }
        let other = open("Plain", plain)
        defer { other.close() }
        await other.bootstrapTask?.value
        XCTAssertFalse(items(other).contains(ProjectWindowController.newSessionItemID))

        let controller = open("Repository", root)
        defer { controller.close() }
        await controller.bootstrapTask?.value
        XCTAssertTrue(items(controller).contains(ProjectWindowController.newSessionItemID))
        XCTAssertFalse(items(other).contains(ProjectWindowController.newSessionItemID))
    }

    /// Opening a project must survive the window setup. The review banner and the inline review cards both run there,
    /// and both used to read the active worktree before it existed.
    func testOpeningAProjectBuildsTheWindow() {
        let root = NSTemporaryDirectory() + "moka-window-" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        let record = ProjectRecord(name: "scratch", rootPath: root)
        let base = URL(fileURLWithPath: root + "-app-data")
        defer {
            try? FileManager.default.removeItem(atPath: root)
            try? FileManager.default.removeItem(at: base)
        }
        let controller = ProjectWindowController(project: record, environment: AppEnvironment(store: ProjectStore(baseURL: base)))
        XCTAssertNotNil(controller.window)
        controller.close()
    }

    func testStructureCollapsesToOneRowBelowProjectFiles() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let record = ProjectRecord(name: "scratch", rootPath: root.path)
        let base = URL(fileURLWithPath: root.path + "-app-data")
        let controller = ProjectWindowController(project: record, environment: AppEnvironment(store: ProjectStore(baseURL: base)))
        defer {
            controller.close()
            UserDefaults.standard.removeObject(forKey: controller.leftToolKey)
            try? FileManager.default.removeItem(at: base)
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
        let root = NSTemporaryDirectory() + "moka-window-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        let record = ProjectRecord(name: "scratch", rootPath: root)
        let base = URL(fileURLWithPath: root + "-app-data")
        let registry = ThemeRegistry.shared
        let savedThemes = registry.userThemes
        defer {
            registry.userThemes = savedThemes
            try? FileManager.default.removeItem(atPath: root)
            try? FileManager.default.removeItem(at: base)
        }
        let controller = ProjectWindowController(project: record, environment: AppEnvironment(store: ProjectStore(baseURL: base)))
        defer { controller.close() }

        // Islands on: shadow the active theme of this window's appearance with one that has rounded surfaces.
        let dark = try XCTUnwrap(controller.window).effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        var style = ThemeStyle()
        style.islands = true
        style.cornerRadius = 8
        registry.userThemes = [Theme(id: registry.resolvedTheme(dark: dark).id, name: "Islands", isDark: dark, style: style)]
        let resolved = registry.resolvedStyle(dark: dark, settings: controller.settings)
        try XCTSkipUnless(resolved.islands, "islands are switched off in Settings")
        let radius = CGFloat(resolved.cornerRadius)
        // Folio II: the navigation panel and the main surface are islands; panels inside the main surface are square.
        XCTAssertEqual(controller.leftDock.cornerRadius, radius)
        XCTAssertEqual(controller.mainSurface.cornerRadius, radius)
        XCTAssertFalse(controller.leftDock.isOpaque)
        XCTAssertFalse(controller.leftStripe.isOpaque)
        XCTAssertEqual(controller.rightDock.cornerRadius, radius)

        // The banner above the editor sits inside the main surface: square, and one gap above the editor while it shows.
        XCTAssertEqual(controller.reviewBanner.cornerRadius, 0)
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
        XCTAssertEqual(try XCTUnwrap(controller.taskManagerController?.panel).cornerRadius, radius, "an island of its own over the backdrop")

        // The Agents list sits in the left dock; the conversation stands in for the editor and takes the radius too.
        try XCTSkipUnless(controller.agentsEnabled, "the agents plugin is switched off in Settings")
        controller.showTool(.agents)
        let panel = try XCTUnwrap(controller.agentsPanel)
        XCTAssertTrue(panel.listPane.isDescendant(of: controller.leftDock))
        XCTAssertEqual((panel.detailPane as? ThemedView)?.cornerRadius, 0, "inside the main surface")

        // The review opens in place of the editor and is created on demand.
        let manager = try XCTUnwrap(controller.agentManager)
        let review = ReviewChangesView(manager: manager, sessionID: UUID(), settings: controller.settings)
        controller.agentReview = review
        controller.applyIslands()
        XCTAssertEqual(review.cornerRadius, 0, "inside the main surface")
    }

    /// The Folio presentation needs islands, and applies to user themes too (pure decision).
    func testRoastGating() {
        var on = ThemeStyle(); on.islands = true
        var off = ThemeStyle(); off.islands = false
        XCTAssertNotNil(ProjectWindowController.roastForWindow(theme: BuiltInThemes.darkRoast, style: on))
        XCTAssertNotNil(ProjectWindowController.roastForWindow(theme: BuiltInThemes.lightRoast, style: on))
        XCTAssertNil(ProjectWindowController.roastForWindow(theme: BuiltInThemes.darkRoast, style: off))
        let user = Theme(id: BuiltInThemes.darkRoastID, name: "Mine", isDark: true, style: on)
        XCTAssertNil(user.source)
        XCTAssertNotNil(ProjectWindowController.roastForWindow(theme: user, style: on))
    }
}
