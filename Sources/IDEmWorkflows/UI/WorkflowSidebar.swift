import AppKit
import IDEmCodeReview
import IDEmCore

// MARK: - Items

/// A run in the Runs outline. Items are classes so the outline keeps their identity (expansion, selection).
@MainActor final class RunItem {
    let run: WorkflowRun
    let children: [NodeItem]

    init(_ run: WorkflowRun) {
        self.run = run
        children = NodeItem.items(run.recipe.steps, prefix: nil, run: run)
    }
}

/// A node of a run's recipe with the state of its execution; a repeat shows its latest pass.
@MainActor final class NodeItem {
    let runID: UUID
    let node: WorkflowNode
    let key: String
    let state: NodeState
    let detail: String
    let children: [NodeItem]

    private init(runID: UUID, node: WorkflowNode, key: String, state: NodeState, detail: String, children: [NodeItem]) {
        self.runID = runID; self.node = node; self.key = key; self.state = state; self.detail = detail
        self.children = children
    }

    static func items(_ nodes: [WorkflowNode], prefix: String?, run: WorkflowRun) -> [NodeItem] {
        nodes.map { node in
            let key = prefix.map { "\($0)/\(node.id)" } ?? node.id
            let execution = run.executions[key]
            var childPrefix = key
            var detail = ""
            if case .loop(let loop) = node {
                let pass = run.executions.keys.compactMap { k in
                    WorkflowStyle.passes(in: k).first { $0.repeatKey == key }?.pass
                }.max() ?? execution?.pass
                childPrefix = "\(key)[\(pass ?? 1)]"
                if let pass { detail = WorkflowStyle.passText(pass, of: loop, execution: execution) }
            }
            return NodeItem(runID: run.id, node: node, key: key, state: execution?.state ?? .pending, detail: detail,
                            children: items(node.children, prefix: childPrefix, run: run))
        }
    }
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
@MainActor final class WorkflowSidebar: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate {
    var onSelectRun: ((UUID) -> Void)?
    var onSelectRecipe: ((String) -> Void)?
    var onLaunch: ((RecipeEntry) -> Void)?
    var onNewBlank: (() -> Void)?
    var onNewFromBuiltIn: ((RecipeEntry) -> Void)?

    let runsSection = NSView()
    let recipesSection = ThemedView()
    private let runsOutline = WorkflowSidebar.makeOutline()
    private let recipesOutline = WorkflowSidebar.makeOutline()
    private let searchField = NSSearchField()
    private let plusButton: ToolbarIconButton
    private let emptyRuns = WrapLabel("No runs yet. Launch a recipe with ▶.", font: RV.sans(UI.Font.body), color: RV.secondary)

    private var allRuns: [WorkflowRun] = []
    private var runItems: [RunItem] = []
    private var groups: [RecipeGroupItem] = []
    /// Runs the user expanded or collapsed; the others are expanded while active.
    private var expanded: [UUID: Bool] = [:]
    /// Set while the sidebar changes the outlines itself, so their notifications are not taken for the user's.
    private var updating = false
    /// The run the panel shows, selected again when its row comes back (after a reload or a search).
    private var selectedRun: UUID?

