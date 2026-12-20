import AppKit
import MokaCodeReview
import MokaCore

// MARK: - Items

/// A run in the Runs outline. Items are classes the sidebar keeps from one update to the next, so the outline keeps
/// their identity (expansion, selection) and only changed runs are reloaded.
@MainActor final class RunItem {
    private(set) var run: WorkflowRun
    private(set) var children: [NodeItem] = []

    init(_ run: WorkflowRun) {
        self.run = run
        children = NodeItem.items(run.recipe.steps, parentPath: nil, prefix: nil, run: run, reusing: [:])
    }

    /// Takes the run's new state, keeping the node items by path; false when nothing changed.
    func update(_ new: WorkflowRun) -> Bool {
        guard new != run else { return false }
        run = new
        let existing = Dictionary(NodeItem.flatten(children).map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        children = NodeItem.items(new.recipe.steps, parentPath: nil, prefix: nil, run: new, reusing: existing)
        return true
    }
}

/// A node of a run's recipe with the state of its execution; a repeat shows its latest pass. Identified by its path
/// (node ids from the root, without pass numbers), which stays the same from one pass to the next.
@MainActor final class NodeItem {
    let runID: UUID
    let path: String
    private(set) var node: WorkflowNode
    /// The execution key shown: the path with the passes of the enclosing repeats.
    private(set) var key = ""
    private(set) var state = NodeState.pending
    private(set) var detail = ""
    private(set) var children: [NodeItem] = []

    private init(runID: UUID, path: String, node: WorkflowNode) {
        self.runID = runID; self.path = path; self.node = node
    }

    static func items(_ nodes: [WorkflowNode], parentPath: String?, prefix: String?, run: WorkflowRun,
                      reusing existing: [String: NodeItem]) -> [NodeItem] {
        nodes.map { node in
            let path = parentPath.map { "\($0)/\(node.id)" } ?? node.id
            let key = prefix.map { "\($0)/\(node.id)" } ?? node.id
            let execution = run.executions[key]
            var childPrefix = key
            var detail = ""
            if case .loop(let loop) = node {
                let pass = WorkflowStyle.latestPass(ofRepeat: key, in: run)
                childPrefix = "\(key)[\(pass ?? 1)]"
                if let pass { detail = WorkflowStyle.passText(pass, of: loop, execution: execution) }
            }
            let item = existing[path] ?? NodeItem(runID: run.id, path: path, node: node)
            item.node = node
            item.key = key
            item.state = execution?.state ?? .pending
            item.detail = detail
            item.children = items(node.children, parentPath: path, prefix: childPrefix, run: run, reusing: existing)
            return item
        }
    }

    static func flatten(_ items: [NodeItem]) -> [NodeItem] { items.flatMap { [$0] + flatten($0.children) } }
}

/// "Project", "User" or "Built-in" and its recipes.
final class RecipeGroupItem {
    let title: String
    let entries: [RecipeItem]

    init(title: String, entries: [RecipeItem]) { self.title = title; self.entries = entries }
}

final class RecipeItem {
    let entry: RecipeEntry
    init(_ entry: RecipeEntry) { self.entry = entry }
}

// MARK: - Sidebar

/// The Workflows sidebar: Runs (an outline of runs and their node trees, needing the user first, then newest first)
/// above Recipes (grouped Project / User / Built-in, with ▶ to launch and `+` to create a project recipe).
@MainActor final class WorkflowSidebar: ThemedView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
    var onSelectRun: ((UUID) -> Void)?
    var onSelectRecipe: ((String) -> Void)?
    var onLaunch: ((RecipeEntry) -> Void)?
    var onNewBlank: (() -> Void)?
    var onNewFromBuiltIn: ((RecipeEntry) -> Void)?
    /// Delete Recipe… in a recipe row's menu: the scoped id of the recipe clicked.
    var onDeleteRecipe: ((String) -> Void)?
    /// Roles… under the recipes.
    var onEditRoles: (() -> Void)?
    /// + beside Recent runs: the panel shows the recipe chooser and launches the chosen recipe.
    var onNewRun: (() -> Void)?

    let runsSection = NSView()
    let recipesSection = ThemedView()
    private let runsOutline = WorkflowSidebar.makeOutline()
    private let recipesOutline = WorkflowSidebar.makeOutline()
    private let searchField = ChromeSearchField()
    private let plusButton = WFIconButton(symbol: "plus", label: "New Recipe", side: 24, target: nil, action: nil)
    /// + beside Recent runs: choose a recipe to launch.
    private let newRunButton = WFIconButton(symbol: "plus", label: "Run Recipe…", side: 24, target: nil, action: nil)
    private let rolesButton = WorkflowButton(title: "Roles…", symbol: "person.2", style: .secondary, size: .small,
                                             target: nil, action: nil)
    private let emptyRuns = WrapLabel("No runs yet. Launch a recipe with ▶.", font: WF.text(13), color: RV.secondary)

