import AppKit
import MokaCore
import MokaEditor
import MokaLSP
import MokaIndex
import MokaGit
import MokaGitUI
import MokaTerminal
import MokaDatabase
import MokaDebug
import MokaReview
import MokaAgents
import MokaCodeReview
import MokaTasks
import MokaWorkflows
import MokaContainers

/// One window per project. A project is a folder; if it is a git repository, all of its worktrees
/// are views inside this same window (switch with ⌃⌘T or the title bar button).
@MainActor
final class ProjectWindowController: NSWindowController, NSWindowDelegate, NSSplitViewDelegate, FileTreeDelegate, NSToolbarDelegate {
    let project: ProjectRecord
    var onClose: (() -> Void)?

    // State
    var state: ProjectState
    var projectSettings: ProjectSettings
    var repository: GitRepository?
    var worktrees: [Worktree] = []
    /// Set by `shutdown`; the async bootstrap checks it so a closed window never starts workflows or agents.
    private(set) var didShutdown = false
    /// The question whether to save is on screen. It takes the focus, which would save before the answer.
    private(set) var isAskingToSave = false
    var contexts: [String: WorktreeContext] = [:]
    var current: WorktreeContext!
    let environment: AppEnvironment
    var settings: AppSettings { environment.settings }

    // Views
    let fileTree = FileTreeView()
    /// The tab strip and editor of each pane; `editorArea` is the one the user works in.
    var editorAreas: [Int: EditorArea] = [:]
    /// Language servers being installed, by executable (MissingServer.swift).
    var serverWaits: [String: Task<Void, Never>] = [:]
    var editorArea: EditorArea { editorArea(forPane: current?.panes.focused ?? 0) }
    let workspace = NSView()
    /// Shown above the editor while a review worktree is the active one.
    let reviewBanner = ReviewBannerView()
    var reviewBannerHeight: NSLayoutConstraint!
    /// Islands: the space between the banner and the editor, so the banner is a surface of its own (0 otherwise).
    var reviewBannerGap: NSLayoutConstraint!
    /// The worktree to return to when leaving a review worktree.
    var reviewReturnPath: String?
    /// The review view shown inside the editor area; it is the default view of a review file.
    var reviewCodeView: ReviewCodeView?
    /// How a review file is shown: the unified diff, the side-by-side diff, or the plain editor.
    var reviewViewMode: ReviewViewMode = .unified
    /// The centre (editor or conversation) beside a session's details or review.
    let conversationReviewSplit = PaneSplitView(sideBySide: true, position: .fraction(0.5))
    let editorSplit = PaneTreeView()
    let statusBar = StatusBar()
    /// leftDock | center | rightDock
    let mainSplit = ThemedSplitView()
    /// center: editors over the bottom dock
    let rightSplit = ThemedSplitView()
    let leftDock = ToolDock(anchor: .left)
    lazy var leftPanelButton: FolioBarButton = {
        let b = FolioBarButton(folio: "panel", tip: "Show Left Panel")
        b.target = self; b.action = #selector(toggleLeftPanel(_:))
        return b
    }()
    /// Folio II top bar: "<surface> › <context>".
    let toolbarCrumb = FolioCrumb()
    /// Folio II 49 pt top bar, drawn in the content under the transparent title bar.
    let topBar = FolioTopBar()
    let rightDock = ToolDock(anchor: .right)
    let bottomDock = ToolDock(anchor: .bottom)
    var bottomContainer: NSView { bottomDock }
    /// Folio II: one tool column on the left. Right-docked tools (Database, Containers) sit in its lower group and
    /// still open in the right dock; Settings closes the column.
    let leftStripe = ToolStripe(top: [.workflows, .agents, .taskManager, .project, .git, .review],
                                bottom: [.database, .containers, .terminal, .tests, .debug, .problems, .find], edge: .minX)
    /// Kept for the calls that address the old right column; it is never shown.
    let rightStripe = ToolStripe(top: [], bottom: [], edge: .maxX)
    /// The main surface: the editor or tool content over the bottom dock, with the status bar at its foot, in one
    /// rounded paper island.
    let mainSurface = ThemedView()
    private var structureTask: Task<Void, Never>?
    private weak var structureDocument: Document?
    var terminalPanel: TerminalPanel!
    // Opening the file links of agents (AgentFileLinks.swift).
    /// What the last file link had to say (the file was not found, or is another version); nil when it just opened.
    var linkNotice: String?
    /// Lets the user pick between the files a shortened path can mean; nil shows a menu at the mouse.
    var chooseLinkedFile: (([String], @escaping (String) -> Void) -> Void)?
    /// Shows a folder, an app or another item Moka does not open.
    var revealLinkedItem: (String) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: $0)]) }
    let findPanel = ResultsPanel()
    let problemsPanel = ResultsPanel()
    var gitPanel: GitToolWindow?
    var databasePanel: DatabasePanel?
    /// The project's connections store, created once and shared by the database panel, its window and Search Everywhere.
    lazy var projectDatabaseStore = ConnectionStore(fileURL: databaseStoreURL)
    /// Created the first time Containers is shown; nil while the Kubernetes & Docker plugin is off.
    var containersPanel: ContainersPanel?
    /// Runs kubectl and docker for the Containers panel.
    var containersRunner: CommandRunner = ProcessRunner.shared
    /// Created lazily the first time the Agents tool or a new session is used (never when the plugin is disabled).
    var agentManager: SessionManager?
    var sessionInspector: SessionInspectorView?
    var agentReview: ReviewChangesView?
    /// A Git diff shown over the editor (see GitDiffInEditor.swift); nil when the editor shows.
    var gitDiffPreview: GitDiffPreview?
    /// Looks at the conflicts of a file again after typing in it.
    var conflictTask: Task<Void, Never>?
    /// Called with the new session's id when the open draft is sent (a task links itself to the session).
    var draftOnCreated: ((UUID) -> Void)?
    var agentsPanel: AgentsPanel?
    /// The toolbar's new-session draft popover: one per window, replaced when another agent is picked.
    var toolbarSessionPopover: NSPopover?
    /// Test hook: when set, a draft's Send records its request here instead of starting a session.
    var startRequestsForTesting: [NewSessionRequest]?
    /// The pending push of the editor's selection to the Agents composers (selection changes are debounced).
    var agentSuggestionsWork: DispatchWorkItem?
    private var boardVisible: Bool { mainSplit.isHidden && taskManagerController?.panel.superview != nil }
    /// The Workflows tool with an editor beside it: the split, the editor and its pane.
    let workflowSplit: PaneSplitView = {
        let split = PaneSplitView(sideBySide: true, position: .fraction(0.5))
        split.minimums = (420, 240)
        split.remember(as: "recipes.editor")
        return split
    }()
    private let workflowEditor = EditorArea()
    private let workflowEditorPane = NSView()
    /// The files open beside Workflows.
    var sideFiles: Set<String> = []
    private var previousSideContext: (worktree: String, document: String?)?
    /// The review panel while it takes the place of the whole split.
    private var reviewWorkspaceView: NSView?
    private var workspaceDockSizes: (left: CGFloat, right: CGFloat, bottom: CGFloat)?
    private var workspaceTool: StatusBar.Tool? {
        if reviewWorkspaceView != nil { return .review }
        if workflowSplit.superview != nil { return .workflows }
        return boardVisible ? .taskManager : nil
    }
    var taskManagerController: TaskManagerController?
    var jiraTaskProvider: (any TaskProvider)?
    var agentObserver: SessionManager.ObserverToken?
    var agentStatuses: [UUID: SessionStatus] = [:]
    /// How each session was last seen finished, so only a new finish moves its task.
    /// Each session's task milestone as last seen: the task moves only when it changes.
    var agentMilestones: [UUID: TaskMilestone?] = [:]
    lazy var agentChangeThrottle = SessionChangeThrottle { [weak self] id in self?.refreshAgentActivity(id) }
    var debugSession: DebugSession?
    var debugPanel: DebugPanel?
    /// Tool shown in the bottom dock (left/right docks have their own).
    var activeTool: StatusBar.Tool?
    var leftTool: StatusBar.Tool?
    var rightTool: StatusBar.Tool?
    var rightDockWidth: CGFloat = 420
    var savedToolLayout: [StatusBar.Tool]?
    let palette = PaletteController()
    let worktreeButton = NSButton(title: "", target: nil, action: nil)
    let projectButton = NSButton(title: "", target: nil, action: nil)
    let runConfigPopup = FlatPopUpButton(frame: .zero, pullsDown: false)

    // Background machinery
    var watcher: FileWatcher?
    private var rescanTask: Task<Void, Never>?
    var gitRefreshTask: Task<Void, Never>?
    private(set) var gitRefreshCount = 0
    var projectSearchTask: Task<Void, Never>?
    /// Looking for what names a file that is to be renamed.
    var renameTask: Task<Void, Never>?
    var saveStateTask: Task<Void, Never>?
    var changeTasks: [String: Task<Void, Never>] = [:]
    var lintTasks: [String: Task<Void, Never>] = [:]
    var analysisTasks: [String: Task<Void, Never>] = [:]
    var shiftTracker = DoubleShiftTracker()
    var keyMonitor: Any?
    var settingsObserver: Any?
    var appearanceObserver: NSKeyValueObservation?
    var themeObserver: Any?
    var islandLayout: IslandLayout?
    var vibrancy: WindowVibrancy?
    var lastRunCommand: String?
    var httpWindows: [NSWindow] = []
    var testResultsPanel: TestResultsPanel?
    var reviewPanel: CodeReviewPanel?
    var agentCenter = AgentCenter.shared
    /// Polls the project's open pull/merge requests (created with the session manager).
    var prWatcher: PRWatcher?
    /// Tests: the forge the watcher asks instead of detecting one from the project's remote.
    var prBackendOverride: ReviewBackend?
    /// Answers alerts the app would show for the workflow tool (tests).
    var alertResponder: ((NSAlert) -> NSApplication.ModalResponse)?
    var prObservers: [NSObjectProtocol] = []
    var notifiedAgentPermissions: [UUID: Set<UUID>] = [:]
    /// Each run's status when last seen, to notify on a change only (seeded when the window starts observing the runner,
    /// so runs restored by a relaunch or a reload do not notify again).
    var workflowStatuses: [UUID: RunStatus] = [:]
    /// Step sessions that came to need the user while their run was working: their own banner announces the run's
    /// "waiting" state, so the run posts none for it. Consumed by the run's next status change.
    var workflowAnnouncedWaits: Set<UUID> = []
    /// Replaces Settings' agent notifications switch (tests).
    var agentNotificationsOverride: Bool?
    /// Replaces presenting the launch sheet (tests).
    var workflowLaunchPresenter: ((LaunchSheet) -> Void)?
    /// Called with a run's id once a launch started it (tests).
    var onWorkflowLaunched: ((UUID) -> Void)?
    /// Workflows plugin: created at window setup while the plugin is on (for the stripe badge), dropped when it is
    /// turned off.
    var workflowRunner: WorkflowRunner?
    var workflowLibrary: WorkflowLibrary?
    var workflowGit: WorkflowGit?
    var workflowsPanel: WorkflowsPanel?
    var workflowObserver: MokaWorkflows.ObserverToken?
    /// Mirrors a run's anchor session finish (merged, merge request, discarded) into the run.
    var workflowSessionObserver: SessionManager.ObserverToken?
    var testProcess: Process?
    var lastTestRun: (file: String?, filter: String?, python: Bool)?
    var autoSaveObserver: Any?
    var idleSaveTasks: [String: Task<Void, Never>] = [:]
    var blameCache: [String: [Int: BlameLine]] = [:]
    /// Latest blame request per file; older results are dropped.
    var blameGeneration: [String: Int] = [:]
    var blameTasks: [String: Task<Void, Never>] = [:]
    /// The blame running for each file; an edit stops it, as its answer would be for older text.
    var blameRuns: [String: Task<Void, Never>] = [:]
    /// Editor line count of the text each cached blame was made for; an edit that changes it makes the blame stale.
    var blameLineCount: [String: Int] = [:]
    /// Files whose cached blame no longer lines up with the buffer: no annotations or status until the next blame.
    var blameStale: Set<String> = []

    init(project: ProjectRecord, environment: AppEnvironment? = nil) {
        let environment = environment ?? .shared
        self.environment = environment
        self.project = project
        self.state = environment.store.loadState(for: project)
        self.projectSettings = environment.store.loadProjectSettings(root: project.rootPath)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 900),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = project.name
        window.minSize = NSSize(width: 700, height: 420)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        super.init(window: window)
        window.delegate = self
        buildLayout()
        updateAgentsStripe()
        FileDiffView.editorSettings = settings
        codeReviewSettingsChanged()
        workflowsSettingsChanged()
        startFollowingPullRequests()
        if let frame = state.windowFrame { window.setFrame(NSRectFromString(frame), display: false) } else { window.center() }
        window.setFrameAutosaveName("")
        installMonitors()
        installAutoSave()
        bootstrapTask = Task { await self.bootstrap() }
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Layout

    private func buildLayout() {
        guard let window else { return }
        // One identifier per window: AppKit keeps toolbars that share an identifier in sync across windows, but these
        // show per-project items (New Session ▾ only in a git repository with Agents on). Shared, inserting an item
        // here also inserted it into another window that already had it, raising NSInternalInconsistencyException.
        // Folio II draws its own 49 pt top bar in the content (`topBar`): macOS 26 would wrap toolbar items in glass
        // capsules. An empty unified toolbar keeps the tall title bar so the traffic lights sit centred beside it.
        let toolbar = NSToolbar(identifier: "MokaMainToolbar-" + UUID().uuidString)
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.showsBaselineSeparator = false
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
        window.titlebarSeparatorStyle = .none
        window.backgroundColor = ChromeTheme.current().panel

        terminalPanel = TerminalPanel(shell: settings.terminalShell, font: environment.terminalFont)
        terminalPanel.onRequestHide = { [weak self] in self?.setBottomTool(nil) }

        let content = ThemedView()
        window.contentView = content

        mainSplit.isVertical = true
        mainSplit.dividerStyle = .thin
        mainSplit.delegate = self
        rightSplit.isVertical = false
        rightSplit.dividerStyle = .thin
        rightSplit.delegate = self

        fileTree.delegate = self
        editorSplit.viewForPane = { [weak self] pane in self?.editorArea(forPane: pane) ?? NSView() }
        editorSplit.onFractionChange = { [weak self] path, fraction in
            self?.current.panes.setFraction(fraction, at: path)
            self?.scheduleStateSave()
        }
        editorSplit.show(PaneTree())
        editorSplit.translatesAutoresizingMaskIntoConstraints = false
        workspace.addSubview(editorSplit)
        reviewBanner.translatesAutoresizingMaskIntoConstraints = false
        reviewBanner.isHidden = true
        reviewBanner.onBack = { [weak self] in self?.leaveReviewWorktree() }
        reviewBanner.onNavigate = { [weak self] direction in self?.reviewPanel?.navigate(direction) }
        reviewBanner.onMode = { [weak self] mode in
            self?.reviewViewMode = mode
            self?.syncReviewCompare()
            self?.updateReviewBanner()
        }
        workspace.addSubview(reviewBanner)
        reviewBannerHeight = reviewBanner.heightAnchor.constraint(equalToConstant: 0)
        reviewBannerGap = editorSplit.topAnchor.constraint(equalTo: reviewBanner.bottomAnchor)
        NSLayoutConstraint.activate([
            reviewBanner.topAnchor.constraint(equalTo: workspace.topAnchor),
            reviewBanner.leadingAnchor.constraint(equalTo: workspace.leadingAnchor),
            reviewBanner.trailingAnchor.constraint(equalTo: workspace.trailingAnchor),
            reviewBannerHeight,
            reviewBannerGap,
            editorSplit.leadingAnchor.constraint(equalTo: workspace.leadingAnchor),
            editorSplit.trailingAnchor.constraint(equalTo: workspace.trailingAnchor),
            editorSplit.bottomAnchor.constraint(equalTo: workspace.bottomAnchor),
        ])
        conversationReviewSplit.setPanes(workspace, nil)
        rightSplit.addArrangedSubview(conversationReviewSplit)
        rightSplit.addArrangedSubview(bottomDock)
        mainSurface.fill = { $0.editor }
        for v in [rightSplit, statusBar] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; mainSurface.addSubview(v) }
        NSLayoutConstraint.activate([
            rightSplit.topAnchor.constraint(equalTo: mainSurface.topAnchor),
            rightSplit.leadingAnchor.constraint(equalTo: mainSurface.leadingAnchor),
            rightSplit.trailingAnchor.constraint(equalTo: mainSurface.trailingAnchor),
            rightSplit.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            statusBar.leadingAnchor.constraint(equalTo: mainSurface.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: mainSurface.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: mainSurface.bottomAnchor),
        ])
        bottomDock.fill = { $0.editor }
        mainSplit.addArrangedSubview(leftDock)
        mainSplit.addArrangedSubview(mainSurface)
        mainSplit.addArrangedSubview(rightDock)
        mainSplit.setHoldingPriority(.defaultLow + 10, forSubviewAt: 0)
        mainSplit.setHoldingPriority(.defaultLow, forSubviewAt: 1)
        mainSplit.setHoldingPriority(.defaultLow + 10, forSubviewAt: 2)
        rightSplit.setHoldingPriority(.defaultLow + 10, forSubviewAt: 1)
        leftDock.isHidden = true
        rightDock.isHidden = true
        let savedWidth = UserDefaults.standard.double(forKey: rightDockWidthKey)
        if savedWidth > 100 { rightDockWidth = savedWidth }
        bottomDock.isHidden = true
        bottomDock.onSelectTool = { [weak self] in self?.setBottomTool($0) }
        for d in [rightDock, bottomDock] { let a = d; a.onHide = { [weak self, weak a] in
            guard let self, let t = a?.tool else { return }
            self.hideDock(t.anchor)
        } }
        leftStripe.onToggle = { [weak self] t in self?.toggleTool(t) }
        rightStripe.onToggle = { [weak self] t in self?.toggleTool(t) }
        leftStripe.addSettingsButton(target: NSApp.delegate, action: #selector(AppDelegate.showSettings(_:)))
        rightStripe.isHidden = true

        for v in [topBar, leftStripe, mainSplit] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(v) }
        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: content.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            topBar.bottomAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor),
        ])
        rebuildTopBar()
        // Folio II frame: 10 pt outer margins, the tool column flush with the left margin, 9 pt between surfaces.
        let splitTop = mainSplit.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor)
        let splitLeading = mainSplit.leadingAnchor.constraint(equalTo: leftStripe.trailingAnchor)
        let splitTrailing = mainSplit.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -1)
        let splitBottom = mainSplit.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -1)
        let stripeLeading = leftStripe.leadingAnchor.constraint(equalTo: content.leadingAnchor)
        let stripeBottom = leftStripe.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        NSLayoutConstraint.activate([
            leftStripe.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor),
            stripeLeading, stripeBottom,
            splitTop, splitLeading, splitTrailing, splitBottom,
        ])

        islandLayout = IslandLayout(backdrop: content, chrome: [leftStripe, rightStripe],
                                    splits: [mainSplit],
                                    toolIslands: [leftDock, rightDock],
                                    editorIslands: [mainSurface],
                                    edges: [(splitTop, 0), (splitLeading, 1), (splitTrailing, -1), (splitBottom, -1),
                                            (stripeLeading, 10.0 / 9.0), (stripeBottom, -1)])
        vibrancy = WindowVibrancy(window: window, content: content,
                                  translucent: [content, leftStripe, rightStripe])
        applyIslands()
        themeObserver = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyIslands() }
        }

        for (editor, pane) in [(workflowEditor, workflowEditorPane)] {
            let close = FlatButton(title: "Close Editor", style: .secondary, size: .small, target: self, action: #selector(closeSideEditor))
            for view in [close, editor] {
                view.translatesAutoresizingMaskIntoConstraints = false
                pane.addSubview(view)
            }
            NSLayoutConstraint.activate([
                close.topAnchor.constraint(equalTo: pane.topAnchor, constant: 6),
                close.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -8),
                editor.topAnchor.constraint(equalTo: close.bottomAnchor, constant: 6),
                editor.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
                editor.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
                editor.bottomAnchor.constraint(equalTo: pane.bottomAnchor),
            ])
            wireEditorArea(editor, pane: nil)
        }

        installNavigationAccessories()
        statusBar.onBranchClick = { [weak self] in self?.showWorktreeSwitcher(nil) }
        statusBar.onServerClick = { [weak self] in self?.showServerStatus() }

        findPanel.onOpen = { [weak self] p, l, c, len in self?.openFile(p, line: l, column: c, length: len) }
        findPanel.onReplace = { [weak self] in self?.replace($0) }
        findPanel.onUndoReplace = { [weak self] in self?.undoReplace($0) }
        findPanel.onSearch = { [weak self] q, cs, re in self?.runProjectSearch(q, caseSensitive: cs, regex: re) }
        problemsPanel.onOpen = findPanel.onOpen
        fileTree.onToggleStructure = { [weak self] in self?.showStructureTool(nil) }
        fileTree.structurePanel.onOpen = { [weak self] sym in
            self?.openFile(sym.location.path, line: sym.location.range.start.line, column: sym.location.range.start.character)
        }

        settingsObserver = NotificationCenter.default.addObserver(forName: .mokaSettingsChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.settingsChanged() }
        }
        appearanceObserver = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.terminalPanel.applyAppearance()
                self.applyIslands()
                self.window?.contentView?.needsDisplay = true
            }
        }
    }

    /// The painted Roast backdrop is built-in only and needs islands.
    static func roastForWindow(theme: Theme, style: ThemeStyle) -> RoastStyle? {
        style.islands ? RoastStyle.for(theme) : nil
    }

    /// Applies the active theme's islands style (with the Settings overrides) to this window.
    func applyIslands() {
        guard let window, let islandLayout else { return }
        let dark = window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let registry = ThemeRegistry.shared
        let style = registry.resolvedStyle(dark: dark, settings: environment.settings)
        let theme = registry.resolvedTheme(dark: dark)
        islandLayout.apply(style, theme: theme)
        let radius = style.islands ? CGFloat(style.cornerRadius) : 0
        // The conversation and the session review stand in for the editor and are created on demand like the details
        // sidebar, so they take the island radius here too.
        // Folio II: they live inside the main surface, which carries the rounding, so they stay square.
        (agentsPanel?.detailPane as? ThemedView)?.cornerRadius = 0
        agentReview?.cornerRadius = 0
        sessionInspector?.cornerRadius = 0
        // The workspace tools (Tasks, Recipes, Reviews) take the centre over the backdrop: islands of their own.
        let gap: CGFloat? = style.islands ? CGFloat(style.gap) : nil
        taskManagerController?.panel.cornerRadius = radius
        workflowSplit.gap = gap
        workflowsPanel?.applyIslands(radius: radius, gap: gap)
        reviewPanel?.applyIslands(radius: radius, gap: gap)
        reviewBanner.cornerRadius = 0
        reviewBanner.bottomBorder = !style.islands
        updateReviewBannerGap()
        let opaque = style.islands ? (style.windowBackground.flatMap(ThemeColor.parse) ?? theme.chromeTheme.panel) : theme.chromeTheme.panel
        vibrancy?.apply(style, opaqueBackground: opaque, roast: nil)   // Folio II: a matte frame, never the painted backdrop
    }

    private var didInitialLayout = false
    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        guard !didInitialLayout else { return }
        didInitialLayout = true
        window?.layoutIfNeeded()
        // Restore the sidebar after repository discovery.
        if state.terminalVisible { setBottomTool(.terminal) }
    }

    /// The left tool to show on open: the saved one, else the Project tree (never the agent conversation by default). nil = hidden.
    static func initialLeftTool(saved: String?, agentsAvailable: Bool, taskManagerAvailable: Bool = true,
                                workflowsAvailable: Bool = true) -> StatusBar.Tool? {
        if saved == "" { return nil }
        let tool = saved.flatMap(StatusBar.Tool.init(savedTitle:)) ?? .project
        if tool.anchor != .left { return .project }
        if tool == .agents && !agentsAvailable { return .project }
        if tool == .taskManager && !taskManagerAvailable { return .project }
        if tool == .workflows && !workflowsAvailable { return .project }
        return tool
    }

    var taskManagerEnabled: Bool {
        settings.isEnabled(.taskManager) && !projectSettings.disabledPlugins.contains(.taskManager)
    }

    var leftToolKey: String { "MokaWorkspaceLeftTool:\(project.id.uuidString)" }
    /// The right dock's tool while it is open ("" when closed), so it comes back on the next open.
    var rightToolKey: String { "MokaWorkspaceRightTool:\(project.id.uuidString)" }
    var rightDockWidthKey: String { "MokaWorkspaceRightWidth:\(project.id.uuidString)" }

    // MARK: Main toolbar (PhpStorm New UI: project · VCS · … · run configuration ▶ 🐞 ■ · search · settings)

    static let newTaskItemID = NSToolbarItem.Identifier("newTask")
    static let newSessionItemID = NSToolbarItem.Identifier("newSession")

    /// The window's real toolbar stays empty (see `buildLayout`); the items live in `topBar`.
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [] }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [] }

    /// The items the top bar shows, in order.
    var topBarItemIdentifiers: [NSToolbarItem.Identifier] {
        // Folio II: traffic lights · ‹ › · crumb … search · run · new session / task · terminal · right panel.
        // The project widget and the branch moved into the navigation panel; Settings closes the tool column.
        var items: [NSToolbarItem.Identifier] = [.init("history"), .init("crumb"), .flexibleSpace, .init("search"),
                                                 .init("runConfig"), .init("run"), .init("debug"), .init("stop")]
        if agentsEnabled && repository != nil { items.append(Self.newSessionItemID) }
        if taskManagerEnabled { items.append(Self.newTaskItemID) }
        return items + [.init("panels")]
    }

    private func toolbarButton(_ icon: ToolIcon, _ symbol: String, _ tip: String, _ action: Selector,
                               tint: ((ChromeTheme) -> NSColor)? = nil) -> NSButton {
        let b = FolioBarButton(icon: icon, tip: tip, iconSize: 18, tint: tint)
        b.target = self
        b.action = action
        return b
    }

    private func toolbarGroup(_ views: [NSView], spacing: CGFloat = 4) -> NSView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.spacing = spacing
        stack.alignment = .centerY
        return stack
    }

    /// A 1 pt vertical rule between top-bar groups.
    private func toolbarRule() -> NSView {
        let rule = ThemedView()
        rule.fill = { $0.hairline }
        rule.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([rule.widthAnchor.constraint(equalToConstant: 1), rule.heightAnchor.constraint(equalToConstant: 18)])
        return rule
    }

    /// The navigation panel's header (project badge, name, menu) and footer (branch and refresh).
    func installNavigationAccessories() {
        let header = FolioProjectHeader(name: project.name, target: self, action: #selector(showProjectMenu(_:)))
        worktreeButton.isBordered = false
        worktreeButton.font = UI.Font.ui(14)
        worktreeButton.image = FolioIcons.image("branch", size: 17)
        worktreeButton.imagePosition = .imageLeading
        worktreeButton.imageHugsTitle = true
        worktreeButton.alignment = .left
        worktreeButton.contentTintColor = UI.secondaryText
        worktreeButton.target = self
        worktreeButton.action = #selector(showWorktreeSwitcher(_:))
        worktreeButton.toolTip = "Branches & worktrees (⌃⌘T)"
        worktreeButton.lineBreakMode = .byTruncatingTail
        worktreeButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let refresh = FolioBarButton(folio: "refresh", tip: "Refresh Git status", side: 24, iconSize: 15)
        refresh.target = self; refresh.action = #selector(refreshGitStatusFromPanel(_:))
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let footer = NSStackView(views: [worktreeButton, spacer, refresh])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 6)
        footer.heightAnchor.constraint(equalToConstant: 30).isActive = true
        leftDock.setAccessories(top: header, bottom: footer)
    }

    @objc func refreshGitStatusFromPanel(_ sender: Any?) { refreshGitStatus() }

    @objc func toggleTerminalFromToolbar(_ sender: Any?) { toggleBottomTool(.terminal) }

    /// Shows or hides the right dock, bringing back the tool it last showed (Database when none).
    @objc func toggleRightPanelFromToolbar(_ sender: Any?) {
        if let tool = rightTool, !rightDock.isHidden { hideDock(tool.anchor); return }
        let saved = UserDefaults.standard.string(forKey: rightToolKey).flatMap(StatusBar.Tool.init(savedTitle:))
        toggleTool(saved.flatMap { $0.anchor == .right ? $0 : nil } ?? .database)
    }

    /// Updates the top bar's crumb: the surface in front, then the file or run it shows.
    func updateToolbarCrumb() {
        let front = workspaceTool ?? (conversationVisible ? .agents : nil)
        let surface = front?.rawValue ?? (current?.activeDocument != nil ? "Project" : (leftTool?.rawValue ?? "Project"))
        var parts = [surface]
        if let doc = current?.activeDocument, front == nil {
            let rel = relativePath(doc.path).split(separator: "/").map(String.init)
            if rel.count > 1 { parts.append(rel[rel.count - 2]) }
            parts.append(rel.last ?? doc.path)
        } else if front == nil {
            parts.append(project.name)
        }
        toolbarCrumb.set(parts)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        topBarItem(id)
    }

    /// Rebuilds the top bar from `topBarItemIdentifiers` (plugins and the repository add or remove items).
    func rebuildTopBar() {
        topBar.setItems(topBarItemIdentifiers.compactMap { id in
            if id == .flexibleSpace { return (id, nil) }
            return topBarItem(id).flatMap { item in item.view.map { (id, $0) } }
        })
    }

    func topBarItem(_ id: NSToolbarItem.Identifier) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        switch id.rawValue {
        case "history":
            item.label = "Navigation"
            item.autovalidates = false
            updateLeftPanelButton()
            let back = FolioBarButton(folio: "back", tip: "Back (\(MainMenu.shortcut(#selector(navigateBack(_:))) ?? "⌘["))")
            back.target = self; back.action = #selector(navigateBack(_:))
            let forward = FolioBarButton(folio: "next", tip: "Forward (\(MainMenu.shortcut(#selector(navigateForward(_:))) ?? "⌘]"))")
            forward.target = self; forward.action = #selector(navigateForward(_:))
            item.view = toolbarGroup([toolbarRule(), back, forward, leftPanelButton], spacing: 6)
        case "crumb":
            item.label = "Location"
            updateToolbarCrumb()
            item.view = toolbarCrumb
        case "panels":
            item.label = "Panels"
            let terminal = toolbarButton(.terminal, "apple.terminal", "Terminal (\(MainMenu.shortcut(#selector(toggleTerminal(_:))) ?? "⌥F12"))", #selector(toggleTerminalFromToolbar(_:)))
            let right = FolioBarButton(symbol: "sidebar.right", tip: "Toggle Right Panel", pointSize: 15)
            right.target = self; right.action = #selector(toggleRightPanelFromToolbar(_:))
            let settingsButton = toolbarButton(.settings, "gearshape", "Settings (⌘,)", #selector(AppDelegate.showSettings(_:)))
            settingsButton.target = NSApp.delegate
            settingsButton.isHidden = true   // reachable from the tool column; kept for the menu and tests
            item.view = toolbarGroup([toolbarRule(), terminal, right, settingsButton], spacing: 6)
        case "leftPanel":
            item.label = "Toggle Left Panel"
            item.autovalidates = false
            updateLeftPanelButton()
            // Leave room between the toggle and the project widget so the two don't read as one control.
            let holder = NSView()
            holder.translatesAutoresizingMaskIntoConstraints = false
            holder.addSubview(leftPanelButton)
            NSLayoutConstraint.activate([
                leftPanelButton.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
                leftPanelButton.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
                holder.trailingAnchor.constraint(equalTo: leftPanelButton.trailingAnchor, constant: 10),
                holder.heightAnchor.constraint(equalTo: leftPanelButton.heightAnchor),
            ])
            item.view = holder
        case "project":
            projectButton.title = project.name
            projectButton.font = UI.Font.ui(UI.Font.base, .semibold)
            projectButton.image = Self.projectBadge(project.name)
            projectButton.imagePosition = .imageLeading
            projectButton.isBordered = false
            projectButton.target = self
            projectButton.action = #selector(showProjectMenu(_:))
            projectButton.toolTip = "Recent projects"
            item.view = projectButton
        case "vcs":
            worktreeButton.isBordered = false
            worktreeButton.font = UI.Font.ui(UI.Font.base)
            worktreeButton.image = FolioIconButton.glyph("arrow.triangle.branch", size: 14)
            worktreeButton.imagePosition = .imageLeading
            worktreeButton.target = self
            worktreeButton.action = #selector(showWorktreeSwitcher(_:))
            worktreeButton.toolTip = "Branches & worktrees (⌃⌘T)"
            item.view = worktreeButton
        case "runConfig":
            runConfigPopup.removeAllItems()
            runConfigPopup.addItems(withTitles: ["Current File", "Test at Cursor", "Tests in File", "All Tests"])
            runConfigPopup.isBordered = false
            runConfigPopup.font = UI.Font.ui(13)
            runConfigPopup.toolTip = "Run configuration"
            item.view = runConfigPopup
        case "run": item.view = toolbarButton(.run, "play.fill", "Run (⌃R)", #selector(runSelectedConfiguration(_:)))
        case "debug": item.view = toolbarButton(.debug, "ladybug.fill", "Debug (⌃D)", #selector(debugCurrentFile(_:)))
        case "stop": item.view = toolbarButton(.stop, "stop.fill", "Stop", #selector(stopRunning(_:)))
        case "search": item.view = FolioSearchPill(shortcut: "⇧⇧", target: self, action: #selector(searchEverywhere(_:)))
        case "newSession": item.view = newSessionToolbarControl()
        case "newTask":
            let button = toolbarButton(.compose, "square.and.pencil", "New Task", #selector(newTask(_:)))
            button.setAccessibilityLabel("New Task")
            item.view = button
        case "settings":
            // The action lives on the app delegate, not this controller: target it directly so the click lands.
            let button = toolbarButton(.settings, "gearshape", "Settings (⌘,)", #selector(AppDelegate.showSettings(_:)))
            button.target = NSApp.delegate
            item.view = button
        default: return nil
        }
        return item
    }

    /// The Folio II project badge (first letter on the action colour), 20 pt for menus.
    static func projectBadge(_ name: String) -> NSImage {
        FolioBadge.image(name, side: 20, theme: ChromeTheme.current())
    }

    @objc func showProjectMenu(_ sender: Any?) {
        let menu = NSMenu()
        let delegate = NSApp.delegate as? AppDelegate
        for r in environment.store.recentProjects().prefix(12) {
            let item = ClosureMenuItem(r.name) { delegate?.openProject(path: r.rootPath) }
            item.image = Self.projectBadge(r.name)
            item.toolTip = r.rootPath
            item.state = r.rootPath == project.rootPath ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("Open…") { delegate?.openDocument(nil) })
        menu.addItem(ClosureMenuItem("Welcome Screen") { delegate?.showWelcome(nil) })
        menu.addItem(ClosureMenuItem("Close Project") { [weak self] in self?.window?.performClose(nil) })
        let anchor = (sender as? NSView).flatMap { $0.window != nil ? $0 : nil } ?? projectButton
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height + 4), in: anchor)
    }

    @objc func runSelectedConfiguration(_ sender: Any?) {
        switch runConfigPopup.indexOfSelectedItem {
        case 1: runTestAtCursor(sender)
        case 2: runTestFile(sender)
        case 3: runAllTests(sender)
        default: runCurrentFile(sender)
        }
    }

    @objc func stopRunning(_ sender: Any?) {
        if let p = testProcess { p.terminate(); return }
        debugSession?.stop()
        terminalPanel.send("\u{3}")
    }

    /// Adds or removes the toolbar's New Task button, which is shown only while the Task Manager plugin is on.
    func syncNewTaskToolbarItem() {
        if topBar.identifiers != topBarItemIdentifiers { rebuildTopBar() }
        guard let toolbar = window?.toolbar, !toolbar.items.isEmpty else { return }
        let index = toolbar.items.firstIndex { $0.itemIdentifier == Self.newTaskItemID }
        if taskManagerEnabled {
            guard index == nil else { return }
            let settings = toolbar.items.firstIndex { $0.itemIdentifier == .init("settings") } ?? toolbar.items.count
            toolbar.insertItem(withItemIdentifier: Self.newTaskItemID, at: settings)
        } else if let index {
            toolbar.removeItem(at: index)
        }
    }

    /// Adds or removes the toolbar's New Session ▾, shown while Agents is on in a git repository.
    func syncNewSessionToolbarItem() {
        if topBar.identifiers != topBarItemIdentifiers { rebuildTopBar() }
        guard let toolbar = window?.toolbar, !toolbar.items.isEmpty else { return }
        let index = toolbar.items.firstIndex { $0.itemIdentifier == Self.newSessionItemID }
        if agentsEnabled && repository != nil {
            guard index == nil else { return }
            let at = toolbar.items.firstIndex { $0.itemIdentifier == Self.newTaskItemID }
                ?? toolbar.items.firstIndex { $0.itemIdentifier == .init("settings") } ?? toolbar.items.count
            toolbar.insertItem(withItemIdentifier: Self.newSessionItemID, at: at)
        } else if let index {
            toolbar.removeItem(at: index)
        }
    }

    /// The New Session control's primary button, whichever half of the control was clicked: the picker and the draft
    /// popover both hang off it.
    private func newSessionAnchor(_ sender: Any?) -> NSView? {
        guard let view = sender as? NSView else { return nil }
        return (view.superview as? NSStackView)?.arrangedSubviews.first ?? view
    }

    /// Both toolbar controls open the agent picker; choosing an agent starts a draft popover.
    private func newSessionToolbarControl() -> NSView {
        let button = toolbarButton(.newSession, "plus.bubble", "New Agent Session (⌃⇧⌘N)", #selector(showNewSessionMenu(_:)))
        button.setAccessibilityLabel("New Agent Session")
        let chevron = NSButton(image: FolioIconButton.glyph("chevron.down", size: 10) ?? NSImage(), target: self, action: #selector(showNewSessionMenu(_:)))
        chevron.isBordered = false
        chevron.contentTintColor = UI.secondaryText
        chevron.toolTip = "New session with…"
        chevron.setAccessibilityLabel("Choose Agent")
        chevron.widthAnchor.constraint(equalToConstant: 14).isActive = true
        let stack = NSStackView(views: [button, chevron])
        stack.spacing = 0
        return stack
    }

    @objc func showNewSessionMenu(_ sender: Any?) {
        guard let anchor = newSessionAnchor(sender) else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let wanted = settings.defaultAgentProfileID
        for p in settings.effectiveAgentProfiles {
            let item = ClosureMenuItem(p.name) { [weak self, weak anchor] in
                // The popover waits for the menu's tracking to end.
                DispatchQueue.main.async { self?.presentToolbarSessionDraft(profileID: p.id, anchor: anchor) }
            }
            item.image = agentBadgeImage(provider: p.id, symbol: p.icon, muted: !p.isInstalled)
            item.isEnabled = p.isInstalled
            item.toolTip = p.isInstalled ? nil : "“\(p.command)” is not on your PATH"
            item.state = p.id == wanted ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height + 4), in: anchor)
    }

    /// Opens the task creation sheet over the current view; the draft is saved to this project's Local board.
    @objc func newTask(_ sender: Any?) {
        guard let window, let controller = ensureTaskManagerController() else { return }
        controller.editTask(nil, in: window)
    }

    /// The project's task board controller, created on first use by the board or by the toolbar's New Task button.
    /// nil while the Task Manager plugin is off.
    @discardableResult
    func ensureTaskManagerController() -> TaskManagerController? {
        guard taskManagerEnabled else { return nil }
        if taskManagerController == nil {
            let controller = TaskManagerController(projectID: project.id, baseURL: environment.store.baseURL,
                                                  jiraEnabled: settings.isEnabled(.jiraIntegration))
            controller.onStartSession = { [weak self] task, created in
                let context = "Task: \(task.title)\nSource: \(task.source == .jira ? "Jira" : "Local")\(task.source == .jira ? " (\(task.key))" : "")\n\n\(task.description)"
                guard let self else { return }
                guard self.agentsEnabled else {
                    let alert = NSAlert()
                    alert.messageText = "Enable AI Agent Sessions to start work on a task"
                    alert.informativeText = "Turn on the AI Agent Sessions plugin in Settings › Plugins."
                    if let window = self.window { alert.beginInStyle(for: window) }
                    else { alert.runInStyle() }
                    return
                }
                let linked = task.sourceURL.map { "\nTask URL: \($0.absoluteString)" } ?? ""
                let branchTitle = task.source == .jira ? "\(task.key)-\(task.title)" : task.title
                self.presentNewSession(prompt: context + linked, initialTitle: task.title, branchTitle: branchTitle,
                                       taskOrigin: task.origin, onCreated: created)
            }
            controller.onOpenSession = { [weak self] in self?.focusAgentSession($0) }
            controller.activityForTask = { [weak self] task in
                guard let self else { return [] }
                let runner = self.workflowRunner
                return TaskActivity.summary(for: task, runs: runner?.runs ?? [],
                                            sessions: self.agentManager?.sessions ?? [],
                                            isRunSession: { id in runner.map { Self.isListedRunSession(id, runner: $0) } ?? false })
            }
            controller.onOpenWorkflow = { [weak self] in self?.focusWorkflowRun($0) }
            controller.onStartWorkflow = { [weak self] task in self?.startWorkflow(from: task) }
            controller.workflowsAvailable = workflowRunner != nil
            self.taskManagerController = controller
            applyIslands()   // the board is created with the controller, so it is styled now, not on the next theme change
        }
        taskManagerController?.updateActivity()
        taskManagerController?.configureJira(provider: jiraTaskProvider,
                                             enabled: settings.isEnabled(.jiraIntegration) && !projectSettings.disabledPlugins.contains(.jiraIntegration))
        return taskManagerController
    }

    // MARK: Bootstrap

    /// The start-up work (finding the repository, then the plugins that need it); tests await it.
    private(set) var bootstrapTask: Task<Void, Never>?

    private func bootstrap() async {
        let root = project.rootPath
        if settings.isEnabled(.gitIntegration), let repo = await GitRepository.discover(path: root) {
            repository = repo
            worktrees = await loadWorktrees(repo) ?? []
            fileTree.onShowHistory = { [weak self] in self?.showHistory(ofFile: $0) }
        }
        guard !didShutdown else { return }
        var target = state.activeWorktreePath ?? root
        if !FileManager.default.fileExists(atPath: target) { target = root }
        if repository != nil, !worktrees.contains(where: { $0.path == target }), target != root { target = root }
        switchToWorktree(path: target, restoring: true)
        taskManagerSettingsChanged()
        containersSettingsChanged()
        workflowsSettingsChanged()   // workflows need the repository found above
        syncNewSessionToolbarItem()  // so does New Session
        let saved = UserDefaults.standard.string(forKey: leftToolKey)
        if saved == "Structure" { state.structureExpanded = true }
        fileTree.setStructureExpanded(state.structureExpanded ?? false)
        // A left tool shown while start-up ran (a session focused from a notification, say) is kept.
        if leftTool == nil, let tool = Self.initialLeftTool(saved: saved, agentsAvailable: agentsEnabled && repository != nil,
                                           taskManagerAvailable: taskManagerEnabled,
                                           workflowsAvailable: workflowRunner != nil) { showTool(tool) }
        if let saved = UserDefaults.standard.string(forKey: rightToolKey), let tool = StatusBar.Tool(rawValue: saved),
           tool.anchor == .right { showTool(tool) }   // a saved "Agents" (it was a right tool) is dropped
        refreshGitStatus()
    }

    /// Worktrees with canonical paths (git reports /private/tmp, we use /tmp etc.).
    func loadWorktrees(_ repo: GitRepository) async -> [Worktree]? {
        guard let list = try? await repo.worktrees() else { return nil }
        // Planner worktrees left by Flows (removed) are scratch checkouts, not worktrees to switch to.
        let flowRoot = canonicalPath(ReviewEngine.defaultWorktreeRoot.deletingLastPathComponent()
            .appendingPathComponent("flow-worktrees", isDirectory: true).path) + "/"
        return list.compactMap {
            var w = $0
            w.path = canonicalPath(w.path)
            return w.path.hasPrefix(flowRoot) ? nil : w
        }
    }

    func knowsWorktree(path: String) -> Bool { worktrees.contains { $0.path == path } }

    var cacheDirectory: URL {
        environment.cacheDirectory(forRepositoryIdentity: repository?.commonDir ?? project.rootPath)
    }

    func title(forWorktree path: String) -> String {
        if let wt = worktrees.first(where: { $0.path == path }) { return wt.displayName }
        return (path as NSString).lastPathComponent
    }

    // MARK: Worktree switching

    func context(for path: String) -> WorktreeContext {
        if let c = contexts[path] { return c }
        let c = WorktreeContext(path: path, title: title(forWorktree: path), settings: settings,
                                projectSettings: projectSettings, cacheDirectory: cacheDirectory)
        wireLanguageServers(c)
        contexts[path] = c
        startIndexing(c)
        return c
    }

    func switchToWorktree(path: String, restoring: Bool = false, focusEditor: Bool = true) {
        if let cur = current {
            if cur.path == path { return }
            autoSaveAll()
            cur.expandedFolders = fileTree.expandedPaths
            for d in cur.documents { cur.cursorOffsets[d.path] = d.editor.selectedRange.location }
            state.worktrees[cur.path] = cur.snapshotState(terminalCount: terminalPanel.sessionCount(for: cur.path))
            cur.lastFileEvent = watcher?.lastEvent
            cur.becameInactive()
            closeGitDiff()
        }
        let ctx = context(for: path)
        ctx.title = title(forWorktree: path)
        current = ctx
        projectSearchTask?.cancel()
        findPanel.worktreeChanged(to: path)
        ctx.becameActive()
        state.activeWorktreePath = path
        agentsPanel?.currentWorktree = path
        workflowsPanel?.currentWorktree = path

        let saved = state.state(for: path)
        if ctx.expandedFolders.isEmpty { ctx.expandedFolders = saved.expandedFolders }
        fileTree.setRoot(path: path, title: ctx.title, excluded: settings.excludedFolders + projectSettings.excludedFolders,
                         expanded: ctx.expandedFolders)

        if ctx.documents.isEmpty {
            for p in saved.openFiles where FileManager.default.fileExists(atPath: p) {
                _ = openDocument(p, in: ctx, activate: false)
            }
            ctx.cursorOffsets = saved.cursorOffsets
            if let panes = saved.editorPanes, panes.isConsistent { ctx.panes = panes }
            ctx.syncPanes()
            if let a = saved.activeFile, let i = ctx.documents.firstIndex(where: { $0.path == a }) { ctx.activeIndex = i }
            else if !ctx.documents.isEmpty { ctx.activeIndex = 0 }
            for d in ctx.documents {
                if let off = saved.cursorOffsets[d.path] { d.editor.revealOffset(min(off, (d.text as NSString).length)) }
            }
        } else {
            connectOpenFiles(in: ctx)   // its servers stop after some minutes in the background
        }
        refreshEditorArea()
        ctx.documents.forEach(takeDiskVersion)   // before the watcher has gone through what happened meanwhile
        terminalPanel.show(worktreePath: path, createIfEmpty: activeTool == .terminal)
        gitPanel?.setWorktree(path)
        // The review panel stays on a real project worktree: a review worktree is a temporary checkout and is removed
        // when the review ends, so it must never become the folder the panel runs gh/glab in.
        if !isReviewWorktree(path) { reviewPanel?.setWorktree(path) }

        watcher?.stop()
        watcher = FileWatcher(path: path, since: ctx.lastFileEvent) { [weak self] in self?.filesChanged($0) }
        rescanTask?.cancel()
        if ctx.needsRescan { rescanSoon() }
        updateWindowTitle()
        updateStatusBar()
        refreshGitStatus()
        if !restoring { scheduleStateSave() }
        if focusEditor { ctx.activeDocument?.editor.focus() }
        updateReviewBanner()
    }

    func updateWindowTitle() {
        guard let window else { return }
        let wt = current.title
        worktreeButton.attributedTitle = NSAttributedString(string: repository == nil ? "No Git" : wt, attributes: [
            .font: UI.Font.ui(14), .foregroundColor: UI.secondaryText])
        let file = current.activeDocument.map { " — " + relativePath($0.path) } ?? ""
        window.title = "\(project.name) [\(wt)]\(file)"
        window.representedURL = current.activeDocument.map { URL(fileURLWithPath: $0.path) }
    }

    func relativePath(_ p: String) -> String {
        p.hasPrefix(current.path + "/") ? String(p.dropFirst(current.path.count + 1)) : (p as NSString).abbreviatingWithTildeInPath
    }

    // MARK: Documents & tabs

    @discardableResult
    func openDocument(_ rawPath: String, in ctx: WorktreeContext, activate: Bool = true) -> Document? {
        let path = canonicalPath(rawPath)
        if let i = ctx.documents.firstIndex(where: { $0.path == path }) {
            if activate { ctx.activeIndex = i }
            return ctx.documents[i]
        }
        guard let file = Document.load(path) else {
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
            return nil
        }
        let doc = Document(path: path, text: file.text, date: file.date, settings: settings)
        doc.editor.delegate = self
        doc.onDirtyChange = { [weak self] in
            guard let self else { return }
            self.workflowEditor.updateDirty(documents: self.sideDocuments)
            for (p, area) in self.editorAreas {
                let docs = self.current.documents(inPane: p)
                area.updateDirty(documents: docs)
                self.showDiskConflict(docs.first { $0.path == self.current.panes.selected(in: p) }, in: area)
            }
            if let side = self.sideEditor { self.showDiskConflict(self.current.activeDocument, in: side.area) }
            self.window?.isDocumentEdited = self.contexts.values.contains { $0.documents.contains { $0.isDirty } }
        }
        ctx.panes.open(path, select: activate)
        let insertAt = ctx.activeIndex >= 0 ? min(ctx.activeIndex + 1, ctx.documents.count) : ctx.documents.count
        ctx.documents.insert(doc, at: insertAt)
        if activate { ctx.activeIndex = insertAt } else if ctx.activeIndex >= insertAt { ctx.activeIndex += 1 }
        ctx.closedTabs.removeAll { $0 == path }
        documentOpened(doc, in: ctx)
        return doc
    }

    /// Opens (or focuses) a file in the current worktree, optionally jumping to a position.
    func openFile(_ rawPath: String, line: Int? = nil, column: Int = 0, length: Int = 0, recordHistory: Bool = true) {
        if sideEditor == nil { displayConversation(false) }
        closeGitDiff()
        let path = canonicalPath(rawPath)
        // A file from another worktree of this repo → switch worktree first.
        if !path.hasPrefix(current.path + "/"), let wt = worktrees.first(where: { path.hasPrefix($0.path + "/") }), wt.path != current.path {
            switchToWorktree(path: wt.path)
        }
        if recordHistory { pushHistory() }
        guard let doc = openDocument(path, in: current) else { return }
        if sideEditor != nil { sideFiles.insert(doc.path) }
        refreshEditorArea()
        if let line {
            let start = TextPosition(line: line, character: column)
            doc.editor.reveal(TextRange(start: start, end: TextPosition(line: line, character: column + length)), select: true)
        }
        doc.editor.focus()
        scheduleStateSave()
    }

    func refreshEditorArea(preferredPane: Int? = nil) {
        if let d = current.activeDocument {
            current.touchRecent(d.path)
        }
        current.syncPanes()
        if let d = current.activeDocument {
            if let preferredPane, current.panes.tabs(in: preferredPane).contains(d.path) {
                current.panes.select(d.path, in: preferredPane)
            } else {
                current.panes.reveal(d.path)
            }
        }
        defer { checkShownDocuments() }
        if sideEditor != nil {
            refreshSideEditor()
            updateWindowTitle()
            updateStatusBar()
            return
        }
        syncEditorViews()
        editorSplit.show(current.panes.tree)
        for p in current.panes.tree.panes {
            let area = editorArea(forPane: p)
            let docs = current.documents(inPane: p)
            let active = docs.firstIndex { $0.path == current.panes.selected(in: p) } ?? (docs.isEmpty ? -1 : 0)
            area.show(documents: docs, active: active, editorFor: { [weak self] d in
                let v = d.view(inPane: p)
                // Markdown files get the Editor | Split | Preview container (primary view only).
                if v === d.editor, let md = d.markdownContainer(onOpen: { path in self?.openFile(path) }) { return md }
                return v
            })
            showDiskConflict(docs.indices.contains(active) ? docs[active] : nil, in: area)
        }
        dropUnusedEditorAreas()
        showFocusedPane()
        syncReviewCompare()
        updateWindowTitle()
        updateStatusBar()
        updateBlame()
        refreshStructure()
        scheduleAgentSuggestions(immediate: true)
    }

    func activateTab(_ i: Int, inPane pane: Int? = nil) {
        guard current.documents.indices.contains(i) else { return }
        if i != current.activeIndex { autoSave(current.activeDocument) }
        current.activeIndex = i
        refreshEditorArea(preferredPane: pane)
        if sideEditor != nil {
            current.activeDocument?.editor.focus()
        } else {
            focusedEditor?.focus()
        }
        scheduleStateSave()
    }

    func confirmClose(_ docs: [Document]) -> Bool {
        let dirty = docs.filter(\.isDirty)
        guard !dirty.isEmpty else { return true }
        let a = NSAlert()
        a.messageText = dirty.count == 1 ? "Save changes to “\(dirty[0].name)”?" : "Save changes to \(dirty.count) files?"
        a.informativeText = "Your changes will be lost if you don't save them."
        let changed = dirty.filter { !isSettled($0) }.map { "“\($0.name)”" }
        if !changed.isEmpty { a.informativeText += " \(changed.joined(separator: ", ")) changed on disk too: saving replaces that version." }
        a.addButton(withTitle: "Save")
        a.addButton(withTitle: "Cancel")
        a.addButton(withTitle: "Don't Save").hasDestructiveAction = true
        isAskingToSave = true
        let answer = a.runInStyle()
        isAskingToSave = false
        switch answer {
        case .alertFirstButtonReturn:
            for d in dirty { save(d) }
            return true
        case .alertThirdButtonReturn:
            for d in dirty { d.isGivenUp = true }
            return true
        default: return false
        }
    }

    /// Closes tabs in `pane` (the focused one unless given). A file another pane still shows stays open there, so only
    /// those leaving their last pane are asked about and closed. The editor beside a workspace tool has no panes: its
    /// files close everywhere.
    func close(_ docs: [Document], inPane pane: Int? = nil) {
        let pane = sideEditor == nil ? pane ?? current.panes.focused : nil
        let gone = docs.filter { d in pane == nil || !current.panes.panes(showing: d.path).contains { $0 != pane } }
        guard !docs.isEmpty, confirmClose(gone) else { return }
        for d in gone {
            sideFiles.remove(d.path)
            current.documents.removeAll { $0 === d }
            current.closedTabs.append(d.path)
            current.cursorOffsets[d.path] = d.editor.selectedRange.location
            documentClosed(d, in: current)
            current.panes.close(d.path)
        }
        if let pane { for d in docs { current.panes.close(d.path, in: pane) } }
        current.activatePaneTab()
        refreshEditorArea(preferredPane: current.panes.focused)
        focusedEditor?.focus()
        scheduleStateSave()
    }

    func save(_ doc: Document) {
        do {
            try doc.save()
            LocalHistory.record(path: doc.path, text: doc.text)
            documentSaved(doc)
            agentFileSaved(doc.path)
        } catch {
            NSAlert(error: error).runInStyle()
        }
    }

    // MARK: Navigation history

    func pushHistory() {
        guard let d = current.activeDocument else { return }
        let entry = (d.path, (focusedEditor ?? d.editor).selectedRange.location)
        if let last = current.backStack.last, last.0 == entry.0, abs(last.1 - entry.1) < 3 { return }
        current.backStack.append(entry)
        if current.backStack.count > 100 { current.backStack.removeFirst() }
        current.forwardStack.removeAll()
    }

    private func jump(to entry: (String, Int)) {
        guard let doc = openDocument(entry.0, in: current) else { return }
        refreshEditorArea()
        doc.editor.revealOffset(min(entry.1, (doc.text as NSString).length))
        doc.editor.focus()
    }

    // MARK: Tool windows (left / bottom / right docks, PhpStorm-style)

    func dock(for anchor: ToolAnchor) -> ToolDock {
        switch anchor { case .left: return leftDock; case .right: return rightDock; case .bottom: return bottomDock }
    }

    func visibleTool(at anchor: ToolAnchor) -> StatusBar.Tool? {
        if let workspaceTool { return anchor == .left ? workspaceTool : nil }
        switch anchor { case .left: return leftDock.isHidden ? nil : leftTool; case .right: return rightTool; case .bottom: return activeTool }
    }

    func toggleBottomTool(_ tool: StatusBar.Tool) { toggleTool(tool) }

    func toggleTool(_ tool: StatusBar.Tool) {
        if visibleTool(at: tool.anchor) == tool { hideDock(tool.anchor) } else { showTool(tool) }
    }

    /// Kept for existing callers: shows a tool in its dock, or hides the bottom dock when nil.
    func setBottomTool(_ tool: StatusBar.Tool?) {
        if let tool { showTool(tool) } else { hideDock(.bottom) }
    }

    private func view(for tool: StatusBar.Tool) -> NSView {
        switch tool {
        case .project: return fileTree
        case .terminal:
            if let current {
                let path: String
                path = agentTerminalPath() ?? current.path
                terminalPanel.show(worktreePath: path, createIfEmpty: true)
            }
            return terminalPanel
        case .find: return findPanel
        case .problems:
            refreshProblemsPanel()
            return problemsPanel
        case .git:
            if gitPanel == nil, let current {
                let g = GitToolWindow(worktreePath: current.path, settings: settings)
                g.onOpenFile = { [weak self] p, l in self?.openFile(p, line: l) }
                g.onRepositoryChanged = { [weak self] in self?.repositoryChanged() }
                g.onShowDiff = { [weak self] r in self?.showGitDiff(r) }
                g.onResolveConflicts = { [weak self] path in self?.openConflicts(path) }
                gitPanel = g
            }
            return gitPanel ?? NSView()
        case .database:
            if databasePanel == nil {
                let p = DatabasePanel(store: projectDatabaseStore, projectRoot: project.rootPath, settings: settings)
                p.onOpenInNewWindow = { [weak self] in self?.openProjectDatabaseWindow() }
                databasePanel = p
            }
            return databasePanel ?? NSView()
        case .agents:
            let panel = makeAgentsPanel()
            panel?.refreshExternalInBackground()
            return panel?.listPane ?? NSView()
        case .taskManager:
            guard let controller = ensureTaskManagerController() else { return NSView() }
            _ = ensureAgentManager()
            return controller.panel
        case .debug:
            _ = ensureDebugSession()
            return debugPanel ?? NSView()
        case .tests:
            return testsPanel
        case .review:
            if reviewPanel == nil, let current, codeReviewEnabled {
                let r = CodeReviewPanel(worktreePath: current.path, projectID: project.id.uuidString,
                                        settings: settings, storeDirectory: reviewStoreDirectory)
                r.onOpenFile = { [weak self] p, l in self?.openReviewLinkedFile(p, line: l) }
                r.onCheckoutInWorktree = { [weak self] branch, remoteRef in self?.checkoutReviewBranch(branch, remoteRef: remoteRef) }
                r.onOpenReviewFile = { [weak self] path, line, base in self?.openReviewFile(path, line: line, baseSHA: base) }
                r.onContextChanged = { [weak self] in
                    self?.updateReviewBanner()
                    self?.applyReviewAnnotations()
                    self?.syncReviewCompare()
                }
                r.descriptionRenderer = { text, baseDir in
                    let preview = MarkdownPreviewView(frame: .zero)
                    preview.render(text, baseDir: baseDir, immediately: true)
                    return preview
                }
                r.ticketSource = reviewTicketSource
                r.toolsExecutable = Bundle.main.executablePath
                applyReviewProjectSettings(to: r)
                reviewPanel = r
            }
            return reviewPanel ?? NSView()
        case .workflows:
            return makeWorkflowsPanel() ?? NSView()
        case .containers:
            return makeContainersPanel() ?? NSView()
        }
    }

    func showTool(_ tool: StatusBar.Tool) {
        if tool == .agents && !agentsEnabled { return }
        if tool == .review && !codeReviewEnabled { return }
        if tool == .taskManager && !taskManagerEnabled { return }
        if tool == .workflows && workflowRunner == nil { return }
        if tool == .containers && !containersEnabled { return }
        if tool == .review || tool == .taskManager || tool == .workflows {
            guard let container = mainSplit.superview, tool != .review || current != nil else { return }
            if workspaceTool != tool {
                if workspaceTool == nil {
                    workspaceDockSizes = (leftDock.frame.width, rightDock.frame.width, bottomDock.frame.height)
                }
                dismissWorkspaceTool(restoreDocks: false)
                let panel: NSView
                if let split = sideEditorSplit(for: tool) {
                    previousSideContext = current.map { ($0.path, $0.activeDocument?.path) }
                    split.setPanes(view(for: tool), nil)
                    panel = split
                } else {
                    panel = view(for: tool)
                    if tool == .review { reviewWorkspaceView = panel }
                }
                panel.translatesAutoresizingMaskIntoConstraints = false
                container.addSubview(panel)
                NSLayoutConstraint.activate([
                    panel.leadingAnchor.constraint(equalTo: mainSplit.leadingAnchor),
                    panel.trailingAnchor.constraint(equalTo: mainSplit.trailingAnchor),
                    panel.topAnchor.constraint(equalTo: mainSplit.topAnchor),
                    panel.bottomAnchor.constraint(equalTo: mainSplit.bottomAnchor),
                ])
                mainSplit.isHidden = true
                window?.makeFirstResponder(panel)
            }
            updateStripes()
            applyIslands()   // a tool made just now takes the island radius and gap
            if tool == .taskManager { Task { await taskManagerController?.refresh() } }
            return
        }
        dismissWorkspaceTool()
        let anchor = tool.anchor
        let d = dock(for: anchor)
        // A panel made earlier lists again when its window reopens (a new one loads as it's made).
        if tool == .containers, let panel = containersPanel, visibleTool(at: .right) != .containers {
            Task { await panel.refreshOnShow() }
        }
        d.show(tool, view: view(for: tool))
        switch anchor {
        case .left:
            displayConversation(tool == .agents)
            leftTool = tool
            UserDefaults.standard.set(tool.rawValue, forKey: leftToolKey)
        case .right:
            rightTool = tool
            UserDefaults.standard.set(tool.rawValue, forKey: rightToolKey)
        case .bottom:
            activeTool = tool
            state.terminalVisible = tool == .terminal
        }
        let wasHidden = d.isHidden
        d.isHidden = false
        updateStripes()
        if wasHidden {
            mainSplit.adjustSubviews()
            rightSplit.adjustSubviews()
            DispatchQueue.main.async { [weak self] in self?.applyDockSizes(anchor) }
        } else if anchor == .bottom {
            // Each bottom tool has its own height: the one the user gave it, or its first one.
            DispatchQueue.main.async { [weak self] in self?.applyDockSizes(.bottom) }
        }
        if tool == .terminal { terminalPanel.focusActive() }

        if tool == .project {
            refreshStructure()
            fileTree.focus()
        }
    }

    var sideDocuments: [Document] {
        current.documents.filter { sideFiles.contains($0.path) }
    }

    /// The split that holds a workspace tool with an editor beside it (Workflows); nil for the others.
    private func sideEditorSplit(for tool: StatusBar.Tool?) -> PaneSplitView? {
        switch tool {
        case .workflows: return workflowSplit
        default: return nil
        }
    }

    /// The split, editor and editor pane of the workspace tool shown, when it keeps an editor beside it.
    var sideEditor: (split: PaneSplitView, area: EditorArea, pane: NSView)? {
        switch workspaceTool {
        case .workflows: return (workflowSplit, workflowEditor, workflowEditorPane)
        default: return nil
        }
    }

    /// Leaving Workflows brings back the worktree it was opened from; after the user switched on purpose, the one they
    /// chose stays instead.
    func keepWorktreeAfterSideEditor() {
        guard previousSideContext != nil, let current else { return }
        previousSideContext = (current.path, current.activeDocument?.path)
    }

    private func refreshSideEditor() {
        guard let side = sideEditor else { return }
        let docs = sideDocuments
        guard !docs.isEmpty else { closeSideEditor(); return }
        let active = docs.firstIndex { $0 === current.activeDocument } ?? 0
        let doc = docs[active]
        current.activeIndex = current.documents.firstIndex { $0 === doc }!
        current.panes.reveal(doc.path)
        // Release the project editors' view references before mounting the same document here.
        editorAreas.values.forEach { $0.show(documents: [], active: -1) }
        let opening = side.pane.superview == nil
        if opening { side.split.setPanes(side.split.first, side.pane) }
        side.area.show(documents: docs, active: active) { [weak self] doc in
            doc.markdownContainer(onOpen: { path in self?.openFile(path) }) ?? doc.editor
        }
        showDiskConflict(doc, in: side.area)
    }

    @objc private func closeSideEditor() {
        sideFiles.removeAll()
        workflowEditor.show(documents: [], active: -1)
        workflowSplit.setPanes(workflowSplit.first, nil)
    }

    /// Removes the workspace tool (review, task board, workflows) and shows the split again. The dock sizes are
    /// brought back unless `restoreDocks` is false, which is the case when another workspace tool takes its place.
    func dismissWorkspaceTool(restoreDocks: Bool = true) {
        guard let tool = workspaceTool else { return }
        if let split = sideEditorSplit(for: tool) {
            closeSideEditor()
            workflowsPanel?.removeFromSuperview()
            split.removeFromSuperview()
            if let previous = previousSideContext {
                if previous.worktree != current?.path { switchToWorktree(path: previous.worktree) }
                if let index = current.documents.firstIndex(where: { $0.path == previous.document }) {
                    current.activeIndex = index
                }
            }
            previousSideContext = nil
            if current != nil { refreshEditorArea() }
        } else if tool == .review {
            reviewWorkspaceView?.removeFromSuperview()
            reviewWorkspaceView = nil
        } else {
            taskManagerController?.panel.removeFromSuperview()
        }
        mainSplit.isHidden = false
        refreshStructure()
        if let sizes = workspaceDockSizes, restoreDocks {
            mainSplit.superview?.layoutSubtreeIfNeeded()
            if !leftDock.isHidden {
                mainSplit.setPosition(sizes.left, ofDividerAt: 0)
            }
            if !rightDock.isHidden {
                let position = mainSplit.bounds.width - sizes.right - mainSplit.dividerThickness
                mainSplit.setPosition(position, ofDividerAt: 1)
            }
            if !bottomDock.isHidden {
                let position = rightSplit.bounds.height - sizes.bottom - rightSplit.dividerThickness
                rightSplit.setPosition(position, ofDividerAt: 0)
            }
            workspaceDockSizes = nil
        }
        updateStripes()
    }

    func hideDock(_ anchor: ToolAnchor) {
        if workspaceTool != nil && anchor == .left {
            dismissWorkspaceTool()
            current?.activeDocument?.editor.focus()
            return
        }
        let d = dock(for: anchor)
        d.isHidden = true
        d.clear()
        switch anchor {
        case .left:
            displayConversation(false)
            leftTool = nil
            UserDefaults.standard.set("", forKey: leftToolKey)
        case .right:
            rightTool = nil
            UserDefaults.standard.set("", forKey: rightToolKey)
        case .bottom:
            activeTool = nil
            state.terminalVisible = false
        }
        updateStripes()
        mainSplit.adjustSubviews()
        rightSplit.adjustSubviews()
        current?.activeDocument?.editor.focus()
    }

    private func applyDockSizes(_ anchor: ToolAnchor) {
        switch anchor {
        case .left:
            guard !leftDock.isHidden else { return }
            mainSplit.setPosition(CGFloat(min(max(state.sidebarWidth, 200), 520)), ofDividerAt: 0)
        case .right:
            let total = mainSplit.bounds.width
            // Dividers count hidden panes too: 1 is the right dock's with the left dock open or closed. Moving 0 with
            // it closed brought the left dock back and left the editor no width.
            mainSplit.setPosition(total - rightDockWidth - mainSplit.dividerThickness, ofDividerAt: 1)
        case .bottom:
            let total = rightSplit.bounds.height
            rightSplit.setPosition(total - bottomHeight(for: activeTool ?? .terminal, total: total) - rightSplit.dividerThickness, ofDividerAt: 0)
        }
    }

    /// The bottom dock's height for a tool: what the user last dragged it to. The tools that share the dock's tabs share
    /// it too, so going from one to another never moves the divider. Until then the debugger, with its lists, starts at
    /// 40 % of the window and the others at the terminal's height.
    func bottomHeight(for tool: StatusBar.Tool, total: CGFloat) -> CGFloat {
        if let kept = state.bottomHeights?[Self.heightKey(tool)] { return min(CGFloat(kept), max(80, total - 120)) }
        let height = CGFloat(state.terminalHeight)
        return tool == .debug ? max(height, total * 0.4) : height
    }
    private static func heightKey(_ tool: StatusBar.Tool) -> String {
        (ToolDock.tabbedTools.contains(tool) ? .terminal : tool).rawValue
    }

    private var isLeftPanelHidden: Bool {
        switch workspaceTool {
        case .workflows: return workflowsPanel?.isSidebarHidden ?? true
        case .review: return reviewPanel?.isSidebarHidden ?? true
        case .taskManager: return true
        default: return leftDock.isHidden
        }
    }

    private func updateLeftPanelButton() {
        let label = isLeftPanelHidden ? "Show Left Panel" : "Hide Left Panel"
        leftPanelButton.isEnabled = workspaceTool != .taskManager
        leftPanelButton.toolTip = label
        leftPanelButton.setAccessibilityLabel(label)
    }

    @objc private func toggleLeftPanel(_ sender: Any?) {
        switch workspaceTool {
        case .workflows: workflowsPanel?.isSidebarHidden.toggle()
        case .review: reviewPanel?.isSidebarHidden.toggle()
        case .taskManager: return
        default:
            guard leftTool != nil else { showTool(.project); return }
            let width = CGFloat(state.sidebarWidth)
            leftDock.isHidden.toggle()
            mainSplit.adjustSubviews()
            if !leftDock.isHidden {
                mainSplit.setPosition(width, ofDividerAt: 0)
            }
        }
        updateStripes()
    }

    func updateStripes() {
        updateToolbarCrumb()
        let active: Set<StatusBar.Tool> = workspaceTool.map { [$0] } ?? Set([visibleTool(at: .left), rightTool, activeTool].compactMap { $0 })
        leftStripe.setActive(active)
        rightStripe.setActive(active)
        updateLeftPanelButton()
    }

    /// Load symbols only while the Project outline is expanded.
    func refreshStructure() {
        structureTask?.cancel()
        guard visibleTool(at: .left) == .project, fileTree.structureExpanded else { return }
        let doc = current?.activeDocument
        if doc == nil || doc !== structureDocument {
            fileTree.structurePanel.update(symbols: [])
            structureDocument = doc
        }
        guard let ctx = current, let doc else { return }
        structureTask = Task {
            var syms: [SymbolInfo] = []
            if let client = await ctx.lsp.client(for: doc.language), doc.lspOpened {
                syms = (try? await client.documentSymbols(path: doc.path)) ?? []
            }
            if syms.isEmpty, doc.language == .php {
                syms = PHPSymbolExtractor.extract(source: doc.text, path: doc.path).symbolInfos(path: doc.path)
            }
            guard !Task.isCancelled, visibleTool(at: .left) == .project,
                  fileTree.structureExpanded, current?.activeDocument === doc else { return }
            fileTree.structurePanel.update(symbols: syms)
        }
    }

    // MARK: NSSplitViewDelegate

    /// A divider beside a hidden pane takes no room. Without this the split keeps the divider (the islands gap) for
    /// the hidden second editor or a closed right dock, so the editor ended short of the terminal under it.
    func splitView(_ splitView: NSSplitView, shouldHideDividerAt dividerIndex: Int) -> Bool {
        let panes = splitView.arrangedSubviews
        guard dividerIndex + 1 < panes.count else { return false }
        return panes[dividerIndex].isHidden || panes[dividerIndex + 1].isHidden
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt i: Int) -> CGFloat {
        if splitView === mainSplit { return i == 0 && !leftDock.isHidden ? 160 : splitView.bounds.width * 0.3 }
        if splitView === rightSplit { return 120 }
        return 200
    }
    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt i: Int) -> CGFloat {
        if splitView === mainSplit { return i == 0 && !leftDock.isHidden ? splitView.bounds.width * 0.5 : splitView.bounds.width - 200 }
        if splitView === rightSplit { return splitView.bounds.height - 80 }
        return splitView.bounds.width - 200
    }
    func splitViewDidResizeSubviews(_ notification: Notification) {
        guard didInitialLayout, let split = notification.object as? NSSplitView,
              split === mainSplit || split === rightSplit else { return }
        // Only the user's drags: the window's own resizes and `applyDockSizes` pass here too, and a window made small
        // for a while would otherwise leave the docks narrow.
        let event = NSApp.currentEvent?.type
        guard event == .leftMouseDragged || event == .leftMouseUp else { return }
        if !leftDock.isHidden, leftDock.frame.width > 100 { state.sidebarWidth = Double(leftDock.frame.width) }
        if !rightDock.isHidden, rightDock.frame.width > 100, rightDock.frame.width != rightDockWidth {
            rightDockWidth = rightDock.frame.width
            UserDefaults.standard.set(Double(rightDockWidth), forKey: rightDockWidthKey)
        }
        if split === rightSplit { rememberBottomHeight() }
    }

    /// Keeps the bottom dock at its present height for the tool in it.
    func rememberBottomHeight() {
        guard !bottomDock.isHidden, bottomDock.frame.height > 60, let tool = activeTool else { return }
        let height = Double(bottomDock.frame.height)
        state.bottomHeights = (state.bottomHeights ?? [:]).merging([Self.heightKey(tool): height]) { $1 }
        if Self.heightKey(tool) == Self.heightKey(.terminal) { state.terminalHeight = height }
        scheduleStateSave()
    }

    // MARK: FileTreeDelegate

    func fileTree(_ tree: FileTreeView, open path: String) { openFile(path) }
    func fileTree(_ tree: FileTreeView, rename path: String, to newPath: String) { rename(path, to: newPath) }
    func fileTree(_ tree: FileTreeView, openTerminalAt path: String) {
        setBottomTool(.terminal)
        terminalPanel.send("cd \(shellQuote(path))\n")
    }

    func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    // MARK: File system events

    /// Build output that must never drive the UI, whatever the user's excluded-folders list says.
    static let alwaysIgnoredFolders: Set<String> = [".build", ".swiftpm", "DerivedData", "node_modules", ".gradle", ".idea"]

    /// True when a changed path lies inside an excluded or build-output folder of the worktree.
    static func isIgnoredChange(_ path: String, root: String, excluded: Set<String>) -> Bool {
        guard path.hasPrefix(root + "/") else { return false }
        let rel = String(path.dropFirst(root.count + 1))
        let comps = rel.split(separator: "/").map(String.init)
        if comps.dropLast().contains(where: { alwaysIgnoredFolders.contains($0) || excluded.contains($0) }) { return true }
        if let first = comps.first, comps.count > 1, alwaysIgnoredFolders.contains(first) { return true }
        // Multi-component excludes such as "var/cache" or "storage/framework".
        return excluded.contains { $0.contains("/") && (rel == $0 || rel.hasPrefix($0 + "/")) }
    }

    func filesChanged(_ changes: FileChanges) {
        let root = canonicalPath(current.path)
        let excluded = excludedFolders, skipped = excluded.union(Self.alwaysIgnoredFolders)
        func isIgnored(_ path: String) -> Bool { Self.isIgnoredChange(path, root: root, excluded: excluded) }
        // A folder that is left out is an event itself, when it is made or moved into place.
        func isLeftOut(_ path: String) -> Bool { skipped.contains((path as NSString).lastPathComponent) }
        if changes.unlisted.map(canonicalPath).contains(where: { !isIgnored($0) && !isLeftOut($0) }) { rescanSoon() }
        var paths: [String] = [], whole = Set<String>(), gone: [String] = []
        var seen = Set<String>(), listed = Set<String>()
        // Resolving links touches the disk for each path: drop what a build or an install streams before that.
        for raw in changes.paths where seen.insert(raw).inserted && !isIgnored(raw) {
            let path = canonicalPath(raw)
            guard !isIgnored(path) else { continue }
            if let old = Self.formerName(raw, now: path) { gone.append(old) }
            if changes.whole.contains(raw) { whole.insert(path) }
            if listed.insert(path).inserted { paths.append(path) }
        }
        guard !paths.isEmpty else { return }
        let relevant = paths.filter { !$0.contains("/.git/") || $0.hasSuffix("/HEAD") || $0.hasSuffix("/index") }
        let gitInternal = paths.contains { $0.contains("/.git/") || $0.contains("/.git") }
        let visible = relevant.filter { !$0.contains("/.git/") }
        if !visible.isEmpty {
            fileTree.refresh(changedPaths: visible, whole: whole)
            current.updateFileList(FileChanges(visible, gone: gone))
        }
        let sources = visible.filter { !isLeftOut($0) }
        current.lsp.filesChanged(FileChanges(sources, whole: whole, gone: gone), excluded: skipped)
        let php = sources.filter { ["php", ""].contains(($0 as NSString).pathExtension) || whole.contains($0) }   // "" may be a folder
        if !php.isEmpty, let index = current.index { Task { await index.refresh(FileChanges(php, whole: whole, gone: gone)) } }
        let changed = Set(visible)
        current.documents.filter { changed.contains($0.path) || FileChanges.isInside($0.path, whole) }.forEach(takeDiskVersion)
        current.navigator?.refresh(changed: visible)
        if visible.contains(where: { ($0 as NSString).lastPathComponent == EditorConfig.fileName }) { editorConfigChanged() }
        if !visible.isEmpty || gitInternal { refreshGitStatus(debounce: 0.8); refreshGitDiff() }
    }

    private var excludedFolders: Set<String> { Set(settings.excludedFolders + projectSettings.excludedFolders) }

    /// The name of a file or folder that now has another in which only the case of letters differs. The disk still finds it
    /// by the old one, so nothing else says that it is gone.
    private static func formerName(_ raw: String, now path: String) -> String? {
        let old = (raw as NSString).lastPathComponent, new = (path as NSString).lastPathComponent
        guard old != new, old.caseInsensitiveCompare(new) == .orderedSame else { return nil }
        return (path as NSString).deletingLastPathComponent + "/" + old
    }

    /// An open file as another program left it, or the bar that asks when there are edits over it.
    private func takeDiskVersion(_ doc: Document) {
        if doc.reloadFromDiskIfClean() { documentReloaded(doc) } else { noteConflict(doc) }
    }

    /// Too much changed at once for the system to name each file: looks at all of it again, once it has been quiet for a second.
    private func rescanSoon() {
        current.needsRescan = true
        rescanTask?.cancel()
        rescanTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, let self, let ctx = self.current, ctx.needsRescan else { return }
            ctx.needsRescan = false
            let root = canonicalPath(ctx.path)
            self.fileTree.refreshAll()
            ctx.invalidateFileList()
            self.startIndexing(ctx)
            ctx.lsp.filesChanged(FileChanges([root], whole: [root]), excluded: self.excludedFolders.union(Self.alwaysIgnoredFolders))
            ctx.navigator?.refresh()
            ctx.documents.forEach(self.takeDiskVersion)
            self.refreshGitStatus()
            self.refreshGitDiff()
        }
    }

    func repositoryChanged() {
        Task {
            if let repo = repository { worktrees = await loadWorktrees(repo) ?? worktrees }
            current.title = title(forWorktree: current.path)
            updateWindowTitle()
            reloadLineChanges()
            refreshGitStatus()
        }
    }

    /// HEAD moved under the current worktree: the toolbar and window title follow the new branch, the worktree list
    /// is reloaded for the switcher, and gutters diff against the new HEAD. Does not refresh the git status again.
    func headChanged(to branch: String?) {
        let path = current.path
        if let branch { current.title = branch; updateWindowTitle() }
        reloadLineChanges()
        refreshGitDiff()
        Task {
            guard let repo = repository, let loaded = await loadWorktrees(repo) else { return }
            worktrees = loaded
            guard path == current.path else { return }
            if branch == nil { current.title = title(forWorktree: path) }
            updateWindowTitle()
            updateStatusBar()
        }
    }

    // MARK: Git status

    func refreshGitStatus(debounce: Double = 0) {
        guard !didShutdown else { return }
        guard let repo = repository, let current else { updateStatusBar(); return }
        gitRefreshCount += 1
        gitRefreshTask?.cancel()
        let path = current.path
        gitRefreshTask = Task { [weak self] in
            if debounce > 0 { try? await Task.sleep(nanoseconds: UInt64(debounce * 1e9)) }
            guard !Task.isCancelled else { return }
            let status = try? await repo.status(in: path)
            let conflicts = status?.files.values.contains(.conflicted) == true
            let operation = conflicts ? await GitOperations(root: path).operation()?.kind : nil
            guard let self, !Task.isCancelled else { return }
            let previous = self.contexts[path]?.gitStatus
            self.contexts[path]?.gitStatus = status
            self.contexts[path]?.gitOperation = operation
            if path == self.current.path {
                // A checkout made outside Moka (a terminal) moves HEAD: the toolbar's branch comes from the worktree
                // list, loaded once, so reload it when the branch the status reports moved or no longer matches.
                let moved = status != nil && previous != nil && status?.branch != previous?.branch
                let stale = status?.branch.map { $0 != self.current.title } ?? false
                if moved || stale { self.headChanged(to: status?.branch) }
                var markers: [String: String] = [:]
                for (rel, st) in status?.files ?? [:] {
                    let m: String
                    switch st {
                    case .modified, .renamed: m = "M"
                    case .added: m = "A"
                    case .untracked: m = "?"
                    case .deleted: m = "D"
                    case .conflicted: m = "C"
                    case .ignored: continue
                    }
                    markers[path + "/" + rel] = m
                }
                self.fileTree.gitStatuses = markers
                self.updateStatusBar()
                self.gitPanel?.refresh()
            }
        }
    }

    // MARK: Status bar

    func updateStatusBar() {
        updateToolbarCrumb()
        guard let current else { return }
        updateServerBars()
        updateConflictBars()
        editorAreas.values.forEach { $0.pathRoot = current.path }
        if repository != nil {
            let st = current.gitStatus
            let others = worktrees.count > 1 ? "  (\(worktrees.count) worktrees)" : ""
            statusBar.branch.title = (st?.branch ?? current.title) + others
            statusBar.branch.isHidden = false
            statusBar.sync.stringValue = st.map { StatusBar.syncText(ahead: $0.ahead, behind: $0.behind, changed: $0.changedCount) } ?? ""
            statusBar.sync.isHidden = st == nil
        } else {
            statusBar.branch.isHidden = true
            statusBar.sync.isHidden = true
        }
        if let p = current.indexProgress, !current.indexReady {
            statusBar.progress.stringValue = "Indexing \(p.done)/\(p.total)"
            statusBar.setBusy(true)
        } else {
            statusBar.progress.stringValue = ""
            statusBar.setBusy(false)
        }
        updateVimStatus()
        if let d = current.activeDocument {
            statusBar.setBreadcrumb([project.name] + relativePath(d.path).split(separator: "/").map(String.init))
            let pos = (focusedEditor ?? d.editor).cursorPosition
            statusBar.position.stringValue = "Ln \(pos.line + 1), Col \(pos.character + 1)"
            statusBar.language.stringValue = d.language.displayName
            statusBar.indent.stringValue = d.settings.insertSpaces ? "\(d.settings.tabWidth) spaces" : "Tab"
            let errors = d.diagnostics.filter { $0.severity == .error }.count
            let warnings = d.diagnostics.filter { $0.severity == .warning }.count
            statusBar.problems.stringValue = errors + warnings == 0 ? "" : "⛔ \(errors)  ⚠︎ \(warnings)"
            let st = current.lsp.status(for: d.language)
            let server = (serverName(for: d.language) as NSString).lastPathComponent
            switch st {
            case .running: statusBar.server.title = "● \(server)"; statusBar.server.contentTintColor = UI.Status.success
            case .starting: statusBar.server.title = "◌ \(server)"; statusBar.server.contentTintColor = UI.secondaryText
            case .notInstalled: statusBar.server.title = "⚠︎ \(server) not installed"; statusBar.server.contentTintColor = UI.Status.warning
            case .failed: statusBar.server.title = "✕ \(server)"; statusBar.server.contentTintColor = UI.Status.danger
            case .stopped: statusBar.server.title = ""
            }
            statusBar.server.isHidden = statusBar.server.title.isEmpty
        } else {
            statusBar.setBreadcrumb([project.name])
            for l in [statusBar.position, statusBar.language, statusBar.indent, statusBar.problems] { l.stringValue = "" }
            statusBar.server.isHidden = true
        }
    }

    func serverName(for lang: Language) -> String {
        switch lang {
        case .php, .blade: return settings.phpServer.executable
        case .python: return settings.pythonServer.executable
        case .javascript, .typescript: return settings.jsServer.executable
        case .swift: return settings.swiftServer.executable
        default: return ""
        }
    }

    func showServerStatus() {
        guard let d = current.activeDocument else { return }
        let a = NSAlert()
        a.messageText = "\(serverName(for: d.language)) — language server"
        switch current.lsp.status(for: d.language) {
        case .notInstalled(let hint):
            a.informativeText = "Not installed. Install it with:\n\n\(hint)\n\nOpen files connect to it once it is there. You can switch servers or turn intelligence off in Settings → Plugins."
            let canInstall = LSPClient.installCommand(for: serverName(for: d.language)) != nil
            if canInstall { a.addButton(withTitle: "Install in Terminal") }
            a.addButton(withTitle: "Close")
            if a.runInStyle() == .alertFirstButtonReturn, canInstall { installServer(of: d.language) }
            return
        case .failed(let msg): a.informativeText = "The server failed:\n\(msg)"
        case .running: a.informativeText = "Running for \(current.path)"
        case .starting: a.informativeText = "Starting…"
        case .stopped: a.informativeText = "Stopped. It starts automatically when you open a file."
        }
        a.runInStyle()
    }

    // MARK: Settings & persistence

    func settingsChanged() {
        let s = settings
        FileDiffView.editorSettings = s
        applyIslands()
        for ctx in contexts.values {
            ctx.documents.forEach { $0.apply(settings: s) }
            ctx.lsp.update(settings: s, disabledPlugins: projectSettings.disabledPlugins)
        }
        if let current { connectOpenFiles(in: current) }   // to a server just turned on or changed
        terminalPanel.update(font: environment.terminalFont, shell: s.terminalShell)
        gitPanel?.apply(settings: s)
        databasePanel?.apply(settings: s)
        reviewPanel?.apply(settings: s)
        workflowsSettingsChanged()   // before the agents: turning Agents off must first release the workflows' session manager
        agentSettingsChanged()
        codeReviewSettingsChanged()
        containersSettingsChanged()
        taskManagerSettingsChanged()
        applyBlameAnnotationsToAllEditors()
        updateStatusBar()
    }

    func editorConfigChanged() {
        for ctx in contexts.values { ctx.documents.forEach { $0.apply(settings: settings) } }
        updateStatusBar()
    }

    func scheduleStateSave() {
        saveStateTask?.cancel()
        saveStateTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.saveState()
        }
    }

    func saveState() {
        guard let current else { return }
        current.expandedFolders = fileTree.expandedPaths
        for ctx in contexts.values {
            state.worktrees[ctx.path] = ctx.snapshotState(terminalCount: terminalPanel.sessionCount(for: ctx.path))
        }
        // Forget state of worktrees that no longer exist.
        state.worktrees = state.worktrees.filter { FileManager.default.fileExists(atPath: $0.key) }
        if let f = window?.frame { state.windowFrame = NSStringFromRect(f) }
        environment.store.saveState(state, for: project)
    }

    // MARK: Window lifecycle

    func confirmCloseAll() -> Bool {
        confirmClose(contexts.values.flatMap(\.documents)) && databasePanel?.confirmClose() ?? true
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        let running = contexts.keys.reduce(0) { $0 + terminalPanel.runningCount(for: $1) }
        _ = running
        return confirmCloseAll()
    }

    func windowWillClose(_ notification: Notification) {
        shutdown()
        onClose?()
    }

    func windowDidResize(_ notification: Notification) { scheduleStateSave() }
    func windowDidBecomeKey(_ notification: Notification) { refreshGitStatus(debounce: 0.3); pullRequestsNeedRefresh() }
    func windowDidResignKey(_ notification: Notification) { autoSaveAll() }
    func windowDidMove(_ notification: Notification) { scheduleStateSave() }

    func shutdown() {
        didShutdown = true
        structureTask?.cancel()
        serverWaits.values.forEach { $0.cancel() }
        gitRefreshTask?.cancel()
        rescanTask?.cancel()
        saveState()
        watcher?.stop()
        terminalPanel.terminateAll()
        toolbarSessionPopover?.close()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if let settingsObserver { NotificationCenter.default.removeObserver(settingsObserver) }
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
        if let autoSaveObserver { NotificationCenter.default.removeObserver(autoSaveObserver) }
        let ctxs = Array(contexts.values)
        let db = databasePanel
        db?.saveConsoles()
        debugSession?.stopListening()
        shutdownWorkflows()
        shutdownAgents()
        Task {
            for c in ctxs { await c.shutdown() }
            await db?.shutdown()
        }
    }

    // MARK: Keyboard: double-shift

    private func installMonitors() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            if self.shiftTracker.handle(event) { self.searchEverywhere(nil) }
            return event
        }
    }

    // MARK: Menu validation

    @objc func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(openInOtherSplit(_:)) || item.action == #selector(openInSplitDown(_:))
            || item.action == #selector(splitRight(_:)) || item.action == #selector(splitDown(_:)) {
            return sideEditor == nil && current?.activeDocument != nil
        }
        if [#selector(unsplit(_:)), #selector(focusOtherSplit(_:)), #selector(moveToOtherSplit(_:)), #selector(rotateSplit(_:))].contains(item.action) {
            return sideEditor == nil && current?.panes.tree.isSplit == true
        }
        let editorActions: Set<Selector> = [
            #selector(goToLine(_:)), #selector(editorFind(_:)), #selector(editorReplace(_:)), #selector(toggleLineComment(_:)),
            #selector(duplicateLineAction(_:)), #selector(deleteLineAction(_:)), #selector(moveLineUp(_:)), #selector(moveLineDown(_:)),
            #selector(showCompletion(_:)), #selector(goToDefinition(_:)), #selector(findUsages(_:)), #selector(goToImplementation(_:)),
            #selector(fileStructure(_:)), #selector(saveDocument(_:)), #selector(showLocalHistory(_:)), #selector(closeTab(_:)), #selector(compareWithWorktree(_:)),
        ]
        if let a = item.action, editorActions.contains(a) { return current?.activeDocument != nil }
        if item.action == #selector(showFileHistory(_:)) { return repository != nil && current?.activeDocument != nil }
        if let enabled = agentMenuEnabled(item.action) { return enabled }
        if let enabled = reviewMenuEnabled(item.action) { return enabled }
        if let enabled = workflowsMenuEnabled(item.action) { return enabled }
        if item.action == #selector(showContainersTool(_:)) { return containersEnabled }
        if item.action == #selector(newWorktree(_:)) || item.action == #selector(showWorktreeSwitcher(_:)) { return repository != nil }
        if item.action == #selector(navigateBack(_:)) { return !(current?.backStack.isEmpty ?? true) }
        if item.action == #selector(navigateForward(_:)) { return !(current?.forwardStack.isEmpty ?? true) }
        return true
    }

    /// True when the key focus is inside the active editor (so editor shortcuts don't steal from the terminal).
    var editorHasFocus: Bool {
        guard let fr = window?.firstResponder as? NSView, let ed = current?.activeDocument?.editor else { return false }
        return fr.isDescendant(of: ed)
    }
}

