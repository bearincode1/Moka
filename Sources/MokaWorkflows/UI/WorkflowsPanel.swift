import AppKit
import MokaCodeReview
import MokaCore

/// The Workflows tool window: the sidebar (Runs above Recipes) and, for the selection, the run view or the recipe
/// editor.
@MainActor public final class WorkflowsPanel: ThemedView, NSSplitViewDelegate {
    /// Asks before a recipe file is deleted: message, informative text, the button that confirms, and the answer.
    typealias Confirm = (_ message: String, _ informative: String, _ button: String, _ done: @escaping (Bool) -> Void) -> Void
    /// Shows why a recipe could not be deleted: the title and the message.
    typealias Report = (_ title: String, _ message: String) -> Void

    /// Open a session in the Agents tab.
    public var onOpenSession: ((UUID) -> Void)?
    /// Open a file (absolute path) at a 1-based line.
    public var onOpenFile: ((String, Int) -> Void)?
    /// Switch to Worktree in the run's header: makes this path Moka's active worktree.
    public var onSwitchWorktree: ((String) -> Void)?
    /// The worktree Moka is on, for that button.
    public var currentWorktree: String? { didSet { runView?.currentWorktree = currentWorktree } }
    /// Finish a run: receives its anchor session, for the existing finish sheet.
    public var onFinish: ((UUID) -> Void)?
    /// Builds the live transcript of a session (the app supplies `SessionTranscriptPane`).
    public var makeSessionView: ((UUID) -> NSView?)?
    /// After a run is deleted: the sessions it owned to delete, and its anchor, whose deletion removes the worktree and
    /// branch when the user chose so.
    public var onDeleted: ((WorkflowRunDeletion) -> Void)?
    /// ▶ on a recipe row, or Run… in the recipe editor.
    public var onLaunch: ((RecipeEntry) -> Void)? { didSet { sidebar.onLaunch = onLaunch } }
    /// Open JSON in the recipe editor: the recipe's file.
    public var onOpenJSON: ((URL) -> Void)?
    /// Roles… under Recipes, or "Edit roles…" in the inspector's role picker: the roles sheet. Its changes come back
    /// through the library (`reloadRecipes`).
    public var onEditRoles: (() -> Void)?
    /// The recipe editor's inspector: profiles, their models, and the agent each role runs in this project.
    public var agents = InspectorAgents()
    /// Tests replace them.
    var confirm: Confirm = { _, _, _, _ in }
    var report: Report = { _, _ in }

    private enum Selection: Equatable { case run(UUID), recipe(String) }

    private let runner: WorkflowRunner
    private let library: WorkflowLibrary
    /// For the run view's Files tab.
    private let git: WorkflowGit
    let sidebar = WorkflowSidebar()
    private let split = ThemedSplitView()
    /// The sidebar's width as the user last dragged it, kept across launches.
    nonisolated private static let sidebarWidthKey = "MokaWorkflowsSidebarWidth"
    /// The sidebar's width before the user drags it (Folio II).
    static let initialSidebarWidth: CGFloat = 212
    private var sidebarWidth: CGFloat = {
        let saved = UserDefaults.standard.double(forKey: WorkflowsPanel.sidebarWidthKey)
        return saved >= 200 ? saved : WorkflowsPanel.initialSidebarWidth
    }()
    private let right = ThemedView()
    /// Holds the sidebar at the user's width. It follows every drag of the divider: a fixed constant here pinned the
    /// sidebar at one width, so drags snapped back and any relayout of the detail (opening Transcript) jumped it again.
    private lazy var sidebarWidthConstraint = sidebar.widthAnchor.constraint(equalToConstant: sidebarWidth)
        .withPriority(.init(400))
    /// The selected run's view.
    private(set) var runView: RunView?
    /// The selected recipe's editor.
    private(set) var editor: RecipeEditorView?
    private let placeholder = WrapLabel("Select a run, or launch a recipe with ▶.", font: WF.text(14),
                                        color: RV.secondary)
    private var selection: Selection?
    private var observerToken: ObserverToken?
    /// The open "Run Recipe…" chooser, until a recipe is chosen.
    private(set) var recipeChooser: RecipeChooser?