    private var allRuns: [WorkflowRun] = []
    /// The runs shown, in order.
    private var runItems: [RunItem] = []
    /// Every run's item, kept across updates (and searches) so the outline keeps their identity.
    private var runItemsByID: [UUID: RunItem] = [:]
    private var groups: [RecipeGroupItem] = []
    /// Runs the user expanded or collapsed; the others are expanded while active.
    private var expanded: [UUID: Bool] = [:]
    /// Nodes the user collapsed, as `<run id>/<node path>`; every other node is expanded.
    private var collapsedNodes: Set<String> = []
    /// Set while the sidebar changes the outlines itself, so their notifications are not taken for the user's.
    private var updating = false
    /// The run the panel shows, selected again when its row comes back (after a reload or a search).
    private var selectedRun: UUID?

    override init(frame: NSRect) {
        super.init(frame: frame)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Content

    func set(runs: [WorkflowRun]) {
        allRuns = runs
        reloadRuns()
    }

    func set(recipes: [RecipeEntry]) {
        let selected = (selectedItem(recipesOutline) as? RecipeItem)?.entry.id
        groups = [WorkflowScope.project, .user, .builtIn].compactMap { scope in
            let entries = recipes.filter { $0.scope == scope }.map(RecipeItem.init)
            return entries.isEmpty ? nil : RecipeGroupItem(title: WorkflowStyle.scopeTitle(scope), entries: entries)
        }
        updating = true
        recipesOutline.reloadData()
        recipesOutline.expandItem(nil, expandChildren: true)
        updating = false
        if let selected { select(recipe: selected) }
    }

    /// Shows the run selected; keeps a selected node row of that run as it is.
    func select(run id: UUID) {
        selectedRun = id
        updating = true
        defer { updating = false }
        recipesOutline.deselectAll(nil)
        if runID(of: selectedItem(runsOutline)) == id { return }
        guard let item = runItems.first(where: { $0.run.id == id }) else { runsOutline.deselectAll(nil); return }
        selectRow(runsOutline.row(forItem: item), in: runsOutline, scroll: true)
    }

    func select(recipe id: String) {
        selectedRun = nil
        updating = true
        defer { updating = false }
        runsOutline.deselectAll(nil)
        guard let item = groups.lazy.flatMap(\.entries).first(where: { $0.entry.id == id }) else { return }
        selectRow(recipesOutline.row(forItem: item), in: recipesOutline, scroll: true)
    }

    func clearSelection() {
        selectedRun = nil
        updating = true
        runsOutline.deselectAll(nil)
        recipesOutline.deselectAll(nil)
        updating = false
    }

    /// Filters the runs by title or recipe name.
    func search(_ text: String) {
        searchField.stringValue = text
        reloadRuns()
    }

    // MARK: Test hooks

    var listedRunIDs: [UUID] { runItems.map(\.run.id) }
    /// Each run row as shown: glyph, title, then the task key when the run has one.
    var runRowTexts: [String] {
        runItems.map { item in
            ["\(WorkflowStyle.glyph(for: item.run.status)) \(item.run.title)", item.run.taskOrigin?.key]
                .compactMap { $0 }.joined(separator: "  ")
        }
    }
    /// The tooltip of a run's row (tests).
    func runRowTooltip(_ id: UUID) -> String? {
        guard let item = outlineItem(forRun: id) as? RunItem else { return nil }
        let row = runsOutline.row(forItem: item)
        return row >= 0 ? runsOutline.view(atColumn: 0, row: row, makeIfNecessary: true)?.toolTip : nil
    }
    var selectedRunRow: Int { runsOutline.selectedRow }
    /// The outline's item on the run's row.
    func outlineItem(forRun id: UUID) -> AnyObject? {
        (0..<runsOutline.numberOfRows).lazy.compactMap { self.runsOutline.item(atRow: $0) as? RunItem }
            .first { $0.run.id == id }
    }
    /// The runs list's width and the width it is shown in (tests).
    var runsListWidths: (list: CGFloat, visible: CGFloat) {
        runsOutline.layoutSubtreeIfNeeded()
        return (runsOutline.frame.width, runsOutline.enclosingScrollView?.contentView.bounds.width ?? 0)
    }
    /// Expands a run and everything under it (tests).
    func expandRunFully(_ id: UUID) {
        if let item = outlineItem(forRun: id) { runsOutline.expandItem(item, expandChildren: true) }
    }
    var runsScrollOrigin: NSPoint { runsOutline.enclosingScrollView?.contentView.bounds.origin ?? .zero }
    func scrollRunsToBottom() { runsOutline.scrollRowToVisible(runsOutline.numberOfRows - 1) }
    private func nodeItem(run id: UUID, path: String) -> NodeItem? {
        runItemsByID[id].flatMap { NodeItem.flatten($0.children).first { $0.path == path } }
    }
    /// Collapses or expands a node as a click on its disclosure triangle would.
    func setNodeExpanded(run id: UUID, path: String, _ value: Bool) {
        guard let node = nodeItem(run: id, path: path) else { return }
        if value { runsOutline.expandItem(node) } else { runsOutline.collapseItem(node) }
    }
    func isNodeExpanded(run id: UUID, path: String) -> Bool {
        nodeItem(run: id, path: path).map { runsOutline.isItemExpanded($0) } ?? false
    }
    /// The node rows of a run: indented `glyph title  detail`.
    func nodeRowTexts(_ id: UUID) -> [String] {
        func texts(_ items: [NodeItem], _ depth: Int) -> [String] {
            items.flatMap { item in
                let text = "\(String(repeating: "  ", count: depth))\(WorkflowStyle.glyph(for: item.state)) \(item.node.displayTitle)"
                return [item.detail.isEmpty ? text : "\(text)  \(item.detail)"] + texts(item.children, depth + 1)
            }
        }
        return texts(runItems.first { $0.run.id == id }?.children ?? [], 0)
    }
    var recipeGroups: [(group: String, names: [String])] { groups.map { ($0.title, $0.entries.map(\.entry.name)) } }

    func tapRoles() { rolesButton.sendAction(rolesButton.action, to: rolesButton.target) }

    func recipeCell(for id: String) -> RecipeCell? {
        guard let item = groups.lazy.flatMap(\.entries).first(where: { $0.entry.id == id }) else { return nil }
        let row = recipesOutline.row(forItem: item)
        guard row >= 0 else { return nil }
        return recipesOutline.view(atColumn: 0, row: row, makeIfNecessary: true) as? RecipeCell
    }

    /// The row of the recipe with the scoped id `id` in the recipes outline (-1 when it is not listed).
    func recipeRow(_ id: String) -> Int {
        guard let item = groups.lazy.flatMap(\.entries).first(where: { $0.entry.id == id }) else { return -1 }
        return recipesOutline.row(forItem: item)
    }

    /// The context menu a right-click on `row` of the recipes outline shows.
    func recipeMenu(forRow row: Int) -> NSMenu {
        let menu = NSMenu()
        fill(menu, forRow: row)
        return menu
    }

    /// The `+` menu: a blank project recipe, or a copy of a built-in one.
    func newRecipeMenu() -> NSMenu {
        let menu = NSMenu()
        let blank = NSMenuItem(title: "Blank recipe", action: #selector(newBlankTapped), keyEquivalent: "")
        blank.target = self
        menu.addItem(blank)
        let builtIns = groups.flatMap(\.entries).map(\.entry).filter { $0.scope == .builtIn && $0.recipe != nil }
        let from = NSMenuItem(title: "From built-in", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for entry in builtIns {
            let item = NSMenuItem(title: entry.name, action: #selector(newFromBuiltInTapped(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = entry.id
            sub.addItem(item)
        }
        from.submenu = sub
        from.isEnabled = !builtIns.isEmpty
        menu.addItem(from)
        return menu
    }

    // MARK: Runs

    static func needsUser(_ run: WorkflowRun) -> Bool { if case .needsUser = run.status { return true }; return false }

    /// Runs needing the user first, then newest first.
    static func ordered(_ runs: [WorkflowRun]) -> [WorkflowRun] {
        runs.sorted { a, b in
            needsUser(a) != needsUser(b) ? needsUser(a) : a.createdAt > b.createdAt
        }
    }

    /// Brings the outline up to date with `allRuns` and the search. Runs keep their items; when the runs shown and their
    /// order are the same, only the runs that changed are reloaded. Otherwise the whole outline is, keeping its scroll
    /// position. Either way expansion and selection are restored without scrolling.
    private func reloadRuns() {
        let query = searchField.stringValue.trimmingCharacters(in: .whitespaces)
        let shown = query.isEmpty ? allRuns : allRuns.filter {
            $0.title.localizedCaseInsensitiveContains(query) || $0.recipe.name.localizedCaseInsensitiveContains(query)
        }
        let selected = selectedItem(runsOutline)
        let selectedPath = (selected as? NodeItem)?.path
        let before = runItems.map(\.run.id)
        var changed: [RunItem] = []
        let items = Self.ordered(shown).map { run -> RunItem in
            if let item = runItemsByID[run.id] {
                if item.update(run) { changed.append(item) }
                return item
            }
            return RunItem(run)
        }
        let ids = Set(allRuns.map(\.id))
        runItemsByID = runItemsByID.filter { ids.contains($0.key) }
        for item in items { runItemsByID[item.run.id] = item }
        runItems = items

        updating = true
        defer { updating = false }
        if items.map(\.run.id) == before {
            for item in changed {
                runsOutline.reloadItem(item, reloadChildren: true)
                restoreExpansion(of: item)
            }
        } else {
            let clip = runsOutline.enclosingScrollView?.contentView
            let origin = clip?.bounds.origin
            runsOutline.reloadData()
            for item in runItems { restoreExpansion(of: item) }
            if let clip, let origin {
                clip.scroll(to: origin)
                runsOutline.enclosingScrollView?.reflectScrolledClipView(clip)
            }
        }
        if let selectedRun, let run = runItemsByID[selectedRun], runsOutline.row(forItem: run) >= 0 {
            let node = selectedPath.flatMap { path in NodeItem.flatten(run.children).first { $0.path == path } }
            let nodeRow = node.map { runsOutline.row(forItem: $0) } ?? -1
            let row = nodeRow >= 0 ? nodeRow : runsOutline.row(forItem: run)
            if runsOutline.selectedRow != row { selectRow(row, in: runsOutline, scroll: false) }
        } else if runsOutline.selectedRow >= 0 {
            runsOutline.deselectAll(nil)   // a reload keeps the row index, which may now be another run's
        }
        emptyRuns.stringValue = allRuns.isEmpty ? "No runs yet. Launch a recipe with ▶." : "No matching runs."
        emptyRuns.isHidden = !runItems.isEmpty
    }

    /// Expands the run as the user left it (active runs by default) and its nodes unless the user collapsed them.
    private func restoreExpansion(of item: RunItem) {
        guard expanded[item.run.id] ?? item.run.status.isActive else {
            if runsOutline.isItemExpanded(item) { runsOutline.collapseItem(item) }
            return
        }
        if !runsOutline.isItemExpanded(item) { runsOutline.expandItem(item) }
        restoreExpansion(of: item.children)
    }

    private func restoreExpansion(of nodes: [NodeItem]) {
        for node in nodes where !node.children.isEmpty {
            if collapsedNodes.contains(nodeKey(node)) {
                if runsOutline.isItemExpanded(node) { runsOutline.collapseItem(node) }
            } else {
                if !runsOutline.isItemExpanded(node) { runsOutline.expandItem(node) }
                restoreExpansion(of: node.children)
            }
        }
    }

    private func nodeKey(_ node: NodeItem) -> String { "\(node.runID.uuidString)/\(node.path)" }

    private func runID(of item: Any?) -> UUID? {
        (item as? RunItem)?.run.id ?? (item as? NodeItem)?.runID
    }

    private func selectedItem(_ outline: NSOutlineView) -> Any? {
        outline.selectedRow >= 0 ? outline.item(atRow: outline.selectedRow) : nil
    }

    /// Only an explicit selection scrolls; restoring one after an update leaves the list where the user put it.
    private func selectRow(_ row: Int, in outline: NSOutlineView, scroll: Bool) {
        guard row >= 0 else { outline.deselectAll(nil); return }
        outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        if scroll { outline.scrollRowToVisible(row) }
    }

    // MARK: Actions

    @objc private func searchChanged() { reloadRuns() }

    @objc private func plusTapped() {
        newRecipeMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: plusButton.bounds.height + 4), in: plusButton)
    }

    @objc private func newBlankTapped() { onNewBlank?() }

    @objc private func newRunTapped() { onNewRun?() }

    @objc private func rolesTapped() { onEditRoles?() }

    @objc private func newFromBuiltInTapped(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let entry = groups.lazy.flatMap(\.entries).first(where: { $0.entry.id == id })?.entry else { return }
        onNewFromBuiltIn?(entry)
    }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        fill(menu, forRow: recipesOutline.clickedRow)
    }

    /// The menu of a right-click on `row` of the recipes outline: a project or user recipe (shadowed or invalid ones
    /// included) can be deleted; nothing else has a menu.
    private func fill(_ menu: NSMenu, forRow row: Int) {
        guard row >= 0, let item = recipesOutline.item(atRow: row) as? RecipeItem, item.entry.scope != .builtIn else { return }
        let delete = NSMenuItem(title: "Delete Recipe…", action: #selector(deleteRecipeTapped(_:)), keyEquivalent: "")
        delete.target = self
        delete.representedObject = item.entry.id
        menu.addItem(delete)
    }

    @objc private func deleteRecipeTapped(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        onDeleteRecipe?(id)
    }

    // MARK: NSOutlineViewDataSource

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        children(of: item, in: outlineView).count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        children(of: item, in: outlineView)[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        !children(of: item, in: outlineView).isEmpty
    }

    private func children(of item: Any?, in outline: NSOutlineView) -> [AnyObject] {
        switch item {
        case nil: return outline === runsOutline ? runItems : groups
        case let run as RunItem: return run.children
        case let node as NodeItem: return node.children
        case let group as RecipeGroupItem: return group.entries
        default: return []
        }
    }

    // MARK: NSOutlineViewDelegate

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { SidebarRowView() }

    /// Runs 40 pt, recipes and node rows 30, group captions 24 (Folio II).
    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        switch item {
        case is RunItem: return 40
        case is RecipeGroupItem: return 24
        default: return 30
        }
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool { !(item is RecipeGroupItem) }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        switch item {
        case let run as RunItem:
            let cell = reuse(outlineView) { RunCell(frame: .zero) }
            cell.show(run.run)
            let provenance = WorkflowStyle.provenance(run.run)
            cell.toolTip = [WorkflowStyle.statusText(run.run), provenance.tooltip].filter { !$0.isEmpty }.joined(separator: "\n")
            return cell
        case let node as NodeItem:
            let cell = reuse(outlineView) { SidebarCell(frame: .zero) }
            cell.set(badge: node.node.isContainer ? WorkflowStyle.containerBadge(node.node, state: node.state)
                        : WorkflowStyle.badge(for: node.state),
                     title: node.node.displayTitle, trailing: node.detail, trailingColor: RV.dim)
            cell.toolTip = nil
            return cell
        case let group as RecipeGroupItem:
            let cell = reuse(outlineView) { SidebarCell(frame: .zero) }
            cell.set(badge: nil, title: group.title.uppercased(), trailing: "", trailingColor: RV.dim, header: true)
            return cell
        case let recipe as RecipeItem:
            let cell = reuse(outlineView) { RecipeCell(frame: .zero) }
            cell.show(recipe.entry)
            cell.onLaunch = { [weak self] in self?.onLaunch?(recipe.entry) }
            return cell
        default:
            return nil
        }
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !updating, let outline = notification.object as? NSOutlineView else { return }
        let item = selectedItem(outline)
        if outline === runsOutline {
            if let id = runID(of: item) { onSelectRun?(id) }
        } else if let recipe = item as? RecipeItem {
            onSelectRecipe?(recipe.entry.id)
        }
    }

    func outlineViewItemDidExpand(_ notification: Notification) { remember(notification, expanded: true) }
    func outlineViewItemDidCollapse(_ notification: Notification) { remember(notification, expanded: false) }

    private func remember(_ notification: Notification, expanded value: Bool) {
        guard !updating else { return }
        updating = true
        defer { updating = false }
        // An item the user expands shows its nodes as they were left (expanded unless collapsed).
        switch notification.userInfo?["NSObject"] {
        case let run as RunItem:
            expanded[run.run.id] = value
            if value { restoreExpansion(of: run.children) }
        case let node as NodeItem:
            if value { collapsedNodes.remove(nodeKey(node)) } else { collapsedNodes.insert(nodeKey(node)) }
            if value { restoreExpansion(of: node.children) }
        default:
            break
        }
    }

    private func reuse<T: NSTableCellView>(_ outline: NSOutlineView, _ make: () -> T) -> T {
        let id = NSUserInterfaceItemIdentifier(String(describing: T.self))
        if let cell = outline.makeView(withIdentifier: id, owner: nil) as? T { return cell }
        let cell = make()
        cell.identifier = id
        return cell
    }

    // MARK: Layout

    private static func makeOutline() -> NSOutlineView {
        let outline = InsetOutlineView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .plain
        outline.backgroundColor = .clear
        outline.rowSizeStyle = .custom
        outline.rowHeight = 30
        outline.indentationPerLevel = 14
        // Expanding nested steps would otherwise widen the column by their indentation, past the sidebar's edge.
        outline.autoresizesOutlineColumn = false
        outline.intercellSpacing = NSSize(width: 0, height: 0)
        outline.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outline.focusRingType = .none
        return outline
    }

    /// Sidebar padding (Folio II: 12).
    static let padding: CGFloat = 12

    private func build() {
        // Folio II: the navigation panel is its own island, on the side colour.
        usesWindowBackdrop = false
        fill = { $0.panel }
        rightBorder = false
        for outline in [runsOutline, recipesOutline] {
            outline.dataSource = self
            outline.delegate = self
        }
        let recipeMenu = NSMenu()
        recipeMenu.delegate = self
        recipesOutline.menu = recipeMenu
        searchField.placeholderString = "Search runs"
        searchField.font = WF.text(13)
        searchField.sendsSearchStringImmediately = true
        searchField.target = self
        searchField.action = #selector(searchChanged)
        newRunButton.target = self
        newRunButton.action = #selector(newRunTapped)
        plusButton.target = self
        plusButton.action = #selector(plusTapped)
        rolesButton.target = self
        rolesButton.action = #selector(rolesTapped)
        let rolesRow = NSStackView(views: [rolesButton])
        rolesRow.orientation = .horizontal
        rolesRow.edgeInsets = NSEdgeInsets(top: 6, left: Self.padding, bottom: Self.padding, right: Self.padding)

        let searchRow = NSStackView(views: [searchField])
        searchRow.edgeInsets = NSEdgeInsets(top: 0, left: Self.padding, bottom: 2, right: Self.padding)
        layoutSection(runsSection, title: "Recent runs", accessory: newRunButton, outline: runsOutline, above: [searchRow])
        layoutSection(recipesSection, title: "All recipes", accessory: plusButton, outline: recipesOutline, footer: rolesRow,
                      separator: true)
        runsSection.addSubview(emptyRuns)
        NSLayoutConstraint.activate([
            emptyRuns.topAnchor.constraint(equalTo: searchRow.bottomAnchor, constant: 44),
            emptyRuns.leadingAnchor.constraint(equalTo: runsSection.leadingAnchor, constant: Self.padding + 10),
            emptyRuns.trailingAnchor.constraint(equalTo: runsSection.trailingAnchor, constant: -Self.padding - 10),
            searchField.widthAnchor.constraint(equalTo: runsSection.widthAnchor, constant: -2 * Self.padding),
        ])

        // Runs take the top half, Recipes the bottom half under a hairline.
        recipesSection.fill = { _ in .clear }
        recipesSection.topBorder = false
        for section in [runsSection, recipesSection] {
            section.translatesAutoresizingMaskIntoConstraints = false
            addSubview(section)
        }
        NSLayoutConstraint.activate([
            runsSection.topAnchor.constraint(equalTo: topAnchor),
            runsSection.leadingAnchor.constraint(equalTo: leadingAnchor),
            runsSection.trailingAnchor.constraint(equalTo: trailingAnchor),
            recipesSection.topAnchor.constraint(equalTo: runsSection.bottomAnchor),
            recipesSection.leadingAnchor.constraint(equalTo: leadingAnchor),
            recipesSection.trailingAnchor.constraint(equalTo: trailingAnchor),
            recipesSection.bottomAnchor.constraint(equalTo: bottomAnchor),
            runsSection.heightAnchor.constraint(equalTo: recipesSection.heightAnchor).withPriority(.init(500)),
        ])
    }

    /// The section's header (a Inter semibold title and its + button), its outline, and the `footer` under the outline when
    /// given; `separator` draws a hairline above the header.
    private func layoutSection(_ section: NSView, title: String, accessory: NSView, outline: NSOutlineView,
                               footer: NSView? = nil, above: [NSView] = [], separator: Bool = false) {
        let label = lineLabel(title, font: UI.Font.heading(17), color: RV.text)
        label.setAccessibilityRole(.staticText)
        label.setAccessibilityLabel(title)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let bar = NSStackView(views: [label, spacer, accessory])
        bar.orientation = .horizontal
        bar.alignment = .centerY
        bar.spacing = 6
        bar.edgeInsets = NSEdgeInsets(top: 0, left: Self.padding + 10, bottom: 0, right: Self.padding + 2)
        bar.heightAnchor.constraint(equalToConstant: 28).isActive = true
        let header = NSStackView(views: above + [bar])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 8
        header.edgeInsets = NSEdgeInsets(top: separator ? 16 : Self.padding, left: 0, bottom: 4, right: 0)
        for v in above + [bar] { v.widthAnchor.constraint(equalTo: header.widthAnchor).isActive = true }
        if let first = above.first { header.setCustomSpacing(12, after: first) }
        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        for v in [header, scroll] + [footer].compactMap({ $0 }) as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            section.addSubview(v)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: section.topAnchor),
            header.leadingAnchor.constraint(equalTo: section.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: section.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: section.leadingAnchor, constant: Self.padding),
            scroll.trailingAnchor.constraint(equalTo: section.trailingAnchor, constant: -Self.padding),
        ])
        if separator {
            let line = ThemedView()
            line.fill = { $0.hairline }
            line.translatesAutoresizingMaskIntoConstraints = false
            section.addSubview(line)
            NSLayoutConstraint.activate([
                line.topAnchor.constraint(equalTo: section.topAnchor, constant: 4),
                line.heightAnchor.constraint(equalToConstant: 1),
                line.leadingAnchor.constraint(equalTo: section.leadingAnchor, constant: Self.padding + 10),
                line.trailingAnchor.constraint(equalTo: section.trailingAnchor, constant: -Self.padding - 10),
            ])
        }
        if let footer {
            NSLayoutConstraint.activate([
                footer.topAnchor.constraint(equalTo: scroll.bottomAnchor),
                footer.leadingAnchor.constraint(equalTo: section.leadingAnchor),
                footer.trailingAnchor.constraint(lessThanOrEqualTo: section.trailingAnchor),
                footer.bottomAnchor.constraint(equalTo: section.bottomAnchor),
            ])
        } else {
            scroll.bottomAnchor.constraint(equalTo: section.bottomAnchor).isActive = true
        }
    }
}

