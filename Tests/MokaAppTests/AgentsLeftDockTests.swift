import XCTest
import AppKit
@testable import MokaApp
import MokaCore
import MokaGit
import MokaTasks
@testable import MokaAgents

/// Agents is a left tool: the list in the left dock, the selected conversation in the centre in place of the editor,
/// the details sidebar or a review beside it, and the panel's filter and Recent / History remembered per project.
@MainActor
final class AgentsLeftDockTests: XCTestCase {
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
            for key in [c.leftToolKey, c.rightToolKey, c.agentsSourcesKey, c.agentsListModeKey] {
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

    private func controller(_ seed: [AgentSessionRecord] = [], transcripts: [UUID: [TranscriptEvent]] = [:]) throws -> ProjectWindowController {
        let c = ProjectWindowController(project: record)
        controllers.append(c)
        try XCTSkipUnless(c.agentsEnabled, "the agents plugin is switched off in Settings")
        let store = SessionStore(directory: URL(fileURLWithPath: root + "/store-\(controllers.count)"))
        store.save(seed)
        for (id, events) in transcripts { for e in events { store.appendTranscript(e.data(), session: id) } }
        let m = SessionManager(projectRoot: root, store: store, settings: AppSettings(), projectSettings: ProjectSettings(), profiles: [])
        managers.append(m)
        c.agentManager = m
        return c
    }

    private func session(_ title: String) -> AgentSessionRecord {
        AgentSessionRecord(title: title, profileID: "none", worktreePath: root + "/wt", branch: "agent/x", baseBranch: "main", status: .idle)
    }

    func testAgentsIsALeftToolFirstOnTheStripe() throws {
        XCTAssertEqual(StatusBar.Tool.agents.anchor, .left)
        XCTAssertEqual(StatusBar.Tool.agents.shortcutHint, "⌘9")
        let c = try controller()
        // Folio II column: Recipes (hidden until its plugin is on), then Agents, at the top.
        XCTAssertEqual(Array(c.leftStripe.topTools.prefix(2)), [.workflows, .agents])
        XCTAssertEqual(Array(c.leftStripe.bottomTools.prefix(2)), [.database, .containers])
    }

    func testSavedToolsMigrate() throws {
        XCTAssertEqual(ProjectWindowController.initialLeftTool(saved: "Agents", agentsAvailable: true), .agents)
        XCTAssertEqual(ProjectWindowController.initialLeftTool(saved: "Agents", agentsAvailable: false), .project)
        let c = try controller()
        c.showTool(.agents)
        XCTAssertEqual(c.leftTool, .agents)
        XCTAssertTrue(c.rightDock.isHidden, "nothing of Agents sits in the right dock")
    }

    /// Start-up restores the saved left tool after finding the repository; a session focused before that stays shown.
    func testSessionFocusedDuringStartUpIsNotReplacedByTheRestoredTool() async throws {
        let s = session("Busy")
        let c = try controller([s])
        UserDefaults.standard.set(StatusBar.Tool.project.rawValue, forKey: c.leftToolKey)
        c.focusAgentSession(s.id)
        await c.bootstrapTask?.value
        XCTAssertEqual(c.leftTool, .agents)
        XCTAssertTrue(c.conversationVisible)
    }

    func testSelectingSessionShowsConversationInCentreWithDetails() throws {
        let s = session("Busy")
        let c = try controller([s])
        UserDefaults.standard.removeObject(forKey: ProjectWindowController.sessionDetailsKey)
        c.focusAgentSession(s.id)
        XCTAssertEqual(c.leftTool, .agents)
        XCTAssertTrue(c.editorSplit.isHidden, "the conversation takes the editor's place")
        XCTAssertTrue(c.agentsPanel?.detailPane.isDescendant(of: c.workspace) ?? false)
        XCTAssertTrue(c.conversationVisible)
        XCTAssertTrue(c.sessionInspector?.isDescendant(of: c.conversationReviewSplit) ?? false, "details beside it by default")
        XCTAssertTrue(c.agentsPanel?.detailView.inspectorShown ?? false)
    }

    func testToolbarTogglesAgentListWhileKeepingConversation() throws {
        let busy = session("Busy")
        let c = try controller([busy])
        c.focusAgentSession(busy.id)
        // The toggle sits in the Folio top bar, after back and forward.
        let button: NSButton = c.leftPanelButton
        XCTAssertNotNil(button.window, "the toggle is on screen in the top bar")
        XCTAssertEqual(button.toolTip, "Hide Left Panel")

        button.performClick(nil)
        XCTAssertTrue(c.leftDock.isHidden)
        XCTAssertTrue(c.conversationVisible)
        XCTAssertEqual(button.toolTip, "Show Left Panel")

        button.performClick(nil)
        XCTAssertFalse(c.leftDock.isHidden)
        XCTAssertTrue(c.conversationVisible)
        XCTAssertEqual(c.agentsPanel?.selectedSessionID, busy.id)
        XCTAssertEqual(button.toolTip, "Hide Left Panel")
    }

    /// In a full window, with the details beside it, the conversation title is shown whole while there is room.
    func testConversationTitleIsWholeInTheCentre() throws {
        try RoastTestTheme.with(dark: true, roast: true) {
            let s = session("Fix rounding in Cart totals")
            let c = try controller([s])
            c.window?.setContentSize(NSSize(width: 1400, height: 860))
            c.focusAgentSession(s.id)
            let content = try XCTUnwrap(c.window?.contentView)
            for _ in 0..<4 { content.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            let title = try XCTUnwrap(c.agentsPanel?.detailView.titleLabel)
            XCTAssertGreaterThanOrEqual(title.frame.width, title.intrinsicContentSize.width - 0.5,
                                        "\(c.agentsPanel?.detailView.headerFramesForTesting ?? [])")
        }
    }

    func testDetailsSidebarToggleIsRemembered() throws {
        let s = session("Busy")
        let c = try controller([s])
        UserDefaults.standard.removeObject(forKey: ProjectWindowController.sessionDetailsKey)
        defer { UserDefaults.standard.removeObject(forKey: ProjectWindowController.sessionDetailsKey) }
        c.focusAgentSession(s.id)
        c.agentsPanel?.detailView.detailsButtonForTesting.performClick(nil)
        XCTAssertNil(c.sessionInspector?.superview)
        XCTAssertFalse(c.sessionDetailsPreferred)
        XCTAssertFalse(c.agentsPanel?.detailView.inspectorShown ?? true)
        c.toggleSessionDetails(nil)
        XCTAssertNotNil(c.sessionInspector?.superview)
        XCTAssertTrue(c.sessionDetailsPreferred)
    }

    func testOpeningAFileShowsTheEditorAgainAndSelectingBringsTheConversationBack() throws {
        let s = session("Busy")
        let c = try controller([s])
        c.focusAgentSession(s.id)
        c.switchToWorktree(path: root)
        let file = root + "/Cart.php"
        try "<?php\n".write(toFile: file, atomically: true, encoding: .utf8)
        c.openFile(file)
        XCTAssertFalse(c.editorSplit.isHidden)
        XCTAssertFalse(c.conversationVisible)
        c.agentsPanel?.select(s.id)
        XCTAssertTrue(c.conversationVisible)
    }

    /// The conversation header's Review button (the turn summary's calls the same `onReview`) opens the review beside
    /// the conversation, in place of the details; Close brings the details back.
    func testChatReviewButtonOpensReviewBesideTheConversation() throws {
        let s = session("Busy")
        let c = try controller([s])
        c.focusAgentSession(s.id)
        let detail = try XCTUnwrap(c.agentsPanel?.detailView)
        detail.reviewButton.performClick(nil)
        let review = try XCTUnwrap(c.agentReview)
        XCTAssertTrue(review.isDescendant(of: c.conversationReviewSplit))
        XCTAssertFalse(review.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(c.conversationVisible, "the conversation stays")
        XCTAssertNil(c.sessionInspector?.superview, "the review takes the details' place")
        review.onClose?()
        XCTAssertNil(c.agentReview)
        XCTAssertNotNil(c.sessionInspector?.superview)
    }

    func testAgentBesideEditorKeepsProjectAndReturnsToCentre() throws {
        let record = session("Invoice rounding")
        let c = try controller([record])
        c.focusAgentSession(record.id)
        c.showTool(.project)
        c.showConversationBesideEditor()
        let detail = try XCTUnwrap(c.agentsPanel?.detailPane)
        XCTAssertEqual(c.leftTool, .project)
        XCTAssertFalse(c.editorSplit.isHiddenOrHasHiddenAncestor)
        XCTAssertFalse(detail.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(c.agentsPanel?.selectedSessionID, record.id)
        c.focusAgentSession(record.id)
        XCTAssertTrue(c.conversationVisible)
        XCTAssertTrue(c.editorSplit.isHidden)
    }

    /// Beside the editor: one column 326 wide to the right of the editor, one copy of the conversation, the draft kept;
    /// opening a file keeps it there, the header button and a review bring it back to the centre.
    func testBesideColumnIsOneResizableCopyThatLeavesForReviewAndRecipes() throws {
        let s = session("Busy")
        let c = try controller([s])
        c.window?.setContentSize(NSSize(width: 1400, height: 860))
        c.focusAgentSession(s.id)
        let detail = try XCTUnwrap(c.agentsPanel?.detailView)
        detail.composerText = "half a thought"
        c.showConversationBesideEditor()
        c.window?.contentView?.layoutSubtreeIfNeeded()
        let host = try XCTUnwrap(c.conversationBesideHost)
        XCTAssertEqual(host.frame.width, 326, accuracy: 1)
        XCTAssertFalse(c.conversationVisible, "centre semantics: the editor is in the centre")
        XCTAssertTrue(c.conversationBesideShown)
        XCTAssertGreaterThanOrEqual(c.rightSplit.frame.maxX, host.frame.minX - 0.5)
        XCTAssertEqual(c.window?.contentView?.descendants(ofType: SessionDetailView.self).count, 1)
        XCTAssertTrue(detail.besideShown)
        // Selecting the session in the list keeps it beside the editor.
        c.agentsPanel?.select(s.id)
        XCTAssertNotNil(c.conversationBesideHost)
        // A review brings it back to the centre, and the draft is still there.
        c.showAgentReview(s.id)
        XCTAssertNil(c.conversationBesideHost)
        XCTAssertTrue(c.conversationVisible)
        XCTAssertEqual(detail.composerText, "half a thought")
        XCTAssertFalse(detail.besideShown)
        // The header button goes beside and back.
        c.showTool(.project)
        detail.besideButtonForTesting.performClick(nil)
        XCTAssertNotNil(c.conversationBesideHost)
        detail.besideButtonForTesting.performClick(nil)
        XCTAssertNil(c.conversationBesideHost)
        XCTAssertTrue(c.conversationVisible)
        XCTAssertEqual(c.leftTool, .agents)
        // Leaving for good: the plugin closing takes the column away with it.
        c.showTool(.project)
        c.showConversationBesideEditor()
        c.leaveConversationBeside()
        XCTAssertNil(c.conversationBesideHost)
        XCTAssertFalse(c.editorSplit.isHidden)
        XCTAssertTrue(detail.superview?.isDescendant(of: c.workspace) ?? false)
    }

    func testReviewFromAnotherToolOpensAgents() throws {
        let s = session("Busy")
        let c = try controller([s])
        c.showTool(.project)
        c.showAgentReview(s.id)
        XCTAssertEqual(c.leftTool, .agents)
        XCTAssertEqual(c.agentsPanel?.selectedSessionID, s.id)
        XCTAssertTrue(c.agentReview?.isDescendant(of: c.conversationReviewSplit) ?? false)
    }

    func testSourcesAndListModePersistPerProject() throws {
        let c1 = try controller()
        let p1 = try XCTUnwrap(c1.makeAgentsPanel())
        let menu = p1.sourcesMenuForTesting
        menu.performActionForItem(at: try XCTUnwrap(menu.items.firstIndex { $0.title == "Recipes" }))
        p1.listModeControlForTesting.select(1)
        let c2 = try controller()
        let p2 = try XCTUnwrap(c2.makeAgentsPanel())
        XCTAssertEqual(p2.sources, [.mine, .workflows])
        XCTAssertEqual(p2.listMode, .history)
    }

    func testTerminalOpensInSelectedWorktreeSession() throws {
        let s = session("Busy")
        let c = try controller([s])
        XCTAssertNil(c.agentTerminalPath(), "no session shown")
        c.focusAgentSession(s.id)
        XCTAssertEqual(c.agentTerminalPath(), root + "/wt")
        c.showTool(.project)
        XCTAssertNil(c.agentTerminalPath(), "Agents is closed")
        XCTAssertFalse(c.conversationVisible)
        XCTAssertFalse(c.editorSplit.isHidden)
    }

    func testSwitchToWorktreeKeepsTheConversation() throws {
        let s = session("Busy")
        let c = try controller([s])
        c.switchToWorktree(path: root)
        c.focusAgentSession(s.id)
        let detail = try XCTUnwrap(c.agentsPanel?.detailView)
        let button = try XCTUnwrap(detail.shownWorktreeButton)
        XCTAssertEqual(detail.shownWorktreeText, "Switch to Worktree")
        button.performClick(nil)
        XCTAssertEqual(c.current.path, root + "/wt")
        XCTAssertTrue(c.conversationVisible, "the conversation stays")
        XCTAssertEqual(c.leftTool, .agents)
        XCTAssertNil(c.activeTool, "a closed terminal stays closed")
        XCTAssertEqual(detail.shownWorktreeText, "Current Worktree")
        c.switchToWorktree(path: root)
        XCTAssertEqual(detail.shownWorktreeText, "Switch to Worktree", "follows a switch made elsewhere")
    }

    func testSwitchToWorktreeMovesAnOpenTerminal() throws {
        let s = session("Busy")
        let c = try controller([s])
        c.switchToWorktree(path: root)
        c.showTool(.terminal)
        XCTAssertEqual(c.terminalPanel.sessionCount(for: root), 1)
        c.focusAgentSession(s.id)
        c.agentsPanel?.onOpenWorktree?(s.worktreePath)
        XCTAssertEqual(c.terminalPanel.sessionCount(for: root + "/wt"), 1)
        XCTAssertEqual(c.terminalPanel.sessionCount(for: root), 1, "the other worktree's terminal stays")
    }

    func testRemovingTheCurrentWorktreeGoesBackToTheProject() throws {
        let s = session("Busy")
        let c = try controller([s])
        c.switchToWorktree(path: root)
        c.goToWorktree(s.worktreePath)
        c.agentSessionChanged(s.id)
        XCTAssertEqual(c.current.path, root + "/wt", "it is still there")
        try FileManager.default.removeItem(atPath: root + "/wt")
        c.agentSessionChanged(s.id)
        XCTAssertEqual(c.current.path, root)
        c.goToWorktree(s.worktreePath)
        XCTAssertEqual(c.current.path, root, "a removed worktree is not switched to")
    }

    func testAskAgentOpensAgentsWithTheChipAndSendsNothing() throws {
        let a = session("Fix rounding")
        let c = try controller([a])
        c.switchToWorktree(path: root)
        let file = root + "/Cart.php"
        try "<?php\nfunction total() {}\n".write(toFile: file, atomically: true, encoding: .utf8)
        c.focusAgentSession(a.id)
        c.openFile(file)
        var sent = false
        c.agentsPanel?.onSendMessage = { _ in sent = true }
        c.fixWithAgent(nil)
        XCTAssertEqual(c.leftTool, .agents)
        XCTAssertTrue(c.conversationVisible)
        XCTAssertEqual(c.agentsPanel?.detailView.pendingAttachmentNames, ["Cart.php"])
        XCTAssertEqual(c.agentsPanel?.detailView.composerText, "Fix ")
        XCTAssertFalse(sent)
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

    func testStartAgentMenuItemsNameTheAgentNotAWorktree() throws {
        let titles = MainMenu.build().items.compactMap { $0.submenu }.flatMap(\.items).map(\.title)
        XCTAssertTrue(titles.contains("Start Claude Code…"))
        XCTAssertTrue(titles.contains("Start Codex…"))
        XCTAssertFalse(titles.contains { $0.hasSuffix("in Worktree…") }, "drafts default to the current checkout")
    }

    // MARK: Toolbar's New Session

    /// A window whose project is a git repository, with the toolbar's New Session control in place: its primary
    /// button, which the agent picker and the draft popover hang off. The window is shown, as a popover anchored to a
    /// toolbar view only opens over a window that is on screen.
    private func toolbarController() async throws -> (ProjectWindowController, NSButton) {
        let c = try controller()
        c.switchToWorktree(path: root)
        _ = try await Shell.output("git", ["init", "-b", "main"], cwd: root)
        let repo = await GitRepository.discover(path: root)
        c.repository = try XCTUnwrap(repo)
        c.syncNewSessionToolbarItem()
        c.window?.makeKeyAndOrderFront(nil)
        try await Task.sleep(nanoseconds: 50_000_000)
        let view = try XCTUnwrap(c.topBar.view(for: ProjectWindowController.newSessionItemID))
        return (c, try XCTUnwrap((view as? NSStackView)?.arrangedSubviews.first as? NSButton))
    }

    /// A popover closes with an animation and reports `isShown` until it ends: wait for it (2 s at most).
    private func waitUntilClosed(_ popover: NSPopover, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<40 where popover.isShown { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertFalse(popover.isShown, "the popover closed", file: file, line: line)
    }

    /// An agent that is not the default one, so a preselected choice cannot be the default by accident.
    private func otherAgent(_ c: ProjectWindowController) throws -> AgentProfile {
        let profiles = c.settings.effectiveAgentProfiles
        return try XCTUnwrap(profiles.first { $0.id != c.settings.defaultAgentProfileID } ?? profiles.first)
    }

    func testToolbarNewSessionOpensTheAgentPicker() async throws {
        let (c, primary) = try await toolbarController()
        XCTAssertEqual(primary.action, #selector(ProjectWindowController.showNewSessionMenu(_:)),
                       "the primary click picks the agent; it does not open a draft straight away")
        XCTAssertNil(c.toolbarSessionPopover, "nothing opens until an agent is chosen")
    }

    func testToolbarDraftPreselectsTheChosenAgentAndTheCurrentCheckout() async throws {
        let (c, primary) = try await toolbarController()
        let agent = try otherAgent(c)
        c.presentToolbarSessionDraft(profileID: agent.id, anchor: primary)
        let popover = try XCTUnwrap(c.toolbarSessionPopover)
        XCTAssertTrue(popover.isShown)
        let draft = try XCTUnwrap(popover.contentViewController?.view as? NewSessionDraftView)
        XCTAssertEqual(draft.selectedProfile?.id, agent.id)
        XCTAssertEqual(draft.request?.root, root)
        XCTAssertFalse(draft.whereIsIsolated, "nothing else is working in this checkout")
        popover.performClose(nil)
    }

    /// Composing in the popover keeps the editor and the tool that were on screen.
    func testToolbarDraftLeavesTheEditorAndToolAlone() async throws {
        let (c, primary) = try await toolbarController()
        let file = root + "/Cart.php"
        try "<?php\nfunction total() {}\n".write(toFile: file, atomically: true, encoding: .utf8)
        c.openFile(file)
        let tool = c.leftTool
        c.presentToolbarSessionDraft(profileID: try otherAgent(c).id, anchor: primary)
        XCTAssertEqual(c.leftTool, tool)
        XCTAssertFalse(c.editorSplit.isHidden)
        XCTAssertFalse(c.conversationVisible)
        XCTAssertFalse(c.agentsPanel?.hasDraft ?? false, "the draft is in the popover, not in the Agents panel")
        let draft = try XCTUnwrap(c.toolbarSessionPopover?.contentViewController?.view as? NewSessionDraftView)
        XCTAssertEqual(draft.chipsForTesting.suggestionTitles, ["Cart.php"], "the editor's file is offered, not attached")
        XCTAssertEqual(draft.attachmentLabels, [])
        c.toolbarSessionPopover?.performClose(nil)
    }

    /// A popover closed by a click elsewhere keeps its views in its window: the microphone must not stay live behind it.
    func testClosingTheToolbarDraftStopsDictation() async throws {
        @MainActor final class Engine: DictationEngine {
            var stops = 0
            var onEvent: (@MainActor (DictationEvent) -> Void)?
            func start(onEvent: @escaping @MainActor (DictationEvent) -> Void) { self.onEvent = onEvent }
            func stop() { stops += 1 }
        }
        let engine = Engine()
        let saved = DictationController.shared
        DictationController.shared = DictationController(engine: engine, isAvailable: { true })
        defer { DictationController.shared = saved }
        let (c, primary) = try await toolbarController()
        c.presentToolbarSessionDraft(profileID: try otherAgent(c).id, anchor: primary)
        let popover = try XCTUnwrap(c.toolbarSessionPopover)
        let draft = try XCTUnwrap(popover.contentViewController?.view as? NewSessionDraftView)
        try XCTUnwrap(draft.dictationButtonForTesting).click()
        engine.onEvent?(.started)
        XCTAssertEqual(DictationController.shared.state(for: try XCTUnwrap(draft.dictationButtonForTesting)), .listening)
        popover.performClose(nil)
        try await waitUntilClosed(popover)
        XCTAssertEqual(engine.stops, 1)
    }

    func testDismissingTheToolbarDraftStartsNothing() async throws {
        let (c, primary) = try await toolbarController()
        c.startRequestsForTesting = []
        c.presentToolbarSessionDraft(profileID: try otherAgent(c).id, anchor: primary)
        let popover = try XCTUnwrap(c.toolbarSessionPopover)
        let draft = try XCTUnwrap(popover.contentViewController?.view as? NewSessionDraftView)
        draft.pressEscape()
        try await waitUntilClosed(popover)
        XCTAssertEqual(c.startRequestsForTesting?.count, 0)
    }

    func testSendingTheToolbarDraftStartsOneSession() async throws {
        let (c, primary) = try await toolbarController()
        let agent = try otherAgent(c)
        c.startRequestsForTesting = []
        c.presentToolbarSessionDraft(profileID: agent.id, anchor: primary)
        let popover = try XCTUnwrap(c.toolbarSessionPopover)
        let draft = try XCTUnwrap(popover.contentViewController?.view as? NewSessionDraftView)
        draft.isInstalled = { _ in true }
        draft.promptText = "Fix the rounding"
        draft.clickSend()
        draft.clickSend()   // ⌘↩ again while it closes
        XCTAssertEqual(c.startRequestsForTesting?.count, 1)
        XCTAssertEqual(c.startRequestsForTesting?.first?.prompt, "Fix the rounding")
        XCTAssertEqual(c.startRequestsForTesting?.first?.profileID, agent.id)
        try await waitUntilClosed(popover)
    }

    /// Writes window snapshots under Dark Roast when MOKA_SNAPSHOT_DIR is set: the list with a conversation and its
    /// details, History, and the review beside the conversation.
    func testSnapshotsUnderDarkRoast() throws {
        try RoastTestTheme.with(dark: true, roast: true) {
            var seeds: [AgentSessionRecord] = []
            let day: TimeInterval = 24 * 3600
            for (title, status, ago) in [("Fix rounding in Cart totals", SessionStatus.idle, 120.0),
                                         ("Rename DTOs to readonly classes", .done, 3600),
                                         ("Why is /orders slow?", .failed, 5 * 3600),
                                         ("Export orders CSV", .done, 2 * day),
                                         ("Paginate the orders API", .done, 6 * day)] as [(String, SessionStatus, TimeInterval)] {
                var r = session(title)
                r.status = status
                r.lastActivity = Date().addingTimeInterval(-ago)
                seeds.append(r)
            }
            let c = try controller(seeds)
            let content = try XCTUnwrap(c.window?.contentView)
            let size = NSSize(width: 1400, height: 860)
            c.window?.setContentSize(size)
            c.focusAgentSession(seeds[0].id)
            settle(content)
            ViewSnapshot.write(content, size: size, dark: true, name: "agents-recent")
            c.agentsPanel?.listMode = .history
            settle(content)
            ViewSnapshot.write(content, size: size, dark: true, name: "agents-history")
            c.agentsPanel?.listMode = .recent
            c.agentsPanel?.detailView.reviewButton.performClick(nil)
            settle(content)
            ViewSnapshot.write(content, size: size, dark: true, name: "agents-review")
        }
    }

    /// Writes the editor with the conversation beside it (the Folio II reference scene) under Light and Dark Roast
    /// when MOKA_SNAPSHOT_DIR is set.
    func testSnapshotsBesideEditor() throws {
        guard ProcessInfo.processInfo.environment["MOKA_SNAPSHOT_DIR"] != nil else { return }
        for dark in [false, true] {
            try RoastTestTheme.with(dark: dark, roast: true) {
                var r = AgentSessionRecord(title: "Fix invoice rounding", profileID: "codex", worktreePath: root + "/wt", branch: "agent/fix-invoice-rounding",
                                           baseBranch: "main", status: .idle)
                r.lastActivity = Date().addingTimeInterval(-120)
                let wt = root + "/wt"
                func tool(_ id: String, _ title: String, _ kind: String, diff: (String, String?, String)? = nil, text: String? = nil) -> TranscriptEvent {
                    var u: [String: Any] = ["sessionUpdate": "tool_call", "toolCallId": id, "title": title, "kind": kind, "status": "completed"]
                    if let d = diff { var x: [String: Any] = ["type": "diff", "path": wt + "/" + d.0, "newText": d.2]; if let o = d.1 { x["oldText"] = o }; u["content"] = [x] }
                    if let text { u["content"] = [["type": "content", "content": ["type": "text", "text": text]]] }
                    return .update(u)
                }
                let old = (1...6).map { "line \($0)" }.joined(separator: "\n") + "\n"
                let new = (1...2).map { "line \($0)" }.joined(separator: "\n") + "\n" + (1...8).map { "new \($0)" }.joined(separator: "\n") + "\n"
                let events: [TranscriptEvent] = [
                    .user(text: "Fix invoice rounding and check that credit notes still balance.", attachments: []),
                    tool("e1", "Edit app/Billing/InvoiceTotals.php", "edit", diff: ("app/Billing/InvoiceTotals.php", old, new)),
                    tool("e2", "Edit tests/InvoiceTest.php", "edit", diff: ("tests/InvoiceTest.php", "", (1...23).map { "t\($0)" }.joined(separator: "\n") + "\n")),
                    tool("b1", "php artisan test --filter=InvoiceTest", "execute", text: "12 passed · 28 assertions"),
                    .update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text":
                        "I moved rounding to the final sum. The 37-line invoice now matches the tax return, and its credit note cancels it out exactly."]]),
                ]
                let c = try controller([r], transcripts: [r.id: events])
                let content = try XCTUnwrap(c.window?.contentView)
                let size = NSSize(width: 1280, height: 716)
                c.window?.setContentSize(size)
                let php = "<?php\n\nnamespace App\\Billing;\n\nfinal class InvoiceTotals\n{\n    public function total(array $lines): Money\n    {\n        $sum = array_sum(array_map(fn ($l) => $l->net(), $lines));\n        return Money::of($sum)->rounded();\n    }\n}\n"
                try php.write(toFile: root + "/InvoiceTotals.php", atomically: true, encoding: .utf8)
                c.focusAgentSession(r.id)
                c.switchToWorktree(path: root)
                c.showTool(.project)
                c.openFile(root + "/InvoiceTotals.php")
                c.showConversationBesideEditor()
                settle(content)
                ViewSnapshot.write(content, size: size, dark: dark, name: "agents-beside-\(dark ? "dark" : "light")")
                c.focusAgentSession(r.id)
                settle(content)
                ViewSnapshot.write(content, size: size, dark: dark, name: "agents-centre-\(dark ? "dark" : "light")")
            }
        }
    }

    private func settle(_ v: NSView) {
        for _ in 0..<4 {
            v.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
    }
}

private extension NSView {
    func descendants<T: NSView>(ofType: T.Type) -> [T] {
        subviews.flatMap { v -> [T] in ((v as? T).map { [$0] } ?? []) + v.descendants(ofType: T.self) }
    }
}
