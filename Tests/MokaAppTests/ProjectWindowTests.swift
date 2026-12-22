import XCTest
import AppKit
@testable import MokaApp
import MokaAgents
import MokaCore

@MainActor
final class ProjectWindowTests: XCTestCase {
    /// A window on a new project folder with `names` as files, the first of them open.
    private func window(_ names: [String], body: (ProjectWindowController, [String]) async throws -> Void) async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("moka-split-\(UUID())")
        let root = temp.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let files = try names.map { name -> String in
            let url = root.appendingPathComponent(name)
            try "one\ntwo\nthree\n".write(to: url, atomically: true, encoding: .utf8)
            return canonicalPath(url.path)
        }
        let environment = AppEnvironment(store: ProjectStore(baseURL: temp.appendingPathComponent("app-data")))
        let controller = ProjectWindowController(project: ProjectRecord(name: "Split", rootPath: root.path), environment: environment)
        defer { controller.close() }
        await controller.bootstrapTask?.value
        controller.window?.setContentSize(NSSize(width: 1400, height: 900))
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        files.forEach { controller.openFile($0) }
        try await body(controller, files)
    }

    private func frame(ofPane pane: Int, in c: ProjectWindowController) -> NSRect {
        c.editorSplit.layoutSubtreeIfNeeded()
        let area = c.editorArea(forPane: pane)
        return area.convert(area.bounds, to: c.editorSplit)
    }

    func testSplitsNestOnTheSideAskedFor() async throws {
        try await window(["a.txt"]) { c, files in
            let document = try XCTUnwrap(c.current.activeDocument)
            c.openInOtherSplit(nil)
            let right = c.current.panes.focused
            XCTAssertTrue(c.focusedEditor === document.clones[right])
            XCTAssertGreaterThan(frame(ofPane: right, in: c).minX, frame(ofPane: 0, in: c).maxX - 1)

            c.openInSplitDown(nil)
            let below = c.current.panes.focused
            XCTAssertEqual(c.current.panes.tree.panes, [0, right, below])
            let up = frame(ofPane: right, in: c), down = frame(ofPane: below, in: c), left = frame(ofPane: 0, in: c)
            XCTAssertGreaterThan(down.minY, up.maxY - 1, "below the pane it was split from")
            XCTAssertEqual(down.minX, up.minX, accuracy: 1)
            XCTAssertEqual(left.height, c.editorSplit.bounds.height, accuracy: 1, "the other column keeps its height")
            XCTAssertEqual(document.allEditors.count, 3)
            XCTAssertEqual(Set(document.allEditors.map(\.text)), ["one\ntwo\nthree\n"])

            c.rotateSplit(nil)
            XCTAssertGreaterThan(frame(ofPane: below, in: c).minX, frame(ofPane: right, in: c).maxX - 1)

            c.unsplit(nil)
            XCTAssertFalse(c.current.panes.tree.isSplit)
            XCTAssertEqual(document.allEditors.count, 1)
            XCTAssertTrue(c.focusedEditor === document.editor)
            XCTAssertTrue(document.editor.isDescendant(of: c.editorSplit))
            XCTAssertEqual(c.editorAreas.count, 1)
        }
    }

    func testMovingATabToASplitLeavesNoEmptyPane() async throws {
        try await window(["a.txt", "b.txt"]) { c, files in
            c.splitRight(nil)
            let right = c.current.panes.focused
            XCTAssertEqual(c.current.panes.tabs(in: 0), [files[0]])
            XCTAssertEqual(c.current.panes.tabs(in: right), [files[1]])

            c.editorArea(forPane: 0).onClose?(0)
            XCTAssertEqual(c.current.panes.tree.panes, [right], "the first pane closes when its last file does")
            XCTAssertEqual(frame(ofPane: right, in: c).width, c.editorSplit.bounds.width, accuracy: 1)
            XCTAssertEqual(c.current.activeDocument?.path, files[1])
            XCTAssertTrue(c.current.activeDocument!.editor.isDescendant(of: c.editorArea(forPane: right)))
        }
    }

    func testClosingAFileInOnePaneKeepsItInTheOther() async throws {
        try await window(["a.txt", "b.txt"]) { c, files in
            c.openInOtherSplit(nil)   // b in both panes
            let right = c.current.panes.focused
            let b = try XCTUnwrap(c.current.activeDocument)
            c.focusedEditor?.selectedRange = NSRange(location: 5, length: 0)
            c.editorArea(forPane: 0).onCloseOthers?(0)   // keeps a on the left
            XCTAssertEqual(c.current.panes.tabs(in: 0), [files[0]])
            XCTAssertEqual(c.current.documents.count, 2, "b is still open on the right")
            XCTAssertTrue(c.editorArea(forPane: right).tabViewsForTesting.map(\.path) == [files[1]])
            XCTAssertTrue(b.view(inPane: right) === b.editor, "its own editor takes the other view's place")
            XCTAssertEqual(b.editor.selectedRange.location, 5, "at the same caret")
            XCTAssertTrue(b.editor.isDescendant(of: c.editorArea(forPane: right)))
        }
    }

    func testTabStepsStayInThePaneAndOnlyItsStripIsLit() async throws {
        try await window(["a.txt", "b.txt", "c.txt"]) { c, files in
            c.splitRight(nil)   // c on the right
            let right = c.current.panes.focused
            XCTAssertTrue(c.editorArea(forPane: right).isPaneFocused)
            XCTAssertFalse(c.editorArea(forPane: 0).isPaneFocused)
            c.nextTab(nil)
            XCTAssertEqual(c.current.panes.focused, right)
            c.focusOtherSplit(nil)
            XCTAssertEqual(c.current.panes.focused, 0)
            XCTAssertTrue(c.editorArea(forPane: 0).isPaneFocused)
            let first = c.current.activeDocument?.path
            c.nextTab(nil)
            XCTAssertNotEqual(c.current.activeDocument?.path, first)
            c.nextTab(nil)
            XCTAssertEqual(c.current.activeDocument?.path, first, "round its own two tabs")
        }
    }

    func testDroppedTabsMoveReorderAndSplit() async throws {
        try await window(["a.txt", "b.txt", "c.txt"]) { c, files in
            @MainActor func drop(_ file: String, from: Int, on pane: Int, _ target: EditorDropTarget) -> Bool {
                c.editorArea(forPane: pane).onDropTab?(DraggedTab(path: file, pane: from, window: 0), target) ?? false
            }
            XCTAssertTrue(drop(files[2], from: 0, on: 0, .strip(0)))
            XCTAssertEqual(c.current.panes.tabs(in: 0), [files[2], files[0], files[1]])
            XCTAssertFalse(drop(files[2], from: 0, on: 0, .center), "it is there already")
            XCTAssertTrue(drop(files[2], from: 0, on: 0, .edge(.left)))
            let left = c.current.panes.focused
            XCTAssertEqual(c.current.panes.tree.panes, [left, 0])
            XCTAssertEqual(c.current.panes.tabs(in: 0), [files[0], files[1]])
            XCTAssertTrue(drop(files[2], from: left, on: 0, .center))
            XCTAssertFalse(c.current.panes.tree.isSplit)
        }
    }

    func testDropTargets() {
        let size = NSSize(width: 400, height: 200)
        for (p, target) in [(NSPoint(x: 200, y: 100), EditorDropTarget.center), (NSPoint(x: 10, y: 100), .edge(.left)),
                            (NSPoint(x: 390, y: 100), .edge(.right)), (NSPoint(x: 200, y: 5), .edge(.top)),
                            (NSPoint(x: 200, y: 195), .edge(.bottom))] {
            XCTAssertEqual(EditorDropTarget.inContent(p, size: size), target, "\(p)")
        }
    }

    func testTheSplitComesBackWithTheProject() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("moka-split-\(UUID())")
        let root = temp.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let files = try ["a.txt", "b.txt"].map { name -> String in
            try name.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
            return canonicalPath(root.appendingPathComponent(name).path)
        }
        let environment = AppEnvironment(store: ProjectStore(baseURL: temp.appendingPathComponent("app-data")))
        let project = ProjectRecord(name: "Split", rootPath: root.path)
        let first = ProjectWindowController(project: project, environment: environment)
        await first.bootstrapTask?.value
        files.forEach { first.openFile($0) }
        first.splitDown(nil)
        first.current.panes.setFraction(0.3, at: [])
        let panes = first.current.panes
        first.saveState()
        first.close()

        let second = ProjectWindowController(project: project, environment: environment)
        defer { second.close() }
        await second.bootstrapTask?.value
        XCTAssertEqual(second.current.panes, panes)
        XCTAssertEqual(second.current.activeDocument?.path, files[1])
        XCTAssertEqual(second.editorArea(forPane: panes.focused).tabViewsForTesting.map(\.path), [files[1]])
    }

    func testSwitchingTabsKeepsTheTabViews() async throws {
        try await window(["a.txt", "b.txt"]) { c, _ in
            let before = c.editorArea.tabViewsForTesting
            c.nextTab(nil)
            XCTAssertTrue(zip(before, c.editorArea.tabViewsForTesting).allSatisfy { $0 === $1 })
            XCTAssertEqual(c.editorArea.tabViewsForTesting.map(\.isActive), [true, false])
        }
    }

    /// The path in the top bar names what is in front, not the file behind it.
    func testTheTopBarNamesTheToolInFront() async throws {
        try await window(["a.txt"]) { c, files in
            c.openFile(files[0])
            c.updateStatusBar()
            XCTAssertTrue(c.toolbarCrumb.stringValue.hasSuffix("a.txt"), c.toolbarCrumb.stringValue)
            try XCTSkipUnless(c.taskManagerEnabled, "the Tasks plugin is switched off in Settings")
            c.showTool(.taskManager)
            XCTAssertEqual(c.toolbarCrumb.stringValue, StatusBar.Tool.taskManager.rawValue)
            c.showTool(.project)
            XCTAssertTrue(c.toolbarCrumb.stringValue.hasSuffix("a.txt"), c.toolbarCrumb.stringValue)
        }
    }

    func testTheTabsOfTheBottomDockShareOneHeight() async throws {
        try await window(["a.txt"]) { c, _ in
            @MainActor func height(_ tool: StatusBar.Tool) async throws -> CGFloat {
                c.showTool(tool)
                try await Task.sleep(for: .milliseconds(50))
                c.window?.contentView?.layoutSubtreeIfNeeded()
                return c.bottomDock.frame.height
            }
            let first = try await height(.terminal)
            for tool in [StatusBar.Tool.tests, .problems] { let h = try await height(tool); XCTAssertEqual(h, first, accuracy: 1) }
            c.rightSplit.setPosition(c.rightSplit.bounds.height - 180, ofDividerAt: 0)
            c.rememberBottomHeight()   // what a drag does
            for tool in [StatusBar.Tool.terminal, .tests, .problems] { let h = try await height(tool); XCTAssertEqual(h, 180, accuracy: 2) }
            let debug = try await height(.debug)
            XCTAssertEqual(debug, c.rightSplit.bounds.height * 0.4, accuracy: 2, "the debugger has its own")
        }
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

    /// Opening a tool on the right while the project tree is closed: the tree stays closed, the tool gets its own
    /// width and the editor the rest.
    func testTheRightDockOpensAtItsWidthWithTheLeftDockClosed() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let base = URL(fileURLWithPath: root.path + "-app-data")
        let c = ProjectWindowController(project: ProjectRecord(name: "scratch", rootPath: root.path),
                                        environment: AppEnvironment(store: ProjectStore(baseURL: base)))
        defer {
            c.close()
            for key in [c.leftToolKey, c.rightToolKey] { UserDefaults.standard.removeObject(forKey: key) }
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: root)
        }
        for _ in 0..<200 where c.leftTool != .project { try await Task.sleep(nanoseconds: 10_000_000) }
        c.window?.setContentSize(NSSize(width: 1400, height: 900))
        c.hideDock(.left)
        c.showTool(.database)
        try await Task.sleep(nanoseconds: 50_000_000)   // the dock takes its width after the pass that shows it
        c.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(c.leftDock.isHidden)
        XCTAssertEqual(c.rightDock.frame.width, c.rightDockWidth, accuracy: 2)
        XCTAssertGreaterThan(c.editorArea.frame.width, 600)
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
        // The dock takes its width after the pass that shows it.
        for _ in 0..<200 where controller.leftTool != .project || controller.leftDock.frame.width < 100 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(controller.leftTool, .project)
        let box = try XCTUnwrap(tree.structurePanel.superview)
        let button = try XCTUnwrap(box.subviews.compactMap { $0 as? NSButton }.first { $0.title == "Structure" })
        let list = try XCTUnwrap(tree.structureSplit.first)
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertFalse(tree.structureExpanded)
        XCTAssertEqual(button.convert(button.bounds, to: tree).minY, tree.bounds.minY, accuracy: 1)
        XCTAssertTrue(tree.structureSplit.dividerForTesting.isHidden, "nothing to drag while it is folded")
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
        XCTAssertFalse(tree.structureSplit.dividerForTesting.isHidden, "its height is the user's")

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