// MARK: - Cells

/// A row that shows itself selected (accent ink on the selection wash).
@MainActor protocol SidebarSelectable: AnyObject { func setSelected(_ selected: Bool) }

/// The selected sidebar row: the selection wash, radius 7 (Folio II); a hover wash under the pointer.
@MainActor final class SidebarRowView: NSTableRowView {
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    override var isSelected: Bool {
        didSet { for case let cell as SidebarSelectable in subviews { cell.setSelected(isSelected) } }
    }
    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        (subview as? SidebarSelectable)?.setSelected(isSelected)
    }
    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(tracking!)
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func drawBackground(in dirtyRect: NSRect) {
        guard hovering, !isSelected else { return }
        ChromeTheme.current(for: self).hoverWash.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: WF.controlRadius, yRadius: WF.controlRadius).fill()
    }
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        ChromeTheme.current(for: self).selectionWash.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: WF.controlRadius, yRadius: WF.controlRadius).fill()
    }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

/// A run: its state mark (a Folio icon), its title; the task key quiet after it. The status, time and provenance are in
/// the tooltip and the accessible name.
@MainActor final class RunCell: NSTableCellView, SidebarSelectable {
    private let mark = NSImageView()
    private let title = lineLabel(font: UI.Font.ui(13.5, .semibold), color: RV.text)
    private let taskKeyLabel = lineLabel(font: WF.mono(11), color: RV.dim)
    private var tint: NSColor = RV.secondary
    private var icon = "live"
    private var selected = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        taskKeyLabel.setContentCompressionResistancePriority(.init(150), for: .horizontal)
        taskKeyLabel.setContentHuggingPriority(.required, for: .horizontal)
        title.setContentHuggingPriority(.init(1), for: .horizontal)
        title.lineBreakMode = .byTruncatingTail
        mark.translatesAutoresizingMaskIntoConstraints = false
        mark.imageScaling = .scaleProportionallyUpOrDown
        let row = NSStackView(views: [mark, title, taskKeyLabel])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 7
        row.setCustomSpacing(8, after: mark)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        textField = title
        NSLayoutConstraint.activate([
            mark.widthAnchor.constraint(equalToConstant: 15), mark.heightAnchor.constraint(equalToConstant: 15),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ run: WorkflowRun) {
        let m = WorkflowStyle.mark(for: run.status)
        icon = m.icon
        tint = m.tint
        title.stringValue = run.title
        taskKeyLabel.stringValue = run.taskOrigin?.key ?? ""
        taskKeyLabel.isHidden = run.taskOrigin == nil
        setAccessibilityLabel("\(run.title), \(WorkflowStyle.statusWord(run.status))")
        refresh()
    }

    func setSelected(_ selected: Bool) {
        self.selected = selected
        refresh()
    }

    private func refresh() {
        title.textColor = selected ? RV.accent : RV.text
        mark.image = WF.symbol(icon, size: 12, weight: .regular, color: selected ? RV.accent : tint, for: self)
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }
}

/// A node row under a run, or a group header: a small badge, title, and a trailing note (the pass).
@MainActor final class SidebarCell: NSTableCellView {
    private let badge = StateBadge(diameter: 18)
    private let title = lineLabel(font: WF.text(12.5), color: RV.text)
    private let trailing = lineLabel(font: WF.mono(11), color: RV.dim)

