import XCTest
import AppKit
@testable import IDEmApp
import IDEmCore
import IDEmTasks
@testable import IDEmAgents

/// The Agents panel lives in the right dock: the editor stays visible, reviews open in the centre, and the panel's
/// filter, focus mode and list height are remembered per project.
@MainActor
final class AgentsRightDockTests: XCTestCase {
    private var root = ""
    private var record: ProjectRecord!
    private var controllers: [ProjectWindowController] = []
    private var managers: [SessionManager] = []

    override func setUp() async throws {
        root = canonicalPath(NSTemporaryDirectory() + "agents-dock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: root + "/wt", withIntermediateDirectories: true)
        record = ProjectRecord(name: "dock", rootPath: root)
    }

    override func tearDown() async throws {
        for m in managers { m.shutdown() }
        for c in controllers {
            for key in [c.leftToolKey, c.rightToolKey, c.agentsSourcesKey, c.agentsFocusKey, c.agentsListHeightKey] {
                UserDefaults.standard.removeObject(forKey: key)
            }
            c.close()
        }
        controllers = []
        managers = []
        let projects = AppEnvironment.shared.store.baseURL.appendingPathComponent("projects")
        for suffix in [".json", "-agents", "-tasks"] {
            try? FileManager.default.removeItem(at: projects.appendingPathComponent(record.id.uuidString + suffix))
        }
        try? FileManager.default.removeItem(atPath: root)
    }

    private func controller(_ seed: [AgentSessionRecord] = []) throws -> ProjectWindowController {
        let c = ProjectWindowController(project: record)
        controllers.append(c)
        try XCTSkipUnless(c.agentsEnabled, "the agents plugin is switched off in Settings")
        let store = SessionStore(directory: URL(fileURLWithPath: root + "/store-\(controllers.count)"))
        store.save(seed)
        let m = SessionManager(projectRoot: root, store: store, settings: AppSettings(), projectSettings: ProjectSettings(), profiles: [])
        managers.append(m)
        c.agentManager = m
        return c
    }

    private func session(_ title: String) -> AgentSessionRecord {
        AgentSessionRecord(title: title, profileID: "none", worktreePath: root + "/wt", branch: "agent/x", baseBranch: "main", status: .idle)
    }

    func testAgentsAnchorIsRightAndStripeOrder() throws {
        XCTAssertEqual(StatusBar.Tool.agents.anchor, .right)
        XCTAssertEqual(StatusBar.Tool.agents.shortcutHint, "⌘9")
        let c = try controller()
        XCTAssertEqual(c.rightStripe.topTools, [.agents, .database])
        XCTAssertFalse(c.leftStripe.topTools.contains(.agents))
    }

    func testSavedLeftAgentsMigratesToProject() throws {
        XCTAssertEqual(ProjectWindowController.initialLeftTool(saved: "Agents", agentsAvailable: true), .project)
        let c = try controller()
        c.showTool(.agents)
        XCTAssertEqual(c.rightTool, .agents)
        XCTAssertNotEqual(c.visibleTool(at: .left), .agents, "nothing of Agents sits in the left dock")
        XCTAssertTrue(c.rightDock.isHidden == false)
    }

    func testSelectingSessionKeepsEditorVisible() throws {
        let s = session("Busy")
        let c = try controller([s])
        c.focusAgentSession(s.id)
        XCTAssertEqual(c.rightTool, .agents)
        XCTAssertEqual(c.agentsPanel?.selectedSessionID, s.id)
        XCTAssertFalse(c.editorSplit.isHidden, "the conversation never replaces the editor")
        XCTAssertTrue(c.agentsPanel?.detailPane.isDescendant(of: c.rightDock) ?? false, "the conversation is in the dock")
    }

    func testReviewOpensInCenterAndCloseRestoresEditor() throws {
        let s = session("Busy")
        let c = try controller([s])
        c.focusAgentSession(s.id)
        c.showAgentReview(s.id)
        let review = try XCTUnwrap(c.agentReview)
        XCTAssertTrue(review.isDescendant(of: c.workspace))
        XCTAssertTrue(c.editorSplit.isHidden)
        XCTAssertEqual(c.rightTool, .agents, "the conversation stays on the right")
        review.onClose?()
        XCTAssertNil(c.agentReview)
        XCTAssertFalse(c.editorSplit.isHidden)
    }

    func testOpeningAFileClosesTheReview() throws {
        let s = session("Busy")
        let c = try controller([s])
        c.showAgentReview(s.id)
        c.closeAgentReview()
        XCTAssertNil(c.agentReview)
        XCTAssertFalse(c.editorSplit.isHidden)
    }

    func testSourcesFocusAndListHeightPersistPerProject() throws {
        let c1 = try controller()
        let p1 = try XCTUnwrap(c1.makeAgentsPanel())
        let menu = p1.sourcesMenuForTesting
        menu.performActionForItem(at: try XCTUnwrap(menu.items.firstIndex { $0.title == "Workflows" }))
        p1.focusButtonForTesting.performClick(nil)
        p1.onListHeightChange?(240)
        let c2 = try controller()
        let p2 = try XCTUnwrap(c2.makeAgentsPanel())
        XCTAssertEqual(p2.sources, [.mine, .workflows])
        XCTAssertTrue(p2.focusMode)
        XCTAssertEqual(UserDefaults.standard.double(forKey: c2.agentsListHeightKey), 240)
    }

    func testRightToolIsRememberedOnlyWhileOpen() throws {
        let c = try controller()
        c.showTool(.agents)
        XCTAssertEqual(UserDefaults.standard.string(forKey: c.rightToolKey), "Agents")
        c.hideDock(.right)
        XCTAssertEqual(UserDefaults.standard.string(forKey: c.rightToolKey), "")
    }

    func testTerminalOpensInSelectedWorktreeSession() throws {
        let s = session("Busy")
        let c = try controller([s])
        XCTAssertNil(c.agentTerminalPath(), "no session shown")
        c.focusAgentSession(s.id)
        XCTAssertEqual(c.agentTerminalPath(), root + "/wt")
        c.hideDock(.right)
        XCTAssertNil(c.agentTerminalPath(), "the panel is closed")
    }

    func testDefaultRightDockWidthIs420() throws {
        let c = try controller()
        XCTAssertEqual(c.rightDockWidth, 420)
    }

    func testMaximizedReviewHidesTheSideDocksAndRestoresThem() throws {
        let s = session("Busy")
        let c = try controller([s])
        c.showTool(.project)
        c.focusAgentSession(s.id)
        c.showAgentReview(s.id)
        let review = try XCTUnwrap(c.agentReview)
        review.setMaximized(true)
        XCTAssertTrue(c.leftDock.isHidden)
        XCTAssertTrue(c.rightDock.isHidden)
        review.setMaximized(false)
        XCTAssertFalse(c.leftDock.isHidden)
        XCTAssertFalse(c.rightDock.isHidden)
        XCTAssertEqual(c.rightTool, .agents)
    }

    func testFocusModeMenuItemTogglesThePanel() throws {
        let item = try XCTUnwrap(MainMenu.build().items.lazy.compactMap { $0.submenu }
            .flatMap(\.items).first { $0.action == #selector(ProjectActions.toggleAgentsFocusMode(_:)) })
        XCTAssertEqual(item.title, "Agents Focus Mode")
        let c = try controller()
        c.showTool(.agents)
        c.toggleAgentsFocusMode(nil)
        XCTAssertTrue(c.agentsPanel?.focusMode ?? false)
        c.toggleAgentsFocusMode(nil)
        XCTAssertFalse(c.agentsPanel?.focusMode ?? true)
    }

    func testNewSessionDraftDefaultsFollowTheCheckoutAndTheTask() throws {
        var busy = session("Fix rounding")
        busy.worktreePath = root
        busy.status = .working
        let c = try controller([busy])
        c.agentManager?.setStatusForTesting(busy.id, .working)
        let plain = try XCTUnwrap(c.makeNewSessionDraft(DraftPrefill(profileID: "codex"), root: root))
        XCTAssertTrue(plain.whereIsIsolated, "another session is working in this checkout")
        XCTAssertEqual(plain.busyLine, "Fix rounding is already editing this checkout.")
        XCTAssertEqual(plain.request?.root, root)
        let task = try XCTUnwrap(c.makeNewSessionDraft(DraftPrefill(taskOrigin: TaskOrigin(source: .jira, key: "P-1", title: "t")), root: root))
        XCTAssertTrue(task.whereIsIsolated)
        XCTAssertNil(task.busyLine, "a task defaults to a worktree without the busy line")
    }

    func testAddFilesToAgentContextGoesToTheSelectedSession() throws {
        let s = session("Busy")
        let c = try controller([s])
        c.focusAgentSession(s.id)
        c.addFilesToAgentContext([root + "/wt/Cart.php"])
        XCTAssertEqual(c.agentsPanel?.detailView.pendingAttachmentNames, ["Cart.php"])
        XCTAssertNotNil(MainMenu.build().items.lazy.compactMap { $0.submenu }.flatMap(\.items)
            .first { $0.action == #selector(ProjectActions.addToAgentContext(_:)) && $0.title == "Add to Agent Context" })
    }

    /// A draft on screen is where context goes, not the session selected behind it.
    func testAddContextWhileADraftShowsGoesToTheDraft() throws {
        let s = session("Busy")
        let c = try controller([s])
        c.focusAgentSession(s.id)
        let draft = try XCTUnwrap(c.makeNewSessionDraft(DraftPrefill(), root: root))
        c.agentsPanel?.showDraft(draft)
        c.addFilesToAgentContext([root + "/wt/Cart.php"])
        XCTAssertEqual(draft.chipsForTesting.chipTitles, ["Cart.php"], "into the draft on screen")
        XCTAssertEqual(c.agentsPanel?.detailView.pendingAttachmentNames, [], "not the hidden session's composer")
        XCTAssertTrue(c.agentsPanel?.detailView.isHidden ?? false, "the draft stays on screen")
    }

    func testProjectTreeDragsFilesAsURLs() throws {
        let c = try controller()
        let node = FileNode(path: root + "/wt/Cart.php", isDirectory: false, parent: nil)
        let writer = c.fileTree.pasteboardWriterForTesting(node) as? NSURL
        XCTAssertEqual(writer?.path, root + "/wt/Cart.php")
        c.fileTree.onAddToAgentContext = { _ in }
        XCTAssertTrue(c.fileTree.menuTitlesForTesting(node).contains("Add to Agent Context"))
    }

    func testNoSelectionUsesWholeFile() throws {
        let c = try controller()
        c.switchToWorktree(path: root)
        let file = root + "/Cart.php"
        try "<?php\nfunction total() {}\n".write(toFile: file, atomically: true, encoding: .utf8)
        c.openFile(file)
        let doc = try XCTUnwrap(c.current.activeDocument)
        doc.editor.textView.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertEqual(c.askAttachment()?.kind, .file)
        XCTAssertEqual(c.askAttachment()?.chipName, "Cart.php")
        doc.editor.textView.setSelectedRange(NSRange(location: 6, length: 8))
        XCTAssertEqual(c.askAttachment()?.chipName, "Cart.php:2")
        // The editor's context menu offers the three agent actions.
        let menu = NSMenu()
        doc.editor.contextMenuExtender?(menu)
        XCTAssertEqual(menu.items.filter { !$0.isSeparatorItem }.map(\.title), ["Ask Agent…", "Fix with Agent…", "Add to Agent Context"])
    }

    func testAskAgentToASessionShowsItAndHearsTheSend() throws {
        let a = session("Fix rounding"), b = session("Rename")
        let c = try controller([a, b])
        c.focusAgentSession(a.id)
        var sentTo: UUID?
        c.agentsPanel?.onSendMessage = { sentTo = $0 }
        c.askAgent(.session(b.id), text: "check these lines", attachment: .file(path: root + "/wt/Cart.php", root: root))
        XCTAssertEqual(c.rightTool, .agents)
        XCTAssertEqual(c.agentsPanel?.selectedSessionID, b.id)
        XCTAssertEqual(sentTo, b.id, "the host's send hook runs, as for the composer")
    }

    func testStartAgentMenuItemsNameTheAgentNotAWorktree() throws {
        let titles = MainMenu.build().items.compactMap { $0.submenu }.flatMap(\.items).map(\.title)
        XCTAssertTrue(titles.contains("Start Claude Code…"))
        XCTAssertTrue(titles.contains("Start Codex…"))
        XCTAssertFalse(titles.contains { $0.hasSuffix("in Worktree…") }, "drafts default to the current checkout")
    }
}
