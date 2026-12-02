import AppKit
import IDEmCore
import IDEmEditor
import IDEmLSP
import IDEmIndex
import IDEmGit
import IDEmGitUI
import IDEmTerminal
import IDEmDatabase
import IDEmDebug
import IDEmReview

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
    var contexts: [String: WorktreeContext] = [:]
    var current: WorktreeContext!
    var settings: AppSettings { AppEnvironment.shared.settings }

    // Views
    let fileTree = FileTreeView()
    let editorArea = EditorArea()
    let editorArea2 = EditorArea()
    let editorSplit = NSSplitView()
    let statusBar = StatusBar()
    let mainSplit = NSSplitView()
    let rightSplit = NSSplitView()
    let bottomContainer = NSView()
    var terminalPanel: TerminalPanel!
    let findPanel = ResultsPanel()
    let problemsPanel = ResultsPanel()
    var gitPanel: GitToolWindow?
    var databasePanel: DatabasePanel?
    var debugSession: DebugSession?
    var debugPanel: DebugPanel?
    var activeTool: StatusBar.Tool?
    let palette = PaletteController()
    let worktreeButton = NSButton(title: "", target: nil, action: nil)

    // Background machinery
    var watcher: FileWatcher?
    var gitRefreshTask: Task<Void, Never>?
    var saveStateTask: Task<Void, Never>?
    var changeTasks: [String: Task<Void, Never>] = [:]
    var lintTasks: [String: Task<Void, Never>] = [:]
    var analysisTasks: [String: Task<Void, Never>] = [:]
    var shiftTracker = DoubleShiftTracker()
    var keyMonitor: Any?
    var settingsObserver: Any?
    var appearanceObserver: NSKeyValueObservation?
    var lastRunCommand: String?
    var httpWindows: [NSWindow] = []
    var testResultsPanel: TestResultsPanel?
    var reviewPanel: ReviewToolWindow?
    var testProcess: Process?
    var lastTestRun: (file: String?, filter: String?, python: Bool)?
    var autoSaveObserver: Any?
    var idleSaveTasks: [String: Task<Void, Never>] = [:]
    var blameCache: [String: [Int: BlameLine]] = [:]

    init(project: ProjectRecord) {
        self.project = project
        self.state = AppEnvironment.shared.store.loadState(for: project)
        self.projectSettings = AppEnvironment.shared.store.loadProjectSettings(root: project.rootPath)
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
        if let frame = state.windowFrame { window.setFrame(NSRectFromString(frame), display: false) } else { window.center() }
        window.setFrameAutosaveName("")
        installMonitors()
        installAutoSave()
        Task { await self.bootstrap() }
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Layout

    private func buildLayout() {
        guard let window else { return }
        let toolbar = NSToolbar(identifier: "IDEmProjectToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        window.titleVisibility = .hidden

        terminalPanel = TerminalPanel(shell: settings.terminalShell, font: AppEnvironment.shared.terminalFont)
        terminalPanel.onRequestHide = { [weak self] in self?.setBottomTool(nil) }

        let content = NSView()
        window.contentView = content

        mainSplit.isVertical = true
        mainSplit.dividerStyle = .thin
        mainSplit.delegate = self
        rightSplit.isVertical = false
        rightSplit.dividerStyle = .thin
        rightSplit.delegate = self

        fileTree.delegate = self
        editorSplit.isVertical = true
        editorSplit.dividerStyle = .thin
        editorSplit.addArrangedSubview(editorArea)
        editorSplit.addArrangedSubview(editorArea2)
        editorArea2.isHidden = true
        rightSplit.addArrangedSubview(editorSplit)
        rightSplit.addArrangedSubview(bottomContainer)
        mainSplit.addArrangedSubview(fileTree)
        mainSplit.addArrangedSubview(rightSplit)
        mainSplit.setHoldingPriority(.defaultLow + 10, forSubviewAt: 0)
        rightSplit.setHoldingPriority(.defaultLow + 10, forSubviewAt: 1)

        for v in [mainSplit, statusBar] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(v) }
        NSLayoutConstraint.activate([
            mainSplit.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor),
            mainSplit.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            mainSplit.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            mainSplit.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            statusBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])

        wireEditorArea(editorArea, pane: 0)
        wireEditorArea(editorArea2, pane: 1)

        statusBar.onTool = { [weak self] t in self?.toggleBottomTool(t) }
        statusBar.onBranchClick = { [weak self] in self?.showWorktreeSwitcher(nil) }
        statusBar.onServerClick = { [weak self] in self?.showServerStatus() }

        findPanel.onOpen = { [weak self] p, l, c, len in self?.openFile(p, line: l, column: c, length: len) }
        findPanel.onClose = { [weak self] in self?.setBottomTool(nil) }
        findPanel.onSearch = { [weak self] q, cs, re in self?.runProjectSearch(q, caseSensitive: cs, regex: re) }
        problemsPanel.onOpen = findPanel.onOpen
        problemsPanel.onClose = findPanel.onClose

        bottomContainer.isHidden = true

        settingsObserver = NotificationCenter.default.addObserver(forName: .idemSettingsChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.settingsChanged() }
        }
        appearanceObserver = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async { self?.terminalPanel.applyAppearance() }
        }
    }

    private var didInitialLayout = false
    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        guard !didInitialLayout else { return }
        didInitialLayout = true
        window?.layoutIfNeeded()
        let w = min(max(state.sidebarWidth, 180), 480)
        mainSplit.setPosition(CGFloat(w), ofDividerAt: 0)
        if state.terminalVisible { setBottomTool(.terminal) }
    }

    // MARK: Toolbar (worktree switcher in the title bar)

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.init("worktree"), .init("title"), .flexibleSpace, .init("search")] }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.init("title"), .init("worktree"), .flexibleSpace, .init("search")] }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        switch id.rawValue {
        case "title":
            let l = NSTextField(labelWithString: project.name)
            l.font = .systemFont(ofSize: 13, weight: .semibold)
            item.view = l
        case "worktree":
            worktreeButton.bezelStyle = .texturedRounded
            worktreeButton.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: nil)
            worktreeButton.imagePosition = .imageLeading
            worktreeButton.target = self
            worktreeButton.action = #selector(showWorktreeSwitcher(_:))
            worktreeButton.toolTip = "Worktrees (⌃⌘T)"
            item.view = worktreeButton
        case "search":
            item.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Search Everywhere")
            item.label = "Search"
            item.toolTip = "Search Everywhere (⇧⇧)"
            item.target = self
            item.action = #selector(searchEverywhere(_:))
            item.isBordered = true
        default: return nil
        }
        return item
    }

    // MARK: Bootstrap

    private func bootstrap() async {
        let root = project.rootPath
        if settings.isEnabled(.gitIntegration), let repo = await GitRepository.discover(path: root) {
            repository = repo
            worktrees = await loadWorktrees(repo) ?? []
        }
        var target = state.activeWorktreePath ?? root
        if !FileManager.default.fileExists(atPath: target) { target = root }
        if repository != nil, !worktrees.contains(where: { $0.path == target }), target != root { target = root }
        switchToWorktree(path: target, restoring: true)
        refreshGitStatus()
    }

    /// Worktrees with canonical paths (git reports /private/tmp, we use /tmp etc.).
    func loadWorktrees(_ repo: GitRepository) async -> [Worktree]? {
        guard let list = try? await repo.worktrees() else { return nil }
        return list.map { var w = $0; w.path = canonicalPath(w.path); return w }
    }

    func knowsWorktree(path: String) -> Bool { worktrees.contains { $0.path == path } }

    var cacheDirectory: URL {
        AppEnvironment.shared.cacheDirectory(forRepositoryIdentity: repository?.commonDir ?? project.rootPath)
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

    func switchToWorktree(path: String, restoring: Bool = false) {
        if let cur = current {
            if cur.path == path { return }
            autoSaveAll()
            cur.expandedFolders = fileTree.expandedPaths
            for d in cur.documents { cur.cursorOffsets[d.path] = d.editor.selectedRange.location }
            state.worktrees[cur.path] = cur.snapshotState(terminalCount: terminalPanel.sessionCount(for: cur.path))
            cur.becameInactive()
        }
        let ctx = context(for: path)
        ctx.title = title(forWorktree: path)
        current = ctx
        ctx.becameActive()
        state.activeWorktreePath = path

        let saved = state.state(for: path)
        if ctx.expandedFolders.isEmpty { ctx.expandedFolders = saved.expandedFolders }
        fileTree.setRoot(path: path, title: ctx.title, excluded: settings.excludedFolders + projectSettings.excludedFolders,
                         expanded: ctx.expandedFolders)

        if ctx.documents.isEmpty {
            for p in saved.openFiles where FileManager.default.fileExists(atPath: p) {
                _ = openDocument(p, in: ctx, activate: false)
            }
            ctx.cursorOffsets = saved.cursorOffsets
            if let a = saved.activeFile, let i = ctx.documents.firstIndex(where: { $0.path == a }) { ctx.activeIndex = i }
            else if !ctx.documents.isEmpty { ctx.activeIndex = 0 }
            for d in ctx.documents {
                if let off = saved.cursorOffsets[d.path] { d.editor.revealOffset(min(off, (d.text as NSString).length)) }
            }
        }
        refreshEditorArea()
        terminalPanel.show(worktreePath: path, createIfEmpty: activeTool == .terminal)
        gitPanel?.setWorktree(path)
        reviewPanel?.setWorktree(path)

        watcher?.stop()
        watcher = FileWatcher(path: path) { [weak self] paths in self?.filesChanged(paths) }
        updateWindowTitle()
        updateStatusBar()
        refreshGitStatus()
        if !restoring { scheduleStateSave() }
        ctx.activeDocument?.editor.focus()
    }

    func updateWindowTitle() {
        guard let window else { return }
        let wt = current.title
        worktreeButton.title = repository == nil ? "No Git" : wt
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
        guard let text = Document.read(path) else {
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
            return nil
        }
        let doc = Document(path: path, text: text, settings: settings)
        doc.editor.delegate = self
        doc.onDirtyChange = { [weak self] in
            guard let self else { return }
            self.editorArea.updateDirty(documents: self.current.documents(inPane: 0))
            self.editorArea2.updateDirty(documents: self.current.documents(inPane: 1))
            self.window?.isDocumentEdited = self.contexts.values.contains { $0.documents.contains { $0.isDirty } }
        }
        ctx.pane[path] = ctx.focusedPane
        let insertAt = ctx.activeIndex >= 0 ? min(ctx.activeIndex + 1, ctx.documents.count) : ctx.documents.count
        ctx.documents.insert(doc, at: insertAt)
        if activate { ctx.activeIndex = insertAt } else if ctx.activeIndex >= insertAt { ctx.activeIndex += 1 }
        ctx.closedTabs.removeAll { $0 == path }
        documentOpened(doc, in: ctx)
        return doc
    }

    /// Opens (or focuses) a file in the current worktree, optionally jumping to a position.
    func openFile(_ rawPath: String, line: Int? = nil, column: Int = 0, length: Int = 0, recordHistory: Bool = true) {
        let path = canonicalPath(rawPath)
        // A file from another worktree of this repo → switch worktree first.
        if !path.hasPrefix(current.path + "/"), let wt = worktrees.first(where: { path.hasPrefix($0.path + "/") }), wt.path != current.path {
            switchToWorktree(path: wt.path)
        }
        if recordHistory { pushHistory() }
        guard let doc = openDocument(path, in: current) else { return }
        refreshEditorArea()
        if let line {
            let start = TextPosition(line: line, character: column)
            doc.editor.reveal(TextRange(start: start, end: TextPosition(line: line, character: column + length)), select: true)
        }
        doc.editor.focus()
        scheduleStateSave()
    }

    func refreshEditorArea() {
        if let d = current.activeDocument {
            current.touchRecent(d.path)
            current.focusedPane = current.pane[d.path] ?? 0
            current.paneActive[current.focusedPane] = d.path
        }
        for (p, area) in [(0, editorArea), (1, editorArea2)] {
            let docs = current.documents(inPane: p)
            let active = docs.firstIndex { $0.path == current.paneActive[p] } ?? (docs.isEmpty ? -1 : 0)
            let ctx = current!
            area.show(documents: docs, active: active, editorFor: { ctx.view(of: $0, inPane: p) })
        }
        let showSecond = !current.documents(inPane: 1).isEmpty
        if editorArea2.isHidden == showSecond {
            editorArea2.isHidden = !showSecond
            editorSplit.adjustSubviews()
            if showSecond {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.editorSplit.layoutSubtreeIfNeeded()
                    self.editorSplit.setPosition(self.editorSplit.bounds.width / 2, ofDividerAt: 0)
                }
            }
        }
        updateWindowTitle()
        updateStatusBar()
        updateBlame()
    }

    func activateTab(_ i: Int) {
        guard current.documents.indices.contains(i) else { return }
        if i != current.activeIndex { autoSave(current.activeDocument) }
        current.activeIndex = i
        refreshEditorArea()
        current.activeDocument?.editor.focus()
        scheduleStateSave()
    }

    func confirmClose(_ docs: [Document]) -> Bool {
        let dirty = docs.filter(\.isDirty)
        guard !dirty.isEmpty else { return true }
        let a = NSAlert()
        a.messageText = dirty.count == 1 ? "Save changes to “\(dirty[0].name)”?" : "Save changes to \(dirty.count) files?"
        a.informativeText = "Your changes will be lost if you don't save them."
        a.addButton(withTitle: "Save")
        a.addButton(withTitle: "Cancel")
        a.addButton(withTitle: "Don't Save")
        switch a.runModal() {
        case .alertFirstButtonReturn:
            for d in dirty { save(d) }
            return true
        case .alertThirdButtonReturn: return true
        default: return false
        }
    }

    func closeTab(at i: Int) {
        guard current.documents.indices.contains(i) else { return }
        let doc = current.documents[i]
        guard confirmClose([doc]) else { return }
        current.documents.remove(at: i)
        current.closedTabs.append(doc.path)
        current.cursorOffsets[doc.path] = doc.editor.selectedRange.location
        documentClosed(doc, in: current)
        if current.activeIndex >= current.documents.count { current.activeIndex = current.documents.count - 1 }
        else if i < current.activeIndex { current.activeIndex -= 1 }
        refreshEditorArea()
        current.activeDocument?.editor.focus()
        scheduleStateSave()
    }

    func closeOthers(keeping i: Int) {
        guard current.documents.indices.contains(i) else { return }
        let keep = current.documents[i]
        let others = current.documents.filter { $0 !== keep }
        guard confirmClose(others) else { return }
        others.forEach { documentClosed($0, in: current) }
        current.documents = [keep]
        current.activeIndex = 0
        refreshEditorArea()
        scheduleStateSave()
    }

    func closeAllTabs() {
        guard confirmClose(current.documents) else { return }
        current.documents.forEach { documentClosed($0, in: current) }
        current.documents = []
        current.activeIndex = -1
        refreshEditorArea()
        scheduleStateSave()
    }

    func save(_ doc: Document) {
        do {
            try doc.save()
            LocalHistory.record(path: doc.path, text: doc.text)
            documentSaved(doc)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    // MARK: Navigation history

    func pushHistory() {
        guard let d = current.activeDocument else { return }
        let entry = (d.path, d.editor.selectedRange.location)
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

    // MARK: Bottom tool windows

    func toggleBottomTool(_ tool: StatusBar.Tool) {
        setBottomTool(activeTool == tool ? nil : tool)
    }

    func setBottomTool(_ tool: StatusBar.Tool?) {
        bottomContainer.subviews.forEach { $0.removeFromSuperview() }
        activeTool = tool
        statusBar.setActiveTool(tool)
        state.terminalVisible = tool == .terminal
        guard let tool else {
            bottomContainer.isHidden = true
            rightSplit.adjustSubviews()
            current?.activeDocument?.editor.focus()
            return
        }
        let view: NSView
        switch tool {
        case .terminal:
            view = terminalPanel
            if let current { terminalPanel.show(worktreePath: current.path, createIfEmpty: true) }
        case .find: view = findPanel
        case .problems:
            view = problemsPanel
            refreshProblemsPanel()
        case .git:
            if gitPanel == nil, let current {
                let g = GitToolWindow(worktreePath: current.path, settings: settings)
                g.onOpenFile = { [weak self] p, l in self?.openFile(p, line: l) }
                g.onRepositoryChanged = { [weak self] in self?.repositoryChanged() }
                gitPanel = g
            }
            view = gitPanel ?? NSView()
        case .database:
            if databasePanel == nil {
                let storeURL = AppEnvironment.shared.store.baseURL.appendingPathComponent("projects/\(project.id.uuidString)-databases.json")
                databasePanel = DatabasePanel(store: ConnectionStore(fileURL: storeURL), projectRoot: project.rootPath, settings: settings)
            }
            view = databasePanel ?? NSView()
        case .debug:
            _ = ensureDebugSession()
            view = debugPanel ?? NSView()
        case .tests:
            view = testsPanel
        case .review:
            if reviewPanel == nil, let current {
                let r = ReviewToolWindow(worktreePath: current.path, settings: settings)
                r.onOpenFile = { [weak self] p, l in self?.openFile(p, line: l) }
                r.onCheckoutInWorktree = { [weak self] branch, remoteRef in self?.checkoutReviewBranch(branch, remoteRef: remoteRef) }
                reviewPanel = r
            }
            view = reviewPanel ?? NSView()
        }
        view.translatesAutoresizingMaskIntoConstraints = false
        bottomContainer.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: bottomContainer.topAnchor),
            view.leadingAnchor.constraint(equalTo: bottomContainer.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: bottomContainer.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: bottomContainer.bottomAnchor),
        ])
        let wasHidden = bottomContainer.isHidden
        bottomContainer.isHidden = false
        if wasHidden { rightSplit.adjustSubviews() }
        let big = tool == .database || tool == .git || tool == .debug || tool == .tests || tool == .review
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let total = self.rightSplit.bounds.height
            let currentH = self.bottomContainer.frame.height
            var h = wasHidden ? CGFloat(self.state.terminalHeight) : currentH
            if big { h = max(h, total * 0.45) }
            if wasHidden || abs(h - currentH) > 1 { self.rightSplit.setPosition(total - h, ofDividerAt: 0) }
        }
        if tool == .terminal { terminalPanel.focusActive() }
    }

    // MARK: NSSplitViewDelegate

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt i: Int) -> CGFloat {
        splitView === mainSplit ? 140 : 120
    }
    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt i: Int) -> CGFloat {
        splitView === mainSplit ? splitView.bounds.width * 0.6 : splitView.bounds.height - 80
    }
    func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool { subview === fileTree }
    func splitViewDidResizeSubviews(_ notification: Notification) {
        guard didInitialLayout else { return }
        if !fileTree.isHidden, fileTree.frame.width > 0 { state.sidebarWidth = Double(fileTree.frame.width) }
        if !bottomContainer.isHidden, bottomContainer.frame.height > 60, activeTool == .terminal || activeTool == .find {
            state.terminalHeight = Double(bottomContainer.frame.height)
        }
    }

    // MARK: FileTreeDelegate

    func fileTree(_ tree: FileTreeView, open path: String) { openFile(path) }
    func fileTree(_ tree: FileTreeView, openTerminalAt path: String) {
        setBottomTool(.terminal)
        terminalPanel.send("cd \(shellQuote(path))\n")
    }
    func fileTreeDidChangeFiles(_ tree: FileTreeView) { current.invalidateFileList() }

    func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    // MARK: File system events

    func filesChanged(_ rawPaths: [String]) {
        let paths = rawPaths.map(canonicalPath)
        let relevant = paths.filter { !$0.contains("/.git/") || $0.hasSuffix("/HEAD") || $0.hasSuffix("/index") }
        let gitInternal = paths.contains { $0.contains("/.git/") || $0.contains("/.git") }
        let visible = relevant.filter { !$0.contains("/.git/") }
        if !visible.isEmpty {
            fileTree.refresh(changedPaths: visible)
            current.invalidateFileList()
        }
        for p in visible {
            if let doc = current.document(for: p), doc.reloadFromDiskIfClean() {
                documentReloaded(doc)
            }
            if p.hasSuffix(".php"), let index = current.index {
                if FileManager.default.fileExists(atPath: p) {
                    if let text = Document.read(p) { Task { await index.update(path: p, text: text) } }
                } else {
                    Task { await index.remove(path: p) }
                }
            }
        }
        if visible.contains(where: { $0.hasSuffix(".php") || $0.hasSuffix(".yaml") || $0.hasSuffix(".yml") || $0.hasSuffix(".twig") || $0.contains("/.env") }) {
            current.navigator?.refresh()
        }
        if !visible.isEmpty || gitInternal { refreshGitStatus(debounce: 0.8) }
    }

    func repositoryChanged() {
        Task {
            if let repo = repository { worktrees = await loadWorktrees(repo) ?? worktrees }
            current.title = title(forWorktree: current.path)
            updateWindowTitle()
            for d in current.documents { d.headLoaded = false; refreshLineChanges(d) }
            refreshGitStatus()
        }
    }

    // MARK: Git status

    func refreshGitStatus(debounce: Double = 0) {
        guard let repo = repository else { updateStatusBar(); return }
        gitRefreshTask?.cancel()
        let path = current.path
        gitRefreshTask = Task { [weak self] in
            if debounce > 0 { try? await Task.sleep(nanoseconds: UInt64(debounce * 1e9)) }
            guard !Task.isCancelled else { return }
            let status = try? await repo.status(in: path)
            guard let self, !Task.isCancelled else { return }
            self.contexts[path]?.gitStatus = status
            if path == self.current.path {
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
        guard let current else { return }
        if repository != nil {
            let st = current.gitStatus
            var t = st?.branch ?? current.title
            if let st {
                if st.ahead > 0 { t += " ↑\(st.ahead)" }
                if st.behind > 0 { t += " ↓\(st.behind)" }
                if st.changedCount > 0 { t += " · \(st.changedCount) changed" }
            }
            let others = worktrees.count > 1 ? "  (\(worktrees.count) worktrees)" : ""
            statusBar.branch.title = t + others
            statusBar.branch.isHidden = false
        } else {
            statusBar.branch.isHidden = true
        }
        if let p = current.indexProgress, !current.indexReady {
            statusBar.progress.stringValue = "Indexing \(p.done)/\(p.total)"
            statusBar.setBusy(true)
        } else {
            statusBar.progress.stringValue = ""
            statusBar.setBusy(false)
        }
        if let d = current.activeDocument {
            let pos = d.editor.cursorPosition
            statusBar.position.stringValue = "\(pos.line + 1):\(pos.character + 1)"
            statusBar.language.stringValue = d.language.displayName
            statusBar.indent.stringValue = settings.insertSpaces ? "\(settings.tabWidth) spaces" : "Tab"
            let errors = d.diagnostics.filter { $0.severity == .error }.count
            let warnings = d.diagnostics.filter { $0.severity == .warning }.count
            statusBar.problems.stringValue = errors + warnings == 0 ? "" : "⛔ \(errors)  ⚠︎ \(warnings)"
            let st = current.lsp.status(for: d.language)
            switch st {
            case .running: statusBar.server.title = "● \(serverName(for: d.language))"; statusBar.server.contentTintColor = .systemGreen
            case .starting: statusBar.server.title = "◌ \(serverName(for: d.language))"; statusBar.server.contentTintColor = .secondaryLabelColor
            case .notInstalled: statusBar.server.title = "⚠︎ \(serverName(for: d.language)) not installed"; statusBar.server.contentTintColor = .systemOrange
            case .failed: statusBar.server.title = "✕ \(serverName(for: d.language))"; statusBar.server.contentTintColor = .systemRed
            case .stopped: statusBar.server.title = ""
            }
            statusBar.server.isHidden = statusBar.server.title.isEmpty
        } else {
            for l in [statusBar.position, statusBar.language, statusBar.indent, statusBar.problems] { l.stringValue = "" }
            statusBar.server.isHidden = true
        }
    }

    func serverName(for lang: Language) -> String {
        switch lang {
        case .php, .blade: return settings.phpServer.executable
        case .python: return settings.pythonServer.executable
        case .javascript, .typescript: return settings.jsServer.executable
        default: return ""
        }
    }

    func showServerStatus() {
        guard let d = current.activeDocument else { return }
        let a = NSAlert()
        a.messageText = "\(serverName(for: d.language)) — language server"
        switch current.lsp.status(for: d.language) {
        case .notInstalled(let hint):
            a.informativeText = "Not installed. Install it with:\n\n\(hint)\n\nThen reopen the file. You can switch servers or turn intelligence off in Settings → Plugins."
            a.addButton(withTitle: "Install in Terminal")
            a.addButton(withTitle: "Close")
            if a.runModal() == .alertFirstButtonReturn {
                setBottomTool(.terminal)
                terminalPanel.send(hint + "\n")
            }
            return
        case .failed(let msg): a.informativeText = "The server failed:\n\(msg)"
        case .running: a.informativeText = "Running for \(current.path)"
        case .starting: a.informativeText = "Starting…"
        case .stopped: a.informativeText = "Stopped. It starts automatically when you open a file."
        }
        a.runModal()
    }

    // MARK: Settings & persistence

    func settingsChanged() {
        let s = settings
        for ctx in contexts.values {
            for d in ctx.documents { d.allEditors.forEach { $0.apply(settings: s) } }
            ctx.lsp.update(settings: s, disabledPlugins: projectSettings.disabledPlugins)
        }
        terminalPanel.update(font: AppEnvironment.shared.terminalFont, shell: s.terminalShell)
        gitPanel?.apply(settings: s)
        databasePanel?.apply(settings: s)
        reviewPanel?.apply(settings: s)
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
        AppEnvironment.shared.store.saveState(state, for: project)
    }

    // MARK: Window lifecycle

    func confirmCloseAll() -> Bool {
        confirmClose(contexts.values.flatMap(\.documents))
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
    func windowDidResignKey(_ notification: Notification) { autoSaveAll() }
    func windowDidMove(_ notification: Notification) { scheduleStateSave() }

    func shutdown() {
        saveState()
        watcher?.stop()
        terminalPanel.terminateAll()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if let settingsObserver { NotificationCenter.default.removeObserver(settingsObserver) }
        if let autoSaveObserver { NotificationCenter.default.removeObserver(autoSaveObserver) }
        let ctxs = Array(contexts.values)
        let db = databasePanel
        debugSession?.stopListening()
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
        let editorActions: Set<Selector> = [
            #selector(goToLine(_:)), #selector(editorFind(_:)), #selector(editorReplace(_:)), #selector(toggleLineComment(_:)),
            #selector(duplicateLineAction(_:)), #selector(deleteLineAction(_:)), #selector(moveLineUp(_:)), #selector(moveLineDown(_:)),
            #selector(showCompletion(_:)), #selector(goToDefinition(_:)), #selector(findUsages(_:)), #selector(goToImplementation(_:)),
            #selector(fileStructure(_:)), #selector(saveDocument(_:)), #selector(closeTab(_:)), #selector(compareWithWorktree(_:)),
        ]
        if let a = item.action, editorActions.contains(a) { return current?.activeDocument != nil }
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

extension ProjectWindowController: ProjectActions {
    @objc func newFile(_ sender: Any?) {
        let base = current.activeDocument.map { ($0.path as NSString).deletingLastPathComponent } ?? current.path
        let a = NSAlert()
        a.messageText = "New File"
        a.informativeText = "In \(relativePath(base).isEmpty ? "." : relativePath(base))"
        let tf = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        tf.placeholderString = "name.php (sub/folders allowed)"
        a.accessoryView = tf
        a.addButton(withTitle: "Create"); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = tf
        guard a.runModal() == .alertFirstButtonReturn, !tf.stringValue.isEmpty else { return }
        let path = (base as NSString).appendingPathComponent(tf.stringValue)
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: Data(FileTemplates.content(for: path, root: current.path).utf8))
        }
        fileTree.refresh(changedPaths: [path])
        openFile(path)
    }

    @objc func saveDocument(_ sender: Any?) { if let d = current.activeDocument { save(d) } }
    @objc func saveAllDocuments(_ sender: Any?) { for c in contexts.values { for d in c.documents where d.isDirty { save(d) } } }
    @objc func closeTab(_ sender: Any?) {
        if !editorHasFocus, activeTool == .terminal, let fr = window?.firstResponder as? NSView, fr.isDescendant(of: terminalPanel) {
            terminalPanel.closeActiveSession(); return
        }
        closeTab(at: current.activeIndex)
    }
    @objc func reopenClosedTab(_ sender: Any?) { if let p = current.closedTabs.popLast() { openFile(p) } }
    @objc func goToLine(_ sender: Any?) { focusedEditor?.showGoToLine() }
    @objc func editorFind(_ sender: Any?) { focusedEditor?.performFind() }
    @objc func editorReplace(_ sender: Any?) { focusedEditor?.performFindReplace() }
    @objc func toggleLineComment(_ sender: Any?) { focusedEditor?.toggleComment() }
    @objc func duplicateLineAction(_ sender: Any?) { focusedEditor?.duplicateLine() }
    @objc func deleteLineAction(_ sender: Any?) { focusedEditor?.deleteLine() }
    @objc func moveLineUp(_ sender: Any?) { focusedEditor?.moveLine(up: true) }
    @objc func moveLineDown(_ sender: Any?) { focusedEditor?.moveLine(up: false) }
    @objc func showCompletion(_ sender: Any?) { focusedEditor?.triggerCompletion() }

    @objc func toggleTerminal(_ sender: Any?) { toggleBottomTool(.terminal) }
    @objc func newTerminal(_ sender: Any?) {
        if activeTool == .terminal, terminalPanel.sessionCount(for: current.path) > 0 { terminalPanel.newSession() } else { setBottomTool(.terminal) }
    }
    @objc func toggleSidebar(_ sender: Any?) {
        let collapsed = mainSplit.isSubviewCollapsed(fileTree)
        mainSplit.setPosition(collapsed ? CGFloat(state.sidebarWidth) : 0, ofDividerAt: 0)
        if collapsed { fileTree.focus() }
    }
    @objc func revealActiveFileInTree(_ sender: Any?) { if let d = current.activeDocument { fileTree.reveal(path: d.path); fileTree.focus() } }

    @objc func navigateBack(_ sender: Any?) {
        guard let entry = current.backStack.popLast() else { return }
        if let d = current.activeDocument { current.forwardStack.append((d.path, d.editor.selectedRange.location)) }
        jump(to: entry)
    }
    @objc func navigateForward(_ sender: Any?) {
        guard let entry = current.forwardStack.popLast() else { return }
        if let d = current.activeDocument { current.backStack.append((d.path, d.editor.selectedRange.location)) }
        jump(to: entry)
    }
    @objc func nextTab(_ sender: Any?) {
        guard !current.documents.isEmpty else { return }
        activateTab((current.activeIndex + 1) % current.documents.count)
    }
    @objc func previousTab(_ sender: Any?) {
        guard !current.documents.isEmpty else { return }
        activateTab((current.activeIndex - 1 + current.documents.count) % current.documents.count)
    }

    @objc func findInProject(_ sender: Any?) {
        let sel = current.activeDocument.map { d -> String in
            let r = d.editor.selectedRange
            return r.length > 0 && r.length < 200 ? (d.text as NSString).substring(with: r) : ""
        } ?? ""
        setBottomTool(.find)
        findPanel.prepareFind(root: current.path, query: sel)
    }

    func runProjectSearch(_ q: String, caseSensitive: Bool, regex: Bool) {
        let root = current.path
        let excluded = settings.excludedFolders + projectSettings.excludedFolders
        Task {
            let results = await ProjectSearch.run(query: q, root: root, caseSensitive: caseSensitive, regex: regex, excluded: excluded)
            findPanel.set(results: results)
        }
    }

    @objc func increaseFontSize(_ sender: Any?) { AppEnvironment.shared.update { $0.fontSize = min(32, $0.fontSize + 1) } }
    @objc func decreaseFontSize(_ sender: Any?) { AppEnvironment.shared.update { $0.fontSize = max(8, $0.fontSize - 1) } }

    @objc func reindexProject(_ sender: Any?) { startIndexing(current, force: true) }
}

/// Detects a quick double tap of Shift (Search Everywhere).
struct DoubleShiftTracker {
    private var lastShiftUp: TimeInterval = 0
    private var shiftDown = false
    private var dirty = false

    mutating func handle(_ event: NSEvent) -> Bool {
        if event.type == .keyDown { dirty = true; lastShiftUp = 0; return false }
        let shift = event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .shift
        let none = event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty
        if shift && !shiftDown { shiftDown = true; dirty = false; return false }
        if none && shiftDown {
            shiftDown = false
            if dirty { lastShiftUp = 0; return false }
            let now = event.timestamp
            if lastShiftUp > 0 && now - lastShiftUp < 0.4 { lastShiftUp = 0; return true }
            lastShiftUp = now
            return false
        }
        if !shift && !none { dirty = true; shiftDown = false }
        return false
    }
}