    override init(frame: NSRect) {
        super.init(frame: frame)
        trailing.setContentCompressionResistancePriority(.init(400), for: .horizontal)
        trailing.setContentHuggingPriority(.required, for: .horizontal)
        title.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [badge, title, trailing])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        textField = title
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(badge look: StateBadge.Look?, title t: String, trailing note: String, trailingColor: NSColor, header: Bool = false) {
        badge.isHidden = look == nil
        if let look { badge.look = look }
        title.stringValue = t
        title.font = header ? WF.mono(10.5) : UI.Font.ui(13)
        title.textColor = header ? RV.dim : RV.text
        trailing.stringValue = note
        trailing.textColor = trailingColor
        trailing.isHidden = note.isEmpty
    }
}

/// A recipe row: its Folio icon, its name (the description in the tooltip), ✗ with the error on hover when the recipe
/// is invalid, and ▶ to launch it, shown under the pointer or on the selected row.
@MainActor final class RecipeCell: NSTableCellView, SidebarSelectable {
    let errorMark = lineLabel("✗", font: WF.text(12, .bold), color: RV.red)
    let launchButton = WFIconButton(symbol: "play", label: "Launch…", side: 24, target: nil, action: nil)
    private let icon = NSImageView()
    private let name = lineLabel(font: UI.Font.ui(13.5), color: RV.text)
    private var symbol = "recipes"
    private var selected = false
    private var hovering = false { didSet { refresh() } }
    private var tracking: NSTrackingArea?
    var onLaunch: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        name.setContentCompressionResistancePriority(.init(300), for: .horizontal)
        name.setContentHuggingPriority(.init(1), for: .horizontal)
        name.lineBreakMode = .byTruncatingTail
        errorMark.setContentCompressionResistancePriority(.required, for: .horizontal)
        launchButton.target = self
        launchButton.action = #selector(launchTapped)
        icon.translatesAutoresizingMaskIntoConstraints = false
        let row = NSStackView(views: [icon, errorMark, name, launchButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        textField = name
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 15), icon.heightAnchor.constraint(equalToConstant: 15),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ entry: RecipeEntry) {
        name.stringValue = entry.name
        errorMark.isHidden = entry.error == nil
        launchButton.isHidden = entry.recipe == nil
        symbol = WorkflowStyle.recipeSymbol(entry.name).symbol
        toolTip = entry.error ?? entry.recipe?.description
        refresh()
    }

