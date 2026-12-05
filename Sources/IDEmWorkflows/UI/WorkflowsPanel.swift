import AppKit
import IDEmCodeReview
import IDEmCore

/// The Workflows tool window: the sidebar (Runs above Recipes) and, for the selection, the run view or the recipe.
@MainActor public final class WorkflowsPanel: ThemedView, NSSplitViewDelegate {
    /// Open a session in the Agents tab.
    public var onOpenSession: ((UUID) -> Void)?
    /// Open a file (absolute path) at a 1-based line.
    public var onOpenFile: ((String, Int) -> Void)?
    /// Finish a run: receives its anchor session, for the existing finish sheet.
    public var onFinish: ((UUID) -> Void)?
    /// Builds the live transcript of a session (the app supplies `SessionTranscriptPane`).
    public var makeSessionView: ((UUID) -> NSView?)?
    /// Remove a deleted run's worktree and branch: receives its anchor session, after the run is deleted.
    public var onDeleteWorktree: ((UUID) -> Void)?
    /// ▶ on a recipe row.
    public var onLaunch: ((RecipeEntry) -> Void)? { didSet { sidebar.onLaunch = onLaunch } }

    private enum Selection: Equatable { case run(UUID), recipe(String) }

    private let runner: WorkflowRunner
    private let library: WorkflowLibrary
    /// For the run view's Files tab.
    private let git: WorkflowGit
    let sidebar = WorkflowSidebar()
    private let split = ThemedSplitView()
    private let right = ThemedView()
    private let preview = RecipePreview()
    /// The selected run's view.
    private(set) var runView: RunView?
    private let placeholder = WrapLabel("Select a run, or launch a recipe with ▶.", font: RV.sans(UI.Font.base),
                                        color: RV.secondary)
    private var selection: Selection?
    private var observerToken: ObserverToken?

    public init(runner: WorkflowRunner, library: WorkflowLibrary, git: WorkflowGit) {
        self.runner = runner
        self.library = library
        self.git = git
        super.init(frame: NSRect(x: 0, y: 0, width: 1000, height: 600))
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

    /// Re-reads the library's recipes (after it reloaded them).
    public func reloadRecipes() {
        sidebar.set(recipes: library.recipes)
        if case .recipe(let id) = selection, !library.recipes.contains(where: { $0.id == id }) {
            selection = nil
            sidebar.clearSelection()
        }
        refreshContent()
    }

    // MARK: Test hooks

    var contentTitle: String { preview.isHidden ? "" : preview.title.stringValue }
    var contentSubtitle: String { preview.subtitle.stringValue }
    var contentRows: [String] { preview.isHidden ? [] : preview.outline?.rowTexts ?? [] }

    // MARK: Changes

    private func runsChanged() {
        sidebar.set(runs: runner.runs)
        if let id = selectedRunID, runner.run(id) == nil {
            selection = nil
            sidebar.clearSelection()
        }
        refreshContent()
    }

    /// A run: its run view (kept while the same run stays selected; it follows the runner itself). A recipe: its name,
    /// its error or description, and its node tree (read-only until the recipe editor).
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
        if let recipe { preview.show(recipe) }
        preview.isHidden = recipe == nil
        placeholder.isHidden = run != nil || recipe != nil
    }

    private func makeRunView(_ id: UUID) -> RunView {
        let view = RunView(runner: runner, runID: id, git: git)
        view.onOpenSession = { [weak self] in self?.onOpenSession?($0) }
        view.onOpenFile = { [weak self] path, line in self?.onOpenFile?(path, line) }
        view.onFinish = { [weak self] in self?.onFinish?($0) }
        view.makeSessionView = { [weak self] in self?.makeSessionView?($0) }
        view.onDeleteWorktree = { [weak self] in self?.onDeleteWorktree?($0) }
        view.translatesAutoresizingMaskIntoConstraints = false
        right.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: right.topAnchor), view.bottomAnchor.constraint(equalTo: right.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: right.leadingAnchor), view.trailingAnchor.constraint(equalTo: right.trailingAnchor),
        ])
        return view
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

    // MARK: Layout

    private func build() {
        fill = { _ in .clear }
        sidebar.onSelectRun = { [weak self] id in self?.select(run: id) }
        sidebar.onSelectRecipe = { [weak self] id in self?.select(recipe: id) }
        sidebar.onNewBlank = { [weak self] in
            guard let self else { return }
            self.createRecipe(named: "new-recipe") { try self.library.newProjectRecipe(name: $0) }
        }
        sidebar.onNewFromBuiltIn = { [weak self] entry in
            guard let self else { return }
            self.createRecipe(named: entry.name) { try self.library.duplicateToProject(entry, as: $0) }
        }

        right.fill = { $0.editor }
        for v in [preview, placeholder] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            right.addSubview(v)
        }
        placeholder.alignment = .center
        NSLayoutConstraint.activate([
            preview.topAnchor.constraint(equalTo: right.topAnchor), preview.bottomAnchor.constraint(equalTo: right.bottomAnchor),
            preview.leadingAnchor.constraint(equalTo: right.leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: right.trailingAnchor),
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
        sidebar.frame = NSRect(x: 0, y: 0, width: 280, height: bounds.height)
        right.frame = NSRect(x: 281, y: 0, width: bounds.width - 281, height: bounds.height)
        split.translatesAutoresizingMaskIntoConstraints = false
        split.addArrangedSubview(sidebar)
        split.addArrangedSubview(right)
        split.setHoldingPriority(.init(260), forSubviewAt: 0)
        split.setHoldingPriority(.init(240), forSubviewAt: 1)
        addSubview(split)
        NSLayoutConstraint.activate([
            split.leadingAnchor.constraint(equalTo: leadingAnchor), split.trailingAnchor.constraint(equalTo: trailingAnchor),
            split.topAnchor.constraint(equalTo: topAnchor), split.bottomAnchor.constraint(equalTo: bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: 280).withPriority(.init(400)),
        ])
    }
}

/// Until the recipe editor exists: the recipe's name, its error or description, and its node tree read-only.
@MainActor private final class RecipePreview: NSView {
    let title = lineLabel(font: RV.sans(UI.Font.title, .semibold), color: RV.text)
    let subtitle = WrapLabel("", font: RV.sans(UI.Font.body), color: RV.secondary)
    private(set) var outline: RecipeOutlineView?
    private let header = NSStackView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 4
        header.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 10, right: 16)
        header.translatesAutoresizingMaskIntoConstraints = false
        header.setViews([title, subtitle], in: .top)
        addSubview(header)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor), header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            title.widthAnchor.constraint(lessThanOrEqualTo: header.widthAnchor, constant: -32),
            subtitle.widthAnchor.constraint(equalTo: header.widthAnchor, constant: -32),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ entry: RecipeEntry) {
        title.stringValue = entry.name
        let s = entry.error ?? entry.recipe?.description ?? ""
        subtitle.stringValue = s
        subtitle.isHidden = s.isEmpty
        guard let recipe = entry.recipe else {
            outline?.isHidden = true
            return
        }
        if let outline {
            outline.update(recipe: recipe, mode: .edit)
        } else {
            let view = RecipeOutlineView(recipe: recipe, mode: .edit)
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: header.bottomAnchor), view.bottomAnchor.constraint(equalTo: bottomAnchor),
                view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
                view.trailingAnchor.constraint(equalTo: trailingAnchor),
            ])
            outline = view
        }
        outline?.isHidden = false
    }
}
