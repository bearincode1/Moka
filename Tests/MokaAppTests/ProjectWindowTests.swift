import XCTest
import AppKit
import WebKit
@testable import MokaApp
import MokaAgents
import MokaCore
import MokaGitUI

@MainActor
final class ProjectWindowTests: XCTestCase {
    /// A window on a new project folder with `names` as files, the first of them open.
    private func window(_ names: [String], inGit: Bool = false, body: (ProjectWindowController, [String]) async throws -> Void) async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("moka-split-\(UUID())")
        let root = temp.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        if inGit { try await Shell.output("git", ["init", "-q"], cwd: root.path) }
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

    /// What an agent writes reaches the language server too, not only the file tree and the index.
    func testFilesWrittenOutsideReachTheLanguageServer() async throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("moka-lsp-\(UUID()).log").path
        defer { try? FileManager.default.removeItem(atPath: log) }
        try await window(["a.php"]) { c, files in
            c.environment.update { $0.phpServer = Self.server(loggingTo: log) }
            let client = await c.current.lsp.client(for: .php)
            XCTAssertNotNil(client)
            let added = c.current.path + "/ByAgent.php"
            try "<?php class ByAgent {}".write(toFile: added, atomically: true, encoding: .utf8)
            let packages = c.current.path + "/node_modules"
            try FileManager.default.createDirectory(atPath: packages, withIntermediateDirectories: true)
            try "<?php class Packaged {}".write(toFile: packages + "/P.php", atomically: true, encoding: .utf8)
            c.filesChanged(FileChanges([packages, packages + "/x/y.php"], whole: [packages]))   // the folder itself is an event too
            c.filesChanged([added])
            try await wait("told") { Self.text(log).contains("ByAgent.php") }
            XCTAssertFalse(Self.text(log).contains("node_modules"))
        }
    }

    private static func text(_ path: String) -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }

    /// A language server that writes down the files it is told of: "changed", "didOpen" or "didClose" and the file.
    private static func server(loggingTo log: String, startsIn seconds: Double = 0) -> LanguageServerCommand {
        LanguageServerCommand(executable: "python3", arguments: ["-c", """
        import sys, json, time
        def log(what, uri):
            with open(sys.argv[1], "a") as f: f.write(what + " " + uri + "\\n")
        while True:
            n = 0
            while True:
                l = sys.stdin.buffer.readline()
                if not l: sys.exit()
                if not l.strip(): break
                k, _, v = l.partition(b":")
                if k.lower() == b"content-length": n = int(v)
            m = json.loads(sys.stdin.buffer.read(n))
            method = m.get("method", "")
            if method == "initialize": time.sleep(float(sys.argv[2]))
            if method == "workspace/didChangeWatchedFiles":
                for c in m["params"]["changes"]: log("changed", c["uri"])
            if method in ["textDocument/didOpen", "textDocument/didClose"]: log(method[13:], m["params"]["textDocument"]["uri"])
            if "id" in m and "method" in m:
                b = json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": {"capabilities": {}} if m["method"] == "initialize" else None}).encode()
                sys.stdout.buffer.write(b"Content-Length: %d\\r\\n\\r\\n" % len(b) + b); sys.stdout.buffer.flush()
        """, log, "\(seconds)"])
    }

    /// Closed before its server was ready: it is not opened there later, where nothing would close it.
    func testAFileClosedWhileItsServerStartsIsNotOpenedInIt() async throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("moka-lsp-\(UUID()).log").path
        defer { try? FileManager.default.removeItem(atPath: log) }
        try await window(["a.php", "b.php"]) { c, files in
            c.environment.update { $0.phpServer = Self.server(loggingTo: log, startsIn: 0.7) }
            try await Task.sleep(nanoseconds: 100_000_000)
            c.close([try XCTUnwrap(c.current.document(for: files[0]))])
            try await wait("the one still open is opened") { Self.text(log).contains("didOpen") && Self.text(log).contains("b.php") }
            try await Task.sleep(nanoseconds: 200_000_000)
            // Not `changed`: the server may hear of the file made for this test, open or not.
            XCTAssertFalse(Self.text(log).split(separator: "\n").contains { $0.hasPrefix("didOpen") && $0.hasSuffix("a.php") }, Self.text(log))
        }
    }

    /// The import that comes a moment after a suggestion was taken belongs to a file the user may have left.
    func testALateImportLeavesTheActiveTab() async throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("moka-lsp-\(UUID()).log").path
        defer { try? FileManager.default.removeItem(atPath: log) }
        try await window(["a.php", "b.php"]) { c, files in
            c.environment.update { $0.phpServer = Self.server(loggingTo: log) }
            let left = try XCTUnwrap(c.current.document(for: files[0]))
            var came = false
            c.editor(left.editor, resolve: CompletionItem(label: "Card")) { _ in
                left.editor.selectedRange = NSRange(location: 2, length: 0)
                came = true
            }
            try await wait("answered") { came }
            XCTAssertEqual(c.current.activeDocument?.path, files[1])
        }
    }

    /// Replace in Project writes files that are open through their editor and the others on disk, and takes both back.
    func testReplaceInProjectAndUndo() async throws {
        try await window(["open.php", "conflict.php"]) { c, opened in
            let files = [opened[0], c.current.path + "/closed.php", opened[1]]
            let text = "<?php\n// old\n$a = old();\n"
            for f in files { try text.write(toFile: f, atomically: true, encoding: .utf8) }
            c.openFile(files[2]); c.openFile(files[0])
            let open = try XCTUnwrap(c.current.document(for: files[0])), conflict = try XCTUnwrap(c.current.document(for: files[2]))
            _ = open.reloadFromDiskIfClean(); _ = conflict.reloadFromDiskIfClean()
            conflict.diskConflict = "Ana"
            func read(_ p: String) -> String { (try? String(contentsOfFile: p, encoding: .utf8)) ?? "" }
            func wait(_ what: String, _ done: () -> Bool) async throws {
                let end = Date().addingTimeInterval(8)
                while !done(), Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
                XCTAssertTrue(done(), what)
            }
            open.editor.selectedRange = NSRange(location: (open.text as NSString).length, length: 0)
            c.replaceInProject(nil)
            c.findPanel.prepareFind(root: c.current.path, query: "old", replacing: true)
            c.findPanel.typeReplacementForTesting("newer")
            try await wait("the matches are listed") { c.findPanel.replaceTitleForTesting == "Replace 6" && c.findPanel.canReplaceForTesting }
            c.findPanel.replaceForTesting()
            let changed = text.replacingOccurrences(of: "old", with: "newer")
            try await wait("the closed file is written") { read(files[1]) == changed }
            try await wait("it says so") { c.findPanel.statusForTesting.hasPrefix("Replaced 4 in 2 files. 2 left alone") }
            XCTAssertEqual(open.text, changed)
            XCTAssertEqual(read(files[0]), changed, "saved")
            XCTAssertFalse(open.isDirty)
            XCTAssertEqual(open.editor.selectedRange.location, (changed as NSString).length, "the caret keeps its place")
            XCTAssertEqual(read(files[2]), text, "an agent's version is waiting there")
            XCTAssertEqual(c.findPanel.rowsForTesting.count, 3, "what was left alone stays listed")
            c.findPanel.undoForTesting()
            try await wait("both are back") { read(files[1]) == text && read(files[0]) == text }
            XCTAssertEqual(open.text, text)
            try await wait("and it says so") { c.findPanel.statusForTesting == "Undone in 2 files." }
        }
    }

    private func wait(_ what: String, _ done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(8)
        while !done(), Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(done(), what)
    }
    private func bytes(_ p: String) -> Data { FileManager.default.contents(atPath: p) ?? Data() }
    /// Another program's write, later than anything Moka has seen of the file.
    private func written(_ text: String, to p: String) throws {
        try text.write(toFile: p, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: p)
    }
    private func change(_ path: String, _ line: Int, _ text: String, _ match: String, _ new: String) -> ProjectReplace.Change {
        let r = (text as NSString).range(of: match)
        return .init(match: ResultLine(path: path, line: line, column: r.location, length: r.length, text: text), newText: new)
    }

    /// The tab in front stays the one that ⌘S and ⌘W are about.
    func testReplacingInAnotherTabLeavesTheActiveOne() async throws {
        try await window(["a.txt", "b.txt"]) { c, files in
            let behind = try XCTUnwrap(c.current.document(for: files[0]))
            XCTAssertEqual(c.current.activeDocument?.path, files[1])
            c.replace([change(files[0], 1, "two", "two", "2")])
            XCTAssertEqual(behind.text, "one\n2\nthree\n")
            XCTAssertEqual(c.current.activeDocument?.path, files[1])
            try await wait("done") { c.findPanel.statusForTesting.hasPrefix("Replaced 1") }
            c.findPanel.undoForTesting()
            XCTAssertEqual(behind.text, "one\ntwo\nthree\n")
            XCTAssertEqual(c.current.activeDocument?.path, files[1])
            try written("from outside\n", to: files[0])
            c.filesChanged([files[0]])
            XCTAssertEqual(behind.text, "from outside\n")
            XCTAssertEqual(c.current.activeDocument?.path, files[1])
        }
    }

    /// What another program wrote meanwhile is not lost, whether the editor has edits of its own or not.
    func testReplaceAndUndoKeepWhatOthersWrote() async throws {
        try await window(["a.txt", "b.txt"]) { c, files in
            c.environment.update { $0.autoSave = true }
            let edited = try XCTUnwrap(c.current.document(for: files[0])), clean = try XCTUnwrap(c.current.document(for: files[1]))
            edited.change(to: "one\ntwo\nthree\nmine\n")
            XCTAssertTrue(edited.isDirty)
            try written("theirs\n", to: files[0])
            c.replace([change(files[0], 1, "two", "two", "2"), change(files[1], 1, "two", "two", "2")])
            XCTAssertEqual(bytes(files[0]), Data("theirs\n".utf8))
            XCTAssertEqual(edited.text, "one\ntwo\nthree\nmine\n")
            XCTAssertNotNil(edited.diskConflict)
            XCTAssertEqual(bytes(files[1]), Data("one\n2\nthree\n".utf8))
            try await wait("one left alone") { c.findPanel.statusForTesting.hasPrefix("Replaced 1 in 1 file. 1 left alone") }

            try written("later\n", to: files[1])
            c.findPanel.undoForTesting()
            XCTAssertEqual(bytes(files[1]), Data("later\n".utf8))
            XCTAssertEqual(clean.text, "later\n")
            XCTAssertTrue(c.findPanel.statusForTesting.contains("1 changed since"), c.findPanel.statusForTesting)
        }
    }

    func testUndoDoesNotBringADeletedFileBack() async throws {
        try await window(["a.txt"]) { c, files in
            c.replace([change(files[0], 1, "two", "two", "2")])
            try await wait("done") { c.findPanel.statusForTesting.hasPrefix("Replaced 1") }
            try FileManager.default.removeItem(atPath: files[0])
            c.findPanel.undoForTesting()
            XCTAssertFalse(FileManager.default.fileExists(atPath: files[0]))
        }
    }

    /// An open file keeps its bytes as a closed one does: its encoding, its mark, its line ends.
    func testReplacingInAnOpenFileKeepsItsEncoding() async throws {
        try await window(["latin.txt", "mark.txt"]) { c, files in
            let latin = Data("a\u{F1}o\r\ntwo two\r\n".unicodeScalars.map { UInt8($0.value) })
            let mark = Data([0xEF, 0xBB, 0xBF]) + Data("two\nñ\n".utf8)
            for (p, d) in zip(files, [latin, mark]) {
                try d.write(to: URL(fileURLWithPath: p))
                try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: p)
            }
            c.filesChanged(FileChanges(files))
            let docs = files.compactMap { c.current.document(for: $0) }
            c.replace([change(files[0], 1, "two two", "two", "2"), change(files[1], 0, "two", "two", "2")])
            XCTAssertEqual(bytes(files[0]), Data("a\u{F1}o\r\n2 two\r\n".unicodeScalars.map { UInt8($0.value) }))
            XCTAssertEqual(bytes(files[1]), Data([0xEF, 0xBB, 0xBF]) + Data("2\nñ\n".utf8))
            XCTAssertEqual(docs.map(\.text), ["a\u{F1}o\r\n2 two\r\n", "2\nñ\n"])
            XCTAssertEqual(docs.map(\.isDirty), [false, false])
            try await wait("done") { c.findPanel.statusForTesting.hasPrefix("Replaced 2") }
            c.findPanel.undoForTesting()
            XCTAssertEqual(files.map(bytes), [latin, mark])
            XCTAssertEqual(docs.map(\.isDirty), [false, false])
            XCTAssertFalse(docs[0].reloadFromDiskIfClean(), "nothing to read again")
        }
    }

    /// Edits the user keeps unsaved (auto-save off) stay so, with the replacement among them.
    func testReplacingAmongUnsavedEdits() async throws {
        try await window(["a.txt"]) { c, files in
            c.environment.update { $0.autoSave = false }
            let doc = try XCTUnwrap(c.current.document(for: files[0])), saved = bytes(files[0])
            doc.change(to: "one\ntwo\nthree\nmine\n")
            c.replace([change(files[0], 1, "two", "two", "2")])
            XCTAssertEqual(doc.text, "one\n2\nthree\nmine\n")
            XCTAssertTrue(doc.isDirty)
            XCTAssertEqual(bytes(files[0]), saved)
            try await wait("done") { c.findPanel.statusForTesting.hasPrefix("Replaced 1") }
            c.findPanel.undoForTesting()
            XCTAssertEqual(doc.text, "one\ntwo\nthree\nmine\n")
            XCTAssertTrue(doc.isDirty)
            XCTAssertEqual(bytes(files[0]), saved)
        }
    }

    /// Another version on disk, not told by a session: noticed by the auto-save, or by the file watcher with that off.
    func testTheConflictBarShowsHoweverItIsNoticed() async throws {
        try await window(["a.txt", "b.txt"]) { c, files in
            for (path, autoSave) in zip(files, [true, false]) {
                c.environment.update { $0.autoSave = autoSave }
                c.openFile(path)
                let doc = try XCTUnwrap(c.current.document(for: path))
                doc.change(to: "mine\n")
                XCTAssertTrue(c.editorArea.conflictBar.isHidden)
                try written("theirs\n", to: path)
                if autoSave { c.autoSaveAll() } else { c.filesChanged([path]) }
                XCTAssertNotNil(doc.diskConflict)
                XCTAssertFalse(c.editorArea.conflictBar.isHidden, "else ⌘S would write over it unasked")
                XCTAssertEqual(bytes(path), Data("theirs\n".utf8))
            }
        }
    }

    /// Beside Workflows there is one more editor, where agents write what the user reads.
    func testTheConflictBarShowsBesideWorkflows() async throws {
        try await window(["a.txt"], inGit: true) { c, files in
            c.environment.update { $0.autoSave = false; $0.enabledPlugins.formUnion([.workflows, .agents]) }
            c.showTool(.workflows)
            c.openFile(files[0])
            let bar = try XCTUnwrap(c.sideEditor?.area.conflictBar), doc = try XCTUnwrap(c.current.document(for: files[0]))
            doc.change(to: "mine\n")
            try written("theirs\n", to: files[0])
            c.filesChanged([files[0]])
            XCTAssertFalse(bar.isHidden)
            bar.onKeepMine?()
            XCTAssertTrue(bar.isHidden)
            try written("theirs again\n", to: files[0])
            c.filesChanged([files[0]])
            XCTAssertFalse(bar.isHidden)
            try doc.save()
            XCTAssertTrue(bar.isHidden)
        }
    }

    /// Touched, or another branch checked out and back: a new date, and nothing to choose between.
    func testAFileThatIsAsItWasIsNoConflict() async throws {
        try await window(["a.txt"]) { c, files in
            c.environment.update { $0.autoSave = false }
            let doc = try XCTUnwrap(c.current.document(for: files[0])), saved = "one\ntwo\nthree\n"
            doc.change(to: "mine\n")
            try written(saved, to: files[0])
            c.filesChanged([files[0]])
            XCTAssertNil(doc.diskConflict)
            try written("other branch\n", to: files[0])
            c.filesChanged([files[0]])
            XCTAssertNotNil(doc.diskConflict)
            try written(saved, to: files[0])
            c.filesChanged([files[0]])
            XCTAssertNil(doc.diskConflict)
            XCTAssertTrue(c.editorArea.conflictBar.isHidden)
            XCTAssertEqual(doc.text, "mine\n")
            c.environment.update { $0.autoSave = true }
            c.autoSaveAll()
            XCTAssertEqual(bytes(files[0]), Data("mine\n".utf8))
        }
    }

    /// ⌘Z goes by where things were typed, so what changes in a tab that is not in front counts too.
    func testUndoAfterAChangeBehindAnotherTab() async throws {
        try await window(["a.txt", "b.txt"]) { c, files in
            c.openFile(files[0])
            let doc = try XCTUnwrap(c.current.document(for: files[0])), undo = { doc.editor.textView.undoManager }
            func turn() async throws { try await Task.sleep(nanoseconds: 50_000_000) }   // one undo for each turn
            doc.editor.textView.insertText("mine", replacementRange: NSRange(location: 14, length: 0))
            try await turn()
            for new in ["2", "the second"] {
                c.openFile(files[1])
                c.replace([change(files[0], 1, "two", "two", new)])
                XCTAssertEqual(doc.text, "one\n\(new)\nthree\nmine")
                try await turn()
                c.openFile(files[0])
                undo()?.undo()
                XCTAssertEqual(doc.text, "one\ntwo\nthree\nmine")
                try await turn()
            }
            undo()?.undo()
            XCTAssertEqual(doc.text, "one\ntwo\nthree\n")
            try await turn()
            doc.editor.textView.insertText("mine", replacementRange: NSRange(location: 14, length: 0))
            c.openFile(files[1])
            try doc.save()
            try written("from outside\n", to: files[0])
            c.filesChanged([files[0]])
            c.openFile(files[0])
            XCTAssertEqual(undo()?.canUndo, false, "the text it was typed in is gone")
        }
    }

    /// Thousands of files take a while to write back, and the window goes on meanwhile.
    func testUndoingInClosedFilesDoesNotWaitForThem() async throws {
        try await window(["a.txt"]) { c, files in
            let closed = c.current.path + "/closed.txt"
            try "one\ntwo\nthree\n".write(toFile: closed, atomically: true, encoding: .utf8)
            c.replace([change(closed, 1, "two", "two", "2"), change(files[0], 1, "two", "two", "2")])
            try await wait("done") { c.findPanel.statusForTesting.hasPrefix("Replaced 2") }
            c.findPanel.undoForTesting()
            XCTAssertEqual(c.findPanel.statusForTesting, "Undoing…")
            try await wait("undone") { c.findPanel.statusForTesting == "Undone in 2 files." }
            XCTAssertEqual(bytes(closed), Data("one\ntwo\nthree\n".utf8))
        }
    }

    /// The disk finds a file by its old name too when only the case of a letter changed.
    func testARenameThatOnlyChangesTheCase() async throws {
        try await window(["a.txt"]) { c, _ in
            let index = try XCTUnwrap(c.current.index)
            let old = c.current.path + "/userservice.php", new = c.current.path + "/UserService.php"
            try "<?php\nclass UserService {}\n".write(toFile: old, atomically: true, encoding: .utf8)
            c.watcher?.stop()
            await index.build(progress: nil)
            _ = await c.current.fileList(excluded: [])
            try FileManager.default.moveItem(atPath: old, toPath: new)
            try XCTSkipUnless(FileManager.default.fileExists(atPath: old), "a disk that tells the case apart")
            c.filesChanged([old, new])
            let list = await c.current.fileList(excluded: [])
            XCTAssertEqual(list, ["a.txt", "UserService.php"])
            var found: [String] = []
            let end = Date().addingTimeInterval(5)
            while found != [new], Date() < end {
                try await Task.sleep(nanoseconds: 20_000_000)
                found = await index.lookupClass("UserService").map(\.location.path)
            }
            XCTAssertEqual(found, [new])
        }
    }

    /// The system gave up on naming each file: the window looks at everything again.
    func testChangesThatWereNotNamed() async throws {
        try await window(["a.txt", "Gone.php"]) { c, files in
            let index = try XCTUnwrap(c.current.index), root = c.current.path
            c.watcher?.stop()
            try "<?php\nclass Gone {}\n".write(toFile: files[1], atomically: true, encoding: .utf8)
            await index.build(progress: nil)
            _ = await c.current.fileList(excluded: [])
            try FileManager.default.removeItem(atPath: files[1])
            try "<?php\nclass Came {}\n".write(toFile: root + "/Came.php", atomically: true, encoding: .utf8)
            try written("other branch\n", to: files[0])
            c.filesChanged(FileChanges([], unlisted: [root + "/node_modules/x"]))
            XCTAssertFalse(c.current.needsRescan, "an install that is left out anyway")
            c.filesChanged(FileChanges([], unlisted: [root]))
            try await wait("the open file is read again") { c.current.document(for: files[0])?.text == "other branch\n" }
            XCTAssertNotNil(c.fileTree.loadedNode(path: root + "/Came.php"))
            XCTAssertNil(c.fileTree.loadedNode(path: files[1]))
            let list = await c.current.fileList(excluded: [])
            XCTAssertEqual(list, ["a.txt", "Came.php"])
            var came = 0, gone = 1
            let end = Date().addingTimeInterval(5)
            while came != 1 || gone != 0, Date() < end {
                try await Task.sleep(nanoseconds: 20_000_000)
                came = await index.lookupClass("Came").count
                gone = await index.lookupClass("Gone").count
            }
            XCTAssertEqual([came, gone], [1, 0])
        }
    }

    /// Another folder put in the place of one is told by the folder's name alone.
    func testAFileOfAFolderThatWasSwapped() async throws {
        try await window([]) { c, _ in
            c.watcher?.stop()
            c.environment.update { $0.autoSave = false }
            let fm = FileManager.default, root = c.current.path
            for d in ["src", "src.new"] {
                try fm.createDirectory(atPath: root + "/" + d, withIntermediateDirectories: true)
                for f in ["a.txt", "b.txt"] { try "\(d)\n".write(toFile: root + "/\(d)/\(f)", atomically: true, encoding: .utf8) }
            }
            c.openFile(root + "/src/a.txt"); c.openFile(root + "/src/b.txt")
            let clean = try XCTUnwrap(c.current.document(for: root + "/src/a.txt")), edited = try XCTUnwrap(c.current.document(for: root + "/src/b.txt"))
            edited.change(to: "mine\n")
            try await Task.sleep(nanoseconds: 20_000_000)
            for f in ["a.txt", "b.txt"] { try fm.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: root + "/src.new/" + f) }
            try fm.moveItem(atPath: root + "/src", toPath: root + "/src.old")
            try fm.moveItem(atPath: root + "/src.new", toPath: root + "/src")
            let folders = ["src", "src.old", "src.new"].map { root + "/" + $0 }
            c.filesChanged(FileChanges(folders, whole: Set(folders)))
            XCTAssertEqual(clean.text, "src.new\n")
            XCTAssertEqual(edited.text, "mine\n")
            XCTAssertNotNil(edited.diskConflict)
        }
    }

    /// ⌘S before Moka has heard of what another program wrote: it asks first, and a second ⌘S is the answer.
    func testSavingDoesNotWriteOverAnotherVersionUnasked() async throws {
        try await window(["a.txt", "b.txt"]) { c, files in
            c.watcher?.stop()
            c.environment.update { $0.autoSave = false }
            let clean = try XCTUnwrap(c.current.document(for: files[0])), edited = try XCTUnwrap(c.current.document(for: files[1]))
            edited.change(to: "mine\n")
            for all in [false, true] {
                try written("theirs \(all)\n", to: files[1])
                if all { c.saveAllDocuments(nil) } else { c.saveDocument(nil) }
                XCTAssertEqual(bytes(files[1]), Data("theirs \(all)\n".utf8))
                XCTAssertNotNil(edited.diskConflict)
                XCTAssertFalse(c.editorArea.conflictBar.isHidden)
                if all { c.saveAllDocuments(nil) } else { c.saveDocument(nil) }
                XCTAssertEqual(bytes(files[1]), Data("mine\n".utf8), "asked for again, it keeps mine")
                XCTAssertTrue(c.editorArea.conflictBar.isHidden)
                edited.change(to: "mine\nand more\n"); edited.change(to: "mine\n")
            }
            c.openFile(files[0])
            try written("theirs\n", to: files[0])
            c.saveDocument(nil)
            XCTAssertEqual(bytes(files[0]), Data("theirs\n".utf8), "there was nothing of the user's to save")
            XCTAssertEqual(clean.text, "theirs\n")
        }
    }

    /// Run, Reformat and Rename save by themselves, which is no answer to which version stays.
    func testCommandsThatSaveWaitForTheChoice() async throws {
        try await window(["a.txt", "b.txt", "c.txt", "d.json"]) { c, files in
            c.watcher?.stop()
            c.environment.update { $0.autoSave = false }
            let bin = c.current.path + "/node_modules/.bin"
            try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
            try "#!/bin/sh\necho formatted > \"$2\"\n".write(toFile: bin + "/prettier", atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/prettier")
            for f in [files[3], files[0]] {
                c.openFile(f)
                try XCTUnwrap(c.current.document(for: f)).change(to: "mine\n")
                try written("theirs\n", to: f)
                if f == files[0] { c.runCurrentFile(nil); c.runTestAtCursor(nil) } else { c.reformatCode(nil) }
                XCTAssertEqual(bytes(f), Data("theirs\n".utf8))
                XCTAssertNotNil(c.current.document(for: f)?.diskConflict)
            }
            XCTAssertNotEqual(c.statusBar.progress.stringValue, "Formatting…")

            let one = TextRange(start: TextPosition(line: 0, character: 0), end: TextPosition(line: 0, character: 3))
            try written("theirs\n", to: files[2])   // not heard of yet, and nothing of the user's in it
            let edits = Dictionary(uniqueKeysWithValues: files[0...2].map { ($0, [(one, "uno")]) })
            let unsaved = c.applyWorkspaceEdit(edits, in: c.current)
            XCTAssertEqual(Set(unsaved.map(\.path)), [files[0], files[2]])
            XCTAssertEqual(try files[0...2].map { try XCTUnwrap(c.current.document(for: $0)).text }, ["unoe\n", "uno\ntwo\nthree\n", "uno\ntwo\nthree\n"])
            XCTAssertEqual(files[0...2].map(bytes), ["theirs\n", "uno\ntwo\nthree\n", "theirs\n"].map { Data($0.utf8) })
            XCTAssertEqual(c.current.activeDocument?.path, files[0], "the tab in front stays")
        }
    }

    /// The question takes the focus from the window, which is when it saves by itself.
    func testDontSaveLeavesTheFileAlone() async throws {
        try await window(["a.txt", "b.txt"]) { c, files in
            c.environment.update { $0.autoSave = true }
            func answeringDontSave<T>(_ ask: () -> T) -> T {
                var asked = false
                let timer = Timer(timeInterval: 0.05, repeats: true) { timer in
                    MainActor.assumeIsolated {
                        guard let panel = NSApp.modalWindow, let button = Self.button("Don't Save", in: panel.contentView) else { return }
                        timer.invalidate()
                        asked = true
                        c.autoSaveAll()
                        button.performClick(nil)
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
                defer { timer.invalidate(); XCTAssertTrue(asked) }
                return ask()
            }
            let saved = Data("one\ntwo\nthree\n".utf8)
            let a = try XCTUnwrap(c.current.document(for: files[0])), b = try XCTUnwrap(c.current.document(for: files[1]))
            a.change(to: "mine\n")
            answeringDontSave { c.close([a]) }
            XCTAssertNil(c.current.document(for: files[0]))
            XCTAssertEqual(bytes(files[0]), saved)

            b.change(to: "mine\n")
            XCTAssertTrue(answeringDontSave { c.confirmCloseAll() })
            c.autoSaveAll()   // the next project's question, when quitting
            XCTAssertEqual(bytes(files[1]), saved)
            b.change(to: "mine again\n")
            c.autoSaveAll()
            XCTAssertEqual(bytes(files[1]), Data("mine again\n".utf8), "the app stayed, and the user went on")
        }
    }
    private static func button(_ title: String, in view: NSView?) -> NSButton? {
        guard let view else { return nil }
        if let b = view as? RoastButton, b.tag == 2, b.title == title || b.accessibilityLabel() == title { return b }
        return view.subviews.lazy.compactMap { button(title, in: $0) }.first
    }

    /// Building the editor of a big file takes a while, and an agent may write the file meanwhile.
    func testAFileWrittenWhileItIsBeingOpened() async throws {
        try await window([]) { c, _ in
            let path = c.current.path + "/a.txt"
            try "before\n".write(toFile: path, atomically: true, encoding: .utf8)
            let file = try XCTUnwrap(Document.load(path))
            try written("after\n", to: path)
            let doc = Document(path: path, text: file.text, date: file.date, settings: c.settings)
            XCTAssertTrue(doc.reloadFromDiskIfClean())
            XCTAssertEqual(doc.text, "after\n")
        }
    }

    func testASlowSearchStaysOutOfAListOfUsages() async throws {
        try await window(["a.txt"]) { c, files in
            c.findInProject(nil)
            c.findPanel.prepareFind(root: c.current.path, query: "two")
            c.showList(title: "Usages of one", root: c.current.path,
                       results: [ResultLine(path: files[0], line: 0, column: 0, length: 3, text: "one")], empty: "")
            try await Task.sleep(nanoseconds: 1_000_000_000)
            XCTAssertEqual(c.findPanel.rowsForTesting, ["a.txt   1", "1   one"])
        }
    }

    /// Commands of the menu work on the file in front from anywhere in the window, and ⌘Z then has to find them.
    func testEditingCommandsTakeTheFocusToTheEditor() async throws {
        try await window(["a.txt"]) { c, files in
            let doc = try XCTUnwrap(c.current.document(for: files[0]))
            for (command, after) in [(c.duplicateLineAction, "one\none\ntwo\nthree\n"), (c.deleteLineAction, "two\nthree\n"), (c.moveLineDown, "two\none\nthree\n")] as [((Any?) -> Void, String)] {
                doc.editor.selectedRange = NSRange(location: 0, length: 0)
                c.fileTree.focus()
                XCTAssertFalse(c.window?.firstResponder === doc.editor.textView)
                command(nil)
                XCTAssertEqual(doc.text, after)
                try await Task.sleep(nanoseconds: 50_000_000)
                XCTAssertTrue(c.window?.firstResponder === doc.editor.textView)
                c.window?.firstResponder?.undoManager?.undo()
                XCTAssertEqual(doc.text, "one\ntwo\nthree\n")
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        }
    }

    /// Typing a prompt with the file out of sight: ⌘⌫ is about the prompt, and what is typed next stays in it.
    func testEditingCommandsLeaveOtherTextsAlone() async throws {
        try await window(["a.txt"]) { c, files in
            let doc = try XCTUnwrap(c.current.document(for: files[0])), saved = doc.text
            let prompt = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
            prompt.string = "first\nfix the tests"
            c.window?.contentView?.addSubview(prompt)
            for hidden in [false, true] {
                c.editorSplit.isHidden = hidden
                c.window?.makeFirstResponder(prompt)
                for command in [c.duplicateLineAction, c.toggleLineComment, c.moveLineDown, c.moveLineUp] as [(Any?) -> Void] { command(nil) }
                XCTAssertEqual(doc.text, saved)
                XCTAssertTrue(c.window?.firstResponder === prompt)
            }
            prompt.setSelectedRange(NSRange(location: 14, length: 0))
            c.deleteLineAction(nil)
            XCTAssertEqual(prompt.string, "first\ntests")
            XCTAssertEqual(doc.text, saved)

            c.fileTree.focus()
            c.deleteLineAction(nil)
            XCTAssertEqual(doc.text, saved, "it cannot be seen")
            XCTAssertFalse(c.window?.firstResponder === doc.editor.textView)
            c.editorSplit.isHidden = false
            c.deleteLineAction(nil)
            XCTAssertEqual(doc.text, "two\nthree\n")
        }
    }

    /// Search Everywhere has the keys in a window of its own, and the menu still finds the project window behind it.
    func testEditingCommandsTypedInAWindowInFront() async throws {
        final class Front: NSPanel { var shown = true; override var isVisible: Bool { shown } }
        try await window(["a.txt"]) { c, files in
            let doc = try XCTUnwrap(c.current.document(for: files[0])), saved = doc.text
            c.focusedEditor?.focus()
            let front = Front(contentRect: NSRect(x: 0, y: 0, width: 300, height: 60), styleMask: [.titled], backing: .buffered, defer: true)
            let query = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
            query.string = "some class"
            front.contentView?.addSubview(query)
            front.makeFirstResponder(query)
            query.setSelectedRange(NSRange(location: 5, length: 0))
            c.edit(keys: front) { $0.duplicateLine() }
            XCTAssertEqual(doc.text, saved)
            c.edit(elsewhere: #selector(NSResponder.deleteToBeginningOfLine(_:)), keys: front) { $0.deleteLine() }
            XCTAssertEqual(query.string, "class")
            XCTAssertEqual(doc.text, saved)

            front.shown = false   // a command chosen there closes it first
            c.edit(keys: front) { $0.deleteLine() }
            XCTAssertEqual(doc.text, "two\nthree\n")
        }
    }

    /// The page of a Markdown file is only to be read: after a click in it the commands still go to the text beside it.
    func testEditingCommandsAfterAClickInThePreview() async throws {
        try await window(["a.md"]) { c, files in
            let doc = try XCTUnwrap(c.current.document(for: files[0]))
            func page(in view: NSView?) -> WKWebView? {
                view.flatMap { v in v as? WKWebView ?? v.subviews.lazy.compactMap { page(in: $0) }.first }
            }
            let web = try XCTUnwrap(page(in: c.editorArea))
            XCTAssertTrue(c.window?.makeFirstResponder(web) == true)
            c.deleteLineAction(nil)
            XCTAssertEqual(doc.text, "two\nthree\n")
            XCTAssertTrue(c.window?.firstResponder === doc.editor.textView)
        }
    }

    /// Saving again keeps mine only where the bar has asked: not in a tab behind another, nor with the editor out of sight.
    func testSavingWhereTheBarIsNotSeen() async throws {
        try await window(["a.txt", "b.txt", "c.txt"]) { c, files in
            c.watcher?.stop()
            c.environment.update { $0.autoSave = false }
            let docs = try files.map { try XCTUnwrap(c.current.document(for: $0)) }
            docs.forEach { $0.change(to: "mine\n") }
            try written("theirs\n", to: files[1])
            for _ in 0..<3 { c.saveAllDocuments(nil) }
            XCTAssertEqual(files.map(bytes), ["mine\n", "theirs\n", "mine\n"].map { Data($0.utf8) })
            XCTAssertEqual(c.statusBar.progress.stringValue, "Not saved, as it changed on disk too: b.txt")
            XCTAssertTrue(docs[1].isDirty)

            c.openFile(files[1])
            c.editorSplit.isHidden = true
            for _ in 0..<2 { c.saveDocument(nil) }
            XCTAssertEqual(bytes(files[1]), Data("theirs\n".utf8))
            c.editorSplit.isHidden = false
            c.showGitDiff(GitDiffRequest(path: files[1], title: "b.txt", leftTitle: "HEAD", left: "one\n", rightTitle: "Working Copy", right: "theirs\n"))
            for _ in 0..<2 { c.saveDocument(nil); c.saveAllDocuments(nil) }
            XCTAssertEqual(bytes(files[1]), Data("theirs\n".utf8), "the diff is over the bar")
            c.closeGitDiff()
            XCTAssertFalse(c.editorArea.conflictBar.isHidden)
            c.saveDocument(nil)
            XCTAssertEqual(bytes(files[1]), Data("mine\n".utf8))
        }
    }

    /// Closing asks about every file, also those whose bar the user has not seen.
    func testTheQuestionOnClosingNamesWhatElseChanged() async throws {
        try await window(["a.txt", "b.txt"]) { c, files in
            c.watcher?.stop()
            let a = try XCTUnwrap(c.current.document(for: files[0])), b = try XCTUnwrap(c.current.document(for: files[1]))
            @MainActor func question() -> String {
                var text = ""
                let timer = Timer(timeInterval: 0.05, repeats: true) { timer in
                    MainActor.assumeIsolated {
                        guard let panel = NSApp.modalWindow, let button = Self.button("Don't Save", in: panel.contentView) else { return }
                        timer.invalidate()
                        text = Self.texts(in: panel.contentView).joined(separator: "\n")
                        button.performClick(nil)
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
                defer { timer.invalidate() }
                _ = c.confirmCloseAll()
                return text
            }
            a.change(to: "mine\n"); b.change(to: "mine\n")
            XCTAssertFalse(question().contains("changed on disk"))
            a.change(to: "mine again\n")
            try written("theirs\n", to: files[0])
            let asked = question()
            XCTAssertTrue(asked.contains("“a.txt” changed on disk too: saving replaces that version."), asked)
        }
    }
    private static func texts(in view: NSView?) -> [String] {
        ((view as? NSTextField).map { [$0.stringValue] } ?? []) + (view?.subviews ?? []).flatMap { texts(in: $0) }
    }

    /// Settings can change (in another window) while this one is still finding its repository.
    func testSettingsChangingBeforeTheProjectIsReady() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("moka-early-\(UUID())")
        try FileManager.default.createDirectory(at: temp.appendingPathComponent("project"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let environment = AppEnvironment(store: ProjectStore(baseURL: temp.appendingPathComponent("app-data")))
        let c = ProjectWindowController(project: ProjectRecord(name: "Early", rootPath: temp.appendingPathComponent("project").path), environment: environment)
        defer { c.close() }
        XCTAssertNil(c.current)
        c.settingsChanged()
        await c.bootstrapTask?.value
        XCTAssertNotNil(c.current)
    }
}