    func setSelected(_ selected: Bool) {
        self.selected = selected
        refresh()
    }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(tracking!)
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    private func refresh() {
        name.textColor = selected ? RV.accent : RV.text
        icon.image = WF.symbol(symbol, size: 12, weight: .regular, color: selected ? RV.accent : RV.secondary, for: self)
        // Still in the layout and the accessibility tree: only faded out until wanted.
        launchButton.alphaValue = hovering || selected ? 1 : 0
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }

    @objc private func launchTapped() { onLaunch?() }
}

/// A recipe's icon on a rounded square of its colour (the recipe editor's title).
@MainActor final class RecipeIconTile: NSView {
    var symbol = "recipes" { didSet { needsDisplay = true } }
    var tint: NSColor = RV.accent { didSet { needsDisplay = true } }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 28).isActive = true
        heightAnchor.constraint(equalToConstant: 28).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let color = WF.resolve(tint, for: self)
        color.withAlphaComponent(0.14).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: WF.controlRadius, yRadius: WF.controlRadius).fill()
        guard let image = WF.symbol(symbol, size: 13, weight: .regular, color: color, for: self) else { return }
        image.draw(in: NSRect(x: (bounds.width - image.size.width) / 2, y: (bounds.height - image.size.height) / 2,
                              width: image.size.width, height: image.size.height))
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