    override init(frame: NSRect) {
        plusButton = ToolbarIconButton(symbol: "plus", tip: "New Recipe", target: nil, action: nil)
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
        let scopes: [(WorkflowScope, String)] = [(.project, "Project"), (.user, "User"), (.builtIn, "Built-in")]
        groups = scopes.compactMap { scope, title in
            let entries = recipes.filter { $0.scope == scope }.map(RecipeItem.init)
            return entries.isEmpty ? nil : RecipeGroupItem(title: title, entries: entries)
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
        selectRow(runsOutline.row(forItem: item), in: runsOutline)
    }

    func select(recipe id: String) {
        selectedRun = nil
        updating = true
        defer { updating = false }
        runsOutline.deselectAll(nil)
        guard let item = groups.lazy.flatMap(\.entries).first(where: { $0.entry.id == id }) else { return }
        selectRow(recipesOutline.row(forItem: item), in: recipesOutline)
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
    var runRowTexts: [String] { runItems.map { "\(WorkflowStyle.glyph(for: $0.run.status)) \($0.run.title)" } }
    var selectedRunRow: Int { runsOutline.selectedRow }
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

    func recipeCell(for id: String) -> RecipeCell? {
        guard let item = groups.lazy.flatMap(\.entries).first(where: { $0.entry.id == id }) else { return nil }
        let row = recipesOutline.row(forItem: item)
        guard row >= 0 else { return nil }
        return recipesOutline.view(atColumn: 0, row: row, makeIfNecessary: true) as? RecipeCell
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

    private func reloadRuns() {
        let query = searchField.stringValue.trimmingCharacters(in: .whitespaces)
        let shown = query.isEmpty ? allRuns : allRuns.filter {
            $0.title.localizedCaseInsensitiveContains(query) || $0.recipe.name.localizedCaseInsensitiveContains(query)
        }
        let selected = selectedItem(runsOutline)
        let selectedKey = (selected as? NodeItem)?.key
        runItems = Self.ordered(shown).map(RunItem.init)
        updating = true
        defer { updating = false }
        runsOutline.reloadData()
        for item in runItems where expanded[item.run.id] ?? item.run.status.isActive {
            runsOutline.expandItem(item, expandChildren: true)
        }
        if let selectedRun, let run = runItems.first(where: { $0.run.id == selectedRun }) {
            let node = selectedKey.flatMap { key in Self.flatten(run.children).first { $0.key == key } }
            let row = runsOutline.row(forItem: node.map { $0 as AnyObject } ?? run)
            selectRow(row >= 0 ? row : runsOutline.row(forItem: run), in: runsOutline)
        }
        emptyRuns.stringValue = allRuns.isEmpty ? "No runs yet. Launch a recipe with ▶." : "No matching runs."
        emptyRuns.isHidden = !runItems.isEmpty
    }

    private static func flatten(_ items: [NodeItem]) -> [NodeItem] { items.flatMap { [$0] + flatten($0.children) } }

    private func runID(of item: Any?) -> UUID? {
        (item as? RunItem)?.run.id ?? (item as? NodeItem)?.runID
    }

    private func selectedItem(_ outline: NSOutlineView) -> Any? {
        outline.selectedRow >= 0 ? outline.item(atRow: outline.selectedRow) : nil
    }

    private func selectRow(_ row: Int, in outline: NSOutlineView) {
        guard row >= 0 else { outline.deselectAll(nil); return }
        outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        outline.scrollRowToVisible(row)
    }

    // MARK: Actions

    @objc private func searchChanged() { reloadRuns() }

    @objc private func plusTapped() {
        newRecipeMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: plusButton.bounds.height + 4), in: plusButton)
    }

    @objc private func newBlankTapped() { onNewBlank?() }

    @objc private func newFromBuiltInTapped(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let entry = groups.lazy.flatMap(\.entries).first(where: { $0.entry.id == id })?.entry else { return }
        onNewFromBuiltIn?(entry)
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

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { FlatRowView() }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool { !(item is RecipeGroupItem) }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        switch item {
        case let run as RunItem:
            let cell = reuse(outlineView) { SidebarCell(frame: .zero) }
            let needsUser = Self.needsUser(run.run)
            cell.set(glyph: WorkflowStyle.glyph(for: run.run.status), color: WorkflowStyle.color(for: run.run.status),
                     title: run.run.title, trailing: needsUser ? "needs you" : WorkflowStyle.relativeTime(run.run.updatedAt),
                     trailingColor: needsUser ? RV.orange : RV.dim)
            cell.toolTip = WorkflowStyle.statusText(run.run)
            return cell
        case let node as NodeItem:
            let cell = reuse(outlineView) { SidebarCell(frame: .zero) }
            cell.set(glyph: WorkflowStyle.glyph(for: node.state), color: WorkflowStyle.color(for: node.state),
                     title: node.node.displayTitle, trailing: node.detail, trailingColor: RV.dim)
            cell.toolTip = nil
            return cell
        case let group as RecipeGroupItem:
            let cell = reuse(outlineView) { SidebarCell(frame: .zero) }
            cell.set(glyph: "", color: RV.dim, title: group.title, trailing: "", trailingColor: RV.dim, header: true)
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
        guard !updating, let run = notification.userInfo?["NSObject"] as? RunItem else { return }
        expanded[run.run.id] = value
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
        let outline = NSOutlineView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .plain
        outline.backgroundColor = .clear
        outline.rowSizeStyle = .custom
        outline.rowHeight = 24
        outline.indentationPerLevel = 14
        outline.intercellSpacing = NSSize(width: 0, height: 1)
        outline.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outline.focusRingType = .none
        return outline
    }

    private func build() {
        for outline in [runsOutline, recipesOutline] {
            outline.dataSource = self
            outline.delegate = self
        }
        searchField.placeholderString = "Search runs"
        searchField.controlSize = .small
        searchField.font = RV.sans(UI.Font.body)
        searchField.sendsSearchStringImmediately = true
        searchField.target = self
        searchField.action = #selector(searchChanged)
        plusButton.target = self
        plusButton.action = #selector(plusTapped)

        layoutSection(runsSection, title: "RUNS", accessory: searchField, outline: runsOutline)
        layoutSection(recipesSection, title: "RECIPES", accessory: plusButton, outline: recipesOutline)
        runsSection.addSubview(emptyRuns)
        NSLayoutConstraint.activate([
            emptyRuns.topAnchor.constraint(equalTo: runsSection.topAnchor, constant: 40),
            emptyRuns.leadingAnchor.constraint(equalTo: runsSection.leadingAnchor, constant: 14),
            emptyRuns.trailingAnchor.constraint(equalTo: runsSection.trailingAnchor, constant: -14),
            searchField.widthAnchor.constraint(lessThanOrEqualToConstant: 160),
            searchField.widthAnchor.constraint(equalToConstant: 160).withPriority(.init(240)),
        ])

        // Runs take the top half, Recipes the bottom half under a hairline.
        recipesSection.fill = { _ in .clear }
        recipesSection.topBorder = true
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

    private func layoutSection(_ section: NSView, title: String, accessory: NSView, outline: NSOutlineView) {
        let label = lineLabel(title, font: RV.sans(UI.Font.caption, .semibold), color: RV.secondary)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let header = NSStackView(views: [label, spacer, accessory])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6
        header.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 4, right: 8)
        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        for v in [header, scroll] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            section.addSubview(v)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: section.topAnchor),
            header.leadingAnchor.constraint(equalTo: section.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: section.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: section.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: section.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: section.bottomAnchor),
        ])
    }
}

