import AppKit
import IDEmCodeReview
import IDEmCore

/// The Workflows tool window: the sidebar (Runs above Recipes) and, for the selection, the run or the recipe.
@MainActor public final class WorkflowsPanel: ThemedView, NSSplitViewDelegate {
    /// Open a session in the Agents tab.
    public var onOpenSession: ((UUID) -> Void)?
    /// Open a file (absolute path) at a 1-based line.
    public var onOpenFile: ((String, Int) -> Void)?
    /// Finish a run: receives its anchor session, for the existing finish sheet.
    public var onFinish: ((UUID) -> Void)?
    /// Builds the live transcript of a session (the app supplies `SessionTranscriptPane`).
    public var makeSessionView: ((UUID) -> NSView?)?
    /// ▶ on a recipe row.
    public var onLaunch: ((RecipeEntry) -> Void)? { didSet { sidebar.onLaunch = onLaunch } }

    private enum Selection: Equatable { case run(UUID), recipe(String) }

    private let runner: WorkflowRunner
    private let library: WorkflowLibrary
    /// For the run view's Files tab.
    private let git: WorkflowGit
    let sidebar = WorkflowSidebar()
    private let split = ThemedSplitView()
    private let preview = ContentPreview()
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
    var contentRows: [String] { preview.rows }

    // MARK: Changes

    private func runsChanged() {
        sidebar.set(runs: runner.runs)
        if let id = selectedRunID, runner.run(id) == nil {
            selection = nil
            sidebar.clearSelection()
        }
        refreshContent()
    }

    private func refreshContent() {
        let content = selectedContent()
        if let content { preview.show(title: content.title, subtitle: content.subtitle, rows: content.rows) }
        preview.isHidden = content == nil
        placeholder.isHidden = content != nil
    }

    /// A run: its title and status. A recipe: its name, its error or description, and its node tree.
    private func selectedContent() -> (title: String, subtitle: String, rows: [String])? {
        switch selection {
        case .run(let id):
            return runner.run(id).map { ($0.title, WorkflowStyle.statusText($0), []) }
        case .recipe(let id):
            return library.recipes.first { $0.id == id }.map { entry in
                (entry.name, entry.error ?? entry.recipe?.description ?? "",
                 entry.recipe.map { Self.outline($0.steps, depth: 0) } ?? [])
            }
        case nil:
            return nil
        }
    }

    /// The recipe's node tree as indented `title  type` rows.
    static func outline(_ nodes: [WorkflowNode], depth: Int) -> [String] {
        nodes.flatMap { node in
            [String(repeating: "    ", count: depth) + "\(node.displayTitle)  \(node.typeName)"]
                + outline(node.children, depth: depth + 1)
        }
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

        let right = ThemedView()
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

/// Until the run view and the recipe editor exist: a title, a status or description line, and indented text rows.
@MainActor private final class ContentPreview: NSView {
    let title = lineLabel(font: RV.sans(UI.Font.title, .semibold), color: RV.text)
    let subtitle = WrapLabel("", font: RV.sans(UI.Font.body), color: RV.secondary)
    private let stack = NSStackView()
    private(set) var rows: [String] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.setViews([title, subtitle], in: .top)
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        let scroll = NSScrollView()
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            title.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor, constant: -32),
            subtitle.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(title t: String, subtitle s: String, rows r: [String]) {
        title.stringValue = t
        subtitle.stringValue = s
        subtitle.isHidden = s.isEmpty
        rows = r
        let labels = r.map { lineLabel($0, font: RV.mono(12), color: RV.text) }
        stack.setViews([title, subtitle] + labels, in: .top)
        stack.setCustomSpacing(12, after: subtitle)
        for v in labels {
            v.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor, constant: -32).isActive = true
        }
    }
}

private final class FlippedView: NSView { override var isFlipped: Bool { true } }