extension NSLayoutConstraint {
    func withPriority(_ p: NSLayoutConstraint.Priority) -> NSLayoutConstraint { priority = p; return self }
}

/// The sidebar's outlines, Folio II: runs, group captions and recipes start at the row's leading edge (their mark
/// first, as in the reference), and a run's disclosure chevron sits at the row's trailing edge; a run's nodes indent
/// under it with their chevrons leading as usual.
@MainActor final class InsetOutlineView: NSOutlineView {
    static let chevronWidth: CGFloat = 22

    private func isFlat(_ row: Int) -> Bool {
        let item = self.item(atRow: row)
        return item is RunItem || item is RecipeGroupItem || item is RecipeItem
    }

    override func frameOfOutlineCell(atRow row: Int) -> NSRect {
        let frame = super.frameOfOutlineCell(atRow: row)
        guard !frame.isEmpty, isFlat(row) else { return frame }
        return NSRect(x: bounds.maxX - Self.chevronWidth, y: frame.minY, width: Self.chevronWidth - 4, height: frame.height)
    }

    override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
        var frame = super.frameOfCell(atColumn: column, row: row)
        guard isFlat(row) else { return frame }
        let expandable = isExpandable(item(atRow: row)) && item(atRow: row) is RunItem
        frame.origin.x = 0
        frame.size.width = max(0, bounds.width - (expandable ? Self.chevronWidth : 0))
        return frame
    }
}