    public init(runner: WorkflowRunner, library: WorkflowLibrary, git: WorkflowGit) {
        self.runner = runner
        self.library = library
        self.git = git
        super.init(frame: NSRect(x: 0, y: 0, width: 1000, height: 600))
        confirm = { [weak self] message, informative, button, done in self?.ask(message, informative, button, done) }
        report = { [weak self] title, message in self?.showError(title, message) }
        build()
        sidebar.set(runs: runner.runs)
        sidebar.set(recipes: library.recipes)
        observerToken = runner.addObserver { [weak self] _ in self?.runsChanged() }
        if let first = sidebar.listedRunIDs.first { select(run: first) } else { refreshContent() }
    }
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let token = observerToken {
            let runner = runner
            Task { @MainActor in runner.removeObserver(token) }
        }
    }

    // MARK: Public API

    public var detailCornerRadius: CGFloat {
        get { right.cornerRadius }
        set { right.cornerRadius = newValue }
    }

    /// Folio islands: the runs list and the detail are rounded surfaces of their own, `gap` apart (nil: one divider).
    public func applyIslands(radius: CGFloat, gap: CGFloat?) {
        sidebar.cornerRadius = radius
        right.cornerRadius = radius
        split.islandGap = gap
    }

    public var isSidebarHidden: Bool {
        get { sidebar.isHidden }
        set {
            guard newValue != sidebar.isHidden else { return }
            if newValue { sidebarWidth = sidebar.frame.width }
            sidebar.isHidden = newValue
            split.adjustSubviews()
            if !newValue, sidebarWidth >= 200 {
                sidebarWidthConstraint.constant = sidebarWidth
                split.setPosition(sidebarWidth, ofDividerAt: 0)
            }
        }
    }

    /// The run shown in the content area.
    public var selectedRunID: UUID? { if case .run(let id) = selection { return id }; return nil }

    public func select(run id: UUID) {
        guard runner.run(id) != nil else { return }
        selection = .run(id)
        sidebar.select(run: id)
        refreshContent()
    }

    /// Selects a recipe by its entry id (`<scope>/<name>`).
    public func select(recipe id: String) {
        guard library.recipes.contains(where: { $0.id == id }) else { return }
        selection = .recipe(id)
        sidebar.select(recipe: id)
        refreshContent()
    }

    /// Shows the recipe chooser beside the Recipes list; `onChoose` receives the recipe the user picks.
    public func chooseRecipe(_ onChoose: @escaping (RecipeEntry) -> Void) {
        recipeChooser?.close()
        let chooser = RecipeChooser(recipes: library.recipes)
        chooser.onChoose = { [weak self] entry in
            self?.recipeChooser = nil
            onChoose(entry)
        }
        recipeChooser = chooser
        // The panel may have just been shown: lay it out so the anchor has its frame.
        window?.contentView?.layoutSubtreeIfNeeded()
        let anchors: [NSView?] = [sidebar.recipesSection, self, window?.contentView]
        guard let anchor = anchors.compactMap({ $0 }).first(where: {
            $0.window != nil && !$0.isHiddenOrHasHiddenAncestor && !$0.bounds.isEmpty
        }) else { return }
        if anchor === sidebar.recipesSection {
            chooser.show(relativeTo: anchor.bounds, of: anchor, edge: .maxX)
        } else {
            // No Recipes list to point at: the middle of the panel (or window).
            chooser.show(relativeTo: NSRect(x: anchor.bounds.midX, y: anchor.bounds.midY, width: 1, height: 1), of: anchor,
                         edge: .maxY)
        }
    }

    /// Re-reads the library's recipes (after it reloaded them); the open editor re-reads its file.
    public func reloadRecipes() {
        sidebar.set(recipes: library.recipes)
        if case .recipe(let id) = selection, !library.recipes.contains(where: { $0.id == id }) {
            selection = nil
            sidebar.clearSelection()
        }
        refreshContent()
        editor?.reloadFromDisk()
    }

    // MARK: Test hooks

    var contentTitle: String { editor?.titleText ?? "" }
    var contentSubtitle: String { editor?.subtitleText ?? "" }
    var contentRows: [String] { editor?.outline.rowTexts ?? [] }

    // MARK: Changes

    private func runsChanged() {
        sidebar.set(runs: runner.runs)
        if let id = selectedRunID, runner.run(id) == nil {
            selection = nil
            sidebar.clearSelection()
        }
        refreshContent()
    }

    /// A run: its run view (kept while the same run stays selected; it follows the runner itself). A recipe: its editor
    /// (kept while the same recipe stays selected; a pending save is written when it goes).
    private func refreshContent() {
        var run: UUID?
        var recipe: RecipeEntry?
        switch selection {
        case .run(let id): run = runner.run(id) != nil ? id : nil
        case .recipe(let id): recipe = library.recipes.first { $0.id == id }
        case nil: break
        }
        if runView?.runID != run {
            runView?.removeFromSuperview()
            runView = run.map(makeRunView)
        }
        if editor?.entry.id != recipe?.id {
            editor?.flushPendingSave()
            editor?.removeFromSuperview()
            editor = recipe.map(makeEditor)
        }
        placeholder.isHidden = run != nil || recipe != nil
    }

    private func makeEditor(_ entry: RecipeEntry) -> RecipeEditorView {
        let library = library
        let view = RecipeEditorView(entry: entry, library: library, roles: { library.roles }, agents: agents)
        view.onRun = { [weak self] in self?.onLaunch?($0) }
        view.onOpenJSON = { [weak self] in self?.onOpenJSON?($0) }
        view.onEditRoles = { [weak self] in self?.onEditRoles?() }
        // A copy was written, or the recipe's file renamed: the library reads it, and the panel shows it.
        let show: (String) -> Void = { [weak self] id in
            guard let self else { return }
            self.library.reload()
            self.reloadRecipes()
            self.select(recipe: id)
        }
        view.onDuplicated = show
        view.onRenamed = show
        fillRight(with: view)
        return view
    }

    private func makeRunView(_ id: UUID) -> RunView {
        let view = RunView(runner: runner, runID: id, git: git)
        view.onOpenSession = { [weak self] in self?.onOpenSession?($0) }
        view.onOpenFile = { [weak self] path, line in self?.onOpenFile?(path, line) }
        view.onFinish = { [weak self] in self?.onFinish?($0) }
        view.onSwitchWorktree = { [weak self] in self?.onSwitchWorktree?($0) }
        view.currentWorktree = currentWorktree
        view.makeSessionView = { [weak self] in self?.makeSessionView?($0) }
        view.onDeleted = { [weak self] in self?.onDeleted?($0) }
        fillRight(with: view)
        return view
    }

    private func fillRight(with view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        right.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: right.topAnchor), view.bottomAnchor.constraint(equalTo: right.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: right.leadingAnchor), view.trailingAnchor.constraint(equalTo: right.trailingAnchor),
        ])
    }

    // MARK: New recipes

    private func createRecipe(named base: String, _ create: (String) throws -> URL) {
        let taken = Set(library.recipes.filter { $0.scope == .project }.map(\.name))
        var name = base
        var n = 2
        while taken.contains(name) { name = "\(base)-\(n)"; n += 1 }
        do {
            _ = try create(name)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could not create the recipe"
            alert.informativeText = error.localizedDescription
            if let window { alert.beginSheetModal(for: window, completionHandler: nil) } else { alert.runModal() }
            return
        }
        library.reload()
        reloadRecipes()
        select(recipe: "\(WorkflowScope.project.rawValue)/\(name)")
    }

    // MARK: Deleting a recipe

    /// Delete Recipe… on a project or user recipe: asks first, then deletes that scope's file only and reloads the
    /// library, so a recipe of the same name in a lower scope applies. The selection of a deleted recipe goes with it;
    /// the editor's edits not saved yet are dropped, its file being gone. A failure shows why and changes nothing.
    private func deleteRecipe(_ id: String) {
        guard let entry = library.recipes.first(where: { $0.id == id }) else { return }
        let scope = WorkflowStyle.scopeTitle(entry.scope).lowercased()
        confirm("Delete recipe “\(entry.name)”?",
                "The \(scope) copy of this recipe is deleted from disk. This cannot be undone.", "Delete") { [weak self] ok in
            guard ok, let self else { return }
            do {
                try self.library.deleteRecipe(id: id)
            } catch {
                self.report("Could not delete the recipe", error.localizedDescription)
                return
            }
            self.library.reload()
            self.reloadRecipes()
        }
    }

    private func ask(_ message: String, _ informative: String, _ button: String, _ done: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = informative
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        let finish: (NSApplication.ModalResponse) -> Void = { done($0 == .alertFirstButtonReturn) }
        if let window { alert.beginSheetModal(for: window, completionHandler: finish) } else { finish(alert.runModal()) }
    }

    private func showError(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        if let window { alert.beginSheetModal(for: window, completionHandler: nil) } else { alert.runModal() }
    }

    // MARK: Layout

    private func build() {
        fill = { _ in .clear }
        sidebar.onSelectRun = { [weak self] id in self?.select(run: id) }
        sidebar.onSelectRecipe = { [weak self] id in self?.select(recipe: id) }
        sidebar.onEditRoles = { [weak self] in self?.onEditRoles?() }
        sidebar.onNewRun = { [weak self] in
            self?.chooseRecipe { [weak self] entry in self?.onLaunch?(entry) }
        }
        sidebar.onNewBlank = { [weak self] in
            guard let self else { return }
            self.createRecipe(named: "new-recipe") { try self.library.newProjectRecipe(name: $0) }
        }
        sidebar.onNewFromBuiltIn = { [weak self] entry in
            guard let self else { return }
            self.createRecipe(named: entry.name) { try self.library.duplicateToProject(entry, as: $0) }
        }
        sidebar.onDeleteRecipe = { [weak self] id in self?.deleteRecipe(id) }

        right.fill = { $0.editor }
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        right.addSubview(placeholder)
        placeholder.alignment = .center
        NSLayoutConstraint.activate([
            placeholder.centerYAnchor.constraint(equalTo: right.centerYAnchor),
            placeholder.leadingAnchor.constraint(equalTo: right.leadingAnchor, constant: 24),
            placeholder.trailingAnchor.constraint(equalTo: right.trailingAnchor, constant: -24),
            right.widthAnchor.constraint(greaterThanOrEqualToConstant: 360),
            sidebar.widthAnchor.constraint(greaterThanOrEqualToConstant: 200),
        ])

        split.isVertical = true
        split.delegate = self
        // The panes start at sizes their minimum widths fit in; at zero size the split's first layout breaks them.
        split.frame = bounds
        sidebar.frame = NSRect(x: 0, y: 0, width: sidebarWidth, height: bounds.height)
        right.frame = NSRect(x: sidebarWidth + 1, y: 0, width: bounds.width - sidebarWidth - 1, height: bounds.height)
        split.translatesAutoresizingMaskIntoConstraints = false
        split.addArrangedSubview(sidebar)
        split.addArrangedSubview(right)
        split.setHoldingPriority(.init(260), forSubviewAt: 0)
        split.setHoldingPriority(.init(240), forSubviewAt: 1)
        addSubview(split)
        NSLayoutConstraint.activate([
            split.leadingAnchor.constraint(equalTo: leadingAnchor), split.trailingAnchor.constraint(equalTo: trailingAnchor),
            split.topAnchor.constraint(equalTo: topAnchor), split.bottomAnchor.constraint(equalTo: bottomAnchor),
            sidebarWidthConstraint,
        ])
    }

    /// The split resizes its panes in proportion when the panel's size changes; the sidebar keeps its width.
    public override func layout() {
        super.layout()
        guard !sidebar.isHidden, sidebarWidth >= 200, split.bounds.width - sidebarWidth >= 360,
              abs(sidebar.frame.width - sidebarWidth) > 0.5 else { return }
        split.setPosition(sidebarWidth, ofDividerAt: 0)
    }

    // MARK: NSSplitViewDelegate

    public func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat,
                          ofSubviewAt dividerIndex: Int) -> CGFloat {
        min(proposedMaximumPosition, splitView.bounds.width - 360)
    }

    public func splitViewDidResizeSubviews(_ notification: Notification) {
        // Only the user's drags: a narrow window or the detail's minimum widths also move the divider, and taking
        // those would keep the sidebar narrow once there is room again.
        let event = NSApp.currentEvent?.type
        guard event == .leftMouseDragged || event == .leftMouseUp,
              (notification.userInfo?["NSSplitViewDividerIndex"] as? Int) == 0 else { return }
        rememberSidebarWidth()
    }

    /// Keeps the sidebar at its current width from now on (and on the next launch).
    func rememberSidebarWidth() {
        guard !sidebar.isHidden else { return }
        let width = sidebar.frame.width
        guard width >= 200 else { return }
        sidebarWidth = width
        sidebarWidthConstraint.constant = width
        UserDefaults.standard.set(Double(width), forKey: Self.sidebarWidthKey)
    }
}