// MARK: - Cells

/// A run, node or group row: status glyph, title, and a trailing note (time, pass).
@MainActor final class SidebarCell: NSTableCellView {
    private let glyph = lineLabel(font: RV.mono(11), color: RV.dim)
    private let title = lineLabel(font: RV.sans(UI.Font.body), color: RV.text)
    private let trailing = lineLabel(font: RV.mono(10.5), color: RV.dim)

    override init(frame: NSRect) {
        super.init(frame: frame)
        glyph.setContentCompressionResistancePriority(.required, for: .horizontal)
        trailing.setContentCompressionResistancePriority(.init(400), for: .horizontal)
        trailing.setContentHuggingPriority(.required, for: .horizontal)
        title.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [glyph, title, trailing])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        textField = title
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(glyph g: String, color: NSColor, title t: String, trailing note: String, trailingColor: NSColor,
             header: Bool = false) {
        glyph.stringValue = g
        glyph.textColor = color
        glyph.isHidden = g.isEmpty
        title.stringValue = t
        title.font = header ? RV.sans(UI.Font.body, .semibold) : RV.sans(UI.Font.body)
        title.textColor = header ? RV.secondary : RV.text
        trailing.stringValue = note
        trailing.textColor = trailingColor
        trailing.isHidden = note.isEmpty
    }
}

/// A recipe row: `name  description`, ✗ with the error on hover when the recipe is invalid, ▶ to launch it.
@MainActor final class RecipeCell: NSTableCellView {
    let errorMark = lineLabel("✗", font: RV.mono(11), color: RV.red)
    let launchButton = ToolbarIconButton(symbol: "play.fill", tip: "Launch…", target: nil, action: nil)
    private let name = lineLabel(font: RV.sans(UI.Font.body, .medium), color: RV.text)
    private let summary = lineLabel(font: RV.sans(UI.Font.body), color: RV.secondary)
    var onLaunch: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        name.setContentCompressionResistancePriority(.init(300), for: .horizontal)
        name.setContentHuggingPriority(.required, for: .horizontal)
        summary.setContentHuggingPriority(.init(1), for: .horizontal)
        errorMark.setContentCompressionResistancePriority(.required, for: .horizontal)
        launchButton.target = self
        launchButton.action = #selector(launchTapped)
        let row = NSStackView(views: [errorMark, name, summary, launchButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        textField = name
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ entry: RecipeEntry) {
        name.stringValue = entry.name
        summary.stringValue = entry.recipe?.description ?? ""
        errorMark.isHidden = entry.error == nil
        launchButton.isHidden = entry.recipe == nil
        toolTip = entry.error
    }

    @objc private func launchTapped() { onLaunch?() }
}

extension NSLayoutConstraint {
    func withPriority(_ p: NSLayoutConstraint.Priority) -> NSLayoutConstraint { priority = p; return self }
}