// MARK: - Menu actions

extension ProjectWindowController: @MainActor ProjectActions {
    @objc func newFile(_ sender: Any?) {
        let base = current.activeDocument.map { ($0.path as NSString).deletingLastPathComponent } ?? current.path
        let form = FormPanel(title: "New File", message: "In \(relativePath(base).isEmpty ? "." : relativePath(base))",
                             fields: [.text("Name", placeholder: "name.php (sub/folders allowed)")], confirm: "Create")
        guard let r = form.runModal(), !r[0].isEmpty else { return }
        let path = (base as NSString).appendingPathComponent(r[0])
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: Data(FileTemplates.content(for: path, root: current.path).utf8))
        }
        fileTree.refresh(changedPaths: [path])
        openFile(path)
    }

    @objc func saveDocument(_ sender: Any?) { if let d = current.activeDocument { saveAsked([d]) } }
    @objc func saveAllDocuments(_ sender: Any?) { saveAsked(contexts.values.flatMap(\.documents).filter(\.isDirty)) }
    @objc func closeTab(_ sender: Any?) {
        if let side = sideEditor, side.pane.superview == nil { return }
        if !editorHasFocus, activeTool == .terminal, let fr = window?.firstResponder as? NSView, fr.isDescendant(of: terminalPanel) {
            terminalPanel.closeActiveSession(); return
        }
        if let d = current.activeDocument { close([d]) }
    }
    @objc func reopenClosedTab(_ sender: Any?) { if let p = current.closedTabs.popLast() { openFile(p) } }
    @objc func goToLine(_ sender: Any?) { focusedEditor?.showGoToLine() }
    @objc func editorFind(_ sender: Any?) { focusedEditor?.performFind() }
    @objc func editorReplace(_ sender: Any?) { focusedEditor?.performFindReplace() }
    @objc func toggleLineComment(_ sender: Any?) { edit { $0.toggleComment() } }
    @objc func duplicateLineAction(_ sender: Any?) { edit { $0.duplicateLine() } }
    @objc func deleteLineAction(_ sender: Any?) { edit(elsewhere: #selector(NSResponder.deleteToBeginningOfLine(_:))) { $0.deleteLine() } }
    @objc func moveLineUp(_ sender: Any?) { edit(elsewhere: #selector(NSResponder.moveParagraphBackwardAndModifySelection(_:))) { $0.moveLine(up: true) } }
    @objc func moveLineDown(_ sender: Any?) { edit(elsewhere: #selector(NSResponder.moveParagraphForwardAndModifySelection(_:))) { $0.moveLine(up: false) } }
    @objc func showCompletion(_ sender: Any?) { focusedEditor?.triggerCompletion() }
    @objc func showParameterInfo(_ sender: Any?) { focusedEditor?.showParameterInfo() }

    @objc func toggleTerminal(_ sender: Any?) { toggleBottomTool(.terminal) }
    @objc func newTerminal(_ sender: Any?) {
        if activeTool == .terminal, terminalPanel.sessionCount(for: current.path) > 0 { terminalPanel.newSession() } else { setBottomTool(.terminal) }
    }
    @objc func toggleSidebar(_ sender: Any?) { toggleTool(.project) }
    @objc func revealActiveFileInTree(_ sender: Any?) {
        guard let d = current.activeDocument else { return }
        if leftTool != .project { showTool(.project) }
        fileTree.reveal(path: d.path); fileTree.focus()
    }

    @objc func navigateBack(_ sender: Any?) {
        guard let entry = current.backStack.popLast() else { return }
        if let d = current.activeDocument { current.forwardStack.append((d.path, (focusedEditor ?? d.editor).selectedRange.location)) }
        jump(to: entry)
    }
    @objc func navigateForward(_ sender: Any?) {
        guard let entry = current.forwardStack.popLast() else { return }
        if let d = current.activeDocument { current.backStack.append((d.path, (focusedEditor ?? d.editor).selectedRange.location)) }
        jump(to: entry)
    }
    @objc func nextTab(_ sender: Any?) {
        stepTab(1)
    }
    @objc func previousTab(_ sender: Any?) {
        stepTab(-1)
    }

    @objc func findInProject(_ sender: Any?) { openFind(replacing: false) }
    @objc func replaceInProject(_ sender: Any?) { openFind(replacing: true) }

    private func openFind(replacing: Bool) {
        let sel = current.activeDocument.map { d -> String in
            let r = d.editor.selectedRange
            return r.length > 0 && r.length < 200 ? (d.text as NSString).substring(with: r) : ""
        } ?? ""
        setBottomTool(.find)
        findPanel.prepareFind(root: current.path, query: sel, replacing: replacing)
    }

    func runProjectSearch(_ q: String, caseSensitive: Bool, regex: Bool) {
        let root = current.path
        let excluded = settings.excludedFolders + projectSettings.excludedFolders
        let replacing = findPanel.isReplacing
        autoSaveAll()   // the search reads the files on disk
        projectSearchTask?.cancel()   // a slow earlier search must not land over this one
        projectSearchTask = Task { [weak self] in
            let found = await ProjectSearch.run(query: q, root: root, caseSensitive: caseSensitive, regex: regex, excluded: excluded, all: replacing)
            guard !Task.isCancelled else { return }
            self?.findPanel.set(results: found.lines, isCut: found.isCut)
        }
    }

    /// Shows a list with a title of its own (usages, comments to do), where a search still going on must not land.
    func showList(title: String, root: String, results: [ResultLine], empty: String) {
        projectSearchTask?.cancel()
        findPanel.show(title: title, root: root, results: results, empty: empty)
    }

    @objc func increaseFontSize(_ sender: Any?) { environment.update { $0.fontSize = min(32, $0.fontSize + 1) } }
    @objc func decreaseFontSize(_ sender: Any?) { environment.update { $0.fontSize = max(8, $0.fontSize - 1) } }

    @objc func reindexProject(_ sender: Any?) { startIndexing(current, force: true) }
}
