import AppKit
import MokaCodeReview
import MokaCore

/// What a row of the recipe outline shows.
struct OutlineRowContent: Equatable {
    var glyph = ""
    var glyphColor = RV.dim
    var title = ""
    /// Role and agent of a step or review ("coder · Opus"), or the kind of a gate.
    var role = ""
    /// `loop ×3`, `parallel`, the join policy when not `all`.
    var badges: [String] = []
    /// "pass 2 of 3" on a repeat that has run.
    var progress = ""
    /// The repeat's passes to choose from ("pass 1 of 3"…), once it ran more than once.
    var passTitles: [String] = []
    /// The pass shown, 1-based.
    var pass = 0
    /// "continued by you" on an execution whose session the user talked to after it ended.
    var note = ""
    var verdict = ""
    var verdictColor = RV.dim
    var duration = ""
    var tooltip: String?

    /// `glyph title  role  badges  progress  note  verdict  duration`, without the empty parts.
    var text: String {
        ([glyph.isEmpty ? title : "\(glyph) \(title)", role] + badges + [progress, note, verdict, duration])
            .filter { !$0.isEmpty }.joined(separator: "  ")
    }
}

/// A node of the recipe tree. Items are classes kept from one update to the next by their path (node ids from the root,
/// without pass numbers), so the outline keeps their identity (expansion, selection) and reloads only changed rows.
@MainActor final class OutlineItem {
    let path: String
    fileprivate(set) var node: WorkflowNode
    /// The execution key shown: the path with the pass shown of each enclosing repeat.
    fileprivate(set) var key = ""
    fileprivate(set) var content = OutlineRowContent()
    fileprivate(set) var children: [OutlineItem] = []

    fileprivate init(path: String, node: WorkflowNode) { self.path = path; self.node = node }

    static func flatten(_ items: [OutlineItem]) -> [OutlineItem] { items.flatMap { [$0] + flatten($0.children) } }
}

/// The recipe tree, shared by the run view (`.run`: each node with the state of its execution) and the recipe editor
/// (`.edit`). Rows: glyph, bold title, role and agent, badges, progress, and on the right the verdict and duration. A
/// node inside a repeat shows the execution of the pass chosen for that repeat (by default its latest); a repeat that
/// ran more than once has a pass popup. An editable outline (`.edit` and `isEditable`) takes keyboard edits of the
/// selected node and moves nodes by drag and drop.
@MainActor final class RecipeOutlineView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate {
    enum Mode { case run(WorkflowRun), edit }

    /// ⌥↑ / ⌥↓ move within the parent, ⇥ / ⇧⇥ nest into the previous sibling / move out of the parent, ⌫ delete,
    /// ⌘D duplicate.
    enum EditCommand { case moveUp, moveDown, nest, unnest, delete, duplicate }

    /// The pasteboard type of a dragged row: the node's id.
    static let nodeType = NSPasteboard.PasteboardType("com.idem.workflows.node-id")

    /// The user selected a node (its id), or nothing; also called again when the user picks another pass, as the
    /// selected node then shows another execution.
    var onSelect: ((String?) -> Void)?
    /// Edit mode: issues by node id, marked on their rows.
    var issues: [String: [ValidationIssue]] = [:] { didSet { reload() } }
    /// Repeat id → the pass shown; repeats not listed show their latest pass.
    var selectedPass: [String: Int] = [:] { didSet { reload() } }
    /// Edit mode: keyboard edits and drag and drop are on.
    var isEditable = false {
        didSet {
            guard isEditable != oldValue else { return }
            if isEditable { outline.registerForDraggedTypes([Self.nodeType]) } else { outline.unregisterDraggedTypes() }
        }
    }
    /// A keyboard edit of the selected node.
    var onEditCommand: ((EditCommand) -> Void)?
    /// Return in an editable outline (the editor moves the focus to the inspector).
    var onReturn: (() -> Void)?
    /// The user is about to change the selection (not called when the view sets it itself).
    var onSelectionWillChange: (() -> Void)?
    /// A node dropped: its id, its new parent (nil = the root) and its index among that parent's children as they are
    /// before the move (`RecipeEditing.move`).
    var onMove: ((String, String?, Int) -> Void)?

    private(set) var recipe: WorkflowRecipe
    private(set) var mode: Mode
    private let outline = KeyedOutlineView()
    private var items: [OutlineItem] = []
    /// Paths of the nodes the user collapsed; every other node is expanded.
    private var collapsed: Set<String> = []
    /// Set while the view changes the outline itself, so its notifications are not taken for the user's.
    private var updating = false

    init(recipe: WorkflowRecipe, mode: Mode) {
        self.recipe = recipe
        self.mode = mode
        super.init(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        build()
        reload()
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(recipe: WorkflowRecipe, mode: Mode) {
        self.recipe = recipe
        self.mode = mode
        reload()
    }

    /// The selected node's id. Setting it selects the node's row without calling `onSelect`; nil deselects. A node
    /// without a row (not in the recipe, or inside a collapsed node: see `reveal`) leaves the selection as it is.
    var selectedNodeID: String? {
        get { selectedItem?.node.id }
        set {
            updating = true
            defer { updating = false }
            guard let id = newValue else { outline.deselectAll(nil); return }
            guard let item = item(forNode: id) else { return }
            let row = outline.row(forItem: item)
            guard row >= 0 else { return }
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            outline.scrollRowToVisible(row)
        }
    }

    /// Expands the nodes around a node, forgetting that the user collapsed them, so its row shows.
    func reveal(node id: String) {
        guard let item = item(forNode: id) else { return }
        let parts = item.path.split(separator: "/")
        let ancestors = parts.indices.dropFirst().map { parts[..<$0].joined(separator: "/") }
        guard ancestors.contains(where: collapsed.contains) else { return }
        collapsed.subtract(ancestors)
        updating = true
        defer { updating = false }
        restoreExpansion(of: items)
    }

    /// Makes the outline the window's first responder (a field being typed in elsewhere ends its edit).
    func focus() { outline.window?.makeFirstResponder(outline) }

    var hasFocus: Bool { outline.window?.firstResponder === outline }

    /// The execution key a node shows, with the pass shown of each repeat around it.
    func executionKey(of nodeID: String) -> String? { item(forNode: nodeID)?.key }

    /// The repeat's pass popup titles; empty while it has run at most once.
    func passChoices(forRepeat id: String) -> [String] { item(forNode: id)?.content.passTitles ?? [] }

    /// Shows the repeat's `pass`, as choosing it in the row's popup does.
    func choosePass(_ pass: Int, forRepeat id: String) {
        selectedPass[id] = pass
        if let selected = selectedNodeID { onSelect?(selected) }
    }

    // MARK: Test hooks

    /// Every row, indented by depth: `glyph title  role  badges  progress  verdict  duration`.
    var rowTexts: [String] {
        func texts(_ items: [OutlineItem], _ depth: Int) -> [String] {
            items.flatMap { [String(repeating: "  ", count: depth) + $0.content.text] + texts($0.children, depth + 1) }
        }
        return texts(items, 0)
    }

    /// A row's tooltip (edit mode: its issues) and glyph colour (edit mode: red for errors, orange for warnings).
    func tooltip(of id: String) -> String? { item(forNode: id)?.content.tooltip }
    func glyphColor(of id: String) -> NSColor? { item(forNode: id)?.content.glyphColor }

    /// Expands or collapses a node's row as the user does.
    func setExpanded(_ id: String, _ expanded: Bool) {
        guard let item = item(forNode: id) else { return }
        if expanded { outline.expandItem(item) } else { outline.collapseItem(item) }
    }
    func isExpanded(_ id: String) -> Bool { item(forNode: id).map { outline.isItemExpanded($0) } ?? false }

    /// A key press in the outline, as the user types it.
    func sendKey(_ event: NSEvent) { outline.keyDown(with: event) }

    /// Drops node `id` on `parent`'s row (nil = the empty space below the rows) with `index` -1, or between its
    /// children at `index`, as dragging it there does; false when refused.
    func drop(_ id: String, into parent: String?, at index: Int) -> Bool {
        let item = parent.flatMap { self.item(forNode: $0) }
        guard parent == nil || item != nil else { return false }
        let target = dropTarget(item, index)
        return performDrop(id, into: target.parent, at: target.index)
    }

    // MARK: Editing

    private var canEdit: Bool { if case .edit = mode { return isEditable }; return false }

    /// The edit command a key press stands for, if any.
    static func editCommand(for event: NSEvent) -> EditCommand? {
        let flags = event.modifierFlags.intersection([.command, .option, .shift, .control])
        switch (event.keyCode, flags) {
        case (126, [.option]): return .moveUp
        case (125, [.option]): return .moveDown
        case (48, []): return .nest
        case (48, [.shift]): return .unnest
        case (51, []), (117, []): return .delete
        default: break
        }
        if flags == [.command], event.charactersIgnoringModifiers?.lowercased() == "d" { return .duplicate }
        return nil
    }

    fileprivate func handleKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .shift, .control])
        if canEdit, [36, 76].contains(event.keyCode), flags.isEmpty, let onReturn {
            onReturn()
            return true
        }
        guard canEdit, let command = Self.editCommand(for: event) else { return false }
        onEditCommand?(command)
        return true
    }

    /// Whether moving `id` there is a valid edit (not into itself or a descendant, not into a non-container).
    private func canDrop(_ id: String, into parent: String?, at index: Int) -> Bool {
        guard canEdit else { return false }
        var copy = recipe
        return (try? RecipeEditing.move(id, toParent: parent, index: index, in: &copy)) != nil
    }

    private func performDrop(_ id: String, into parent: String?, at index: Int) -> Bool {
        guard canDrop(id, into: parent, at: index) else { return false }
        onMove?(id, parent, index)
        return true
    }

    /// Where a drop lands: on a container, at its end; on any other row, right after it; below the rows, at the end
    /// of the root; between rows, there.
    private func dropTarget(_ item: OutlineItem?, _ index: Int) -> (parent: String?, index: Int, retarget: Bool) {
        guard index == NSOutlineViewDropOnItemIndex else { return (item?.node.id, index, false) }
        guard let item else { return (nil, items.count, true) }
        if item.node.isContainer { return (item.node.id, item.children.count, false) }
        let parent = outline.parent(forItem: item) as? OutlineItem
        let at = (parent?.children ?? items).firstIndex { $0 === item } ?? 0
        return (parent?.node.id, at + 1, true)
    }

    private func draggedID(_ info: NSDraggingInfo) -> String? {
        info.draggingPasteboard.string(forType: Self.nodeType)
    }

    // MARK: Items

    private var run: WorkflowRun? { if case .run(let r) = mode { return r }; return nil }

    private var selectedItem: OutlineItem? {
        outline.selectedRow >= 0 ? outline.item(atRow: outline.selectedRow) as? OutlineItem : nil
    }

    private func item(forNode id: String) -> OutlineItem? { OutlineItem.flatten(items).first { $0.node.id == id } }

    /// Rebuilds the items, keeping them by path. When the tree's shape is unchanged only rows whose content changed
    /// are reloaded; otherwise the whole outline is, keeping its scroll position. Expansion and selection are restored
    /// without scrolling.
    private func reload() {
        let selectedPath = selectedItem?.path
        let before = OutlineItem.flatten(items)
        let previous = Dictionary(before.map { ($0.path, $0.content) }, uniquingKeysWith: { a, _ in a })
        let existing = Dictionary(before.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        items = makeItems(recipe.steps, parentPath: nil, prefix: nil, reusing: existing)
        let after = OutlineItem.flatten(items)

        updating = true
        defer { updating = false }
        if after.map(\.path) == before.map(\.path) {
            for item in after where previous[item.path] != item.content { outline.reloadItem(item, reloadChildren: false) }
        } else {
            let clip = outline.enclosingScrollView?.contentView
            let origin = clip?.bounds.origin
            outline.reloadData()
            restoreExpansion(of: items)
            if let clip, let origin {
                clip.scroll(to: origin)
                outline.enclosingScrollView?.reflectScrolledClipView(clip)
            }
        }
        let row = selectedPath.flatMap { path in after.first { $0.path == path } }.map { outline.row(forItem: $0) } ?? -1
        if row < 0 {
            if outline.selectedRow >= 0 { outline.deselectAll(nil) }
        } else if outline.selectedRow != row {
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
    }

    private func makeItems(_ nodes: [WorkflowNode], parentPath: String?, prefix: String?,
                           reusing existing: [String: OutlineItem]) -> [OutlineItem] {
        nodes.map { node in
            let path = parentPath.map { "\($0)/\(node.id)" } ?? node.id
            let key = prefix.map { "\($0)/\(node.id)" } ?? node.id
            let item = existing[path] ?? OutlineItem(path: path, node: node)
            item.node = node
            item.key = key
            var childPrefix = key
            var content = baseContent(node)
            if let run {
                let execution = run.executions[key]
                let state = execution?.state ?? .pending
                content.glyph = WorkflowStyle.glyph(for: state)
                content.glyphColor = WorkflowStyle.color(for: state)
                if case .loop(let loop) = node {
                    let latest = WorkflowStyle.latestPass(ofRepeat: key, in: run)
                    let shown = latest.map { min(selectedPass[node.id] ?? $0, $0) }
                    childPrefix = "\(key)[\(shown ?? 1)]"
                    if let shown, let latest {
                        content.pass = shown
                        content.progress = WorkflowStyle.passText(shown, of: loop, execution: execution)
                        if latest > 1 {
                            content.passTitles = (1...latest).map { WorkflowStyle.passText($0, of: loop, execution: execution) }
                        }
                    }
                }
                // A repeat's flag says the user continued it at its cap; its passes show what ran.
                if execution?.continuedByUser == true, node.children.isEmpty {
                    content.note = WorkflowStyle.continuedByUser
                }
                if let verdict = execution?.verdict {
                    (content.verdict, content.verdictColor) = WorkflowStyle.verdictText(verdict)
                }
                if node.children.isEmpty, let start = execution?.startedAt {
                    content.duration = WorkflowStyle.duration((execution?.endedAt ?? Date()).timeIntervalSince(start))
                }
                content.tooltip = execution?.error
            } else {
                let found = issues[node.id] ?? []
                if found.contains(where: { $0.severity == .error }) {
                    (content.glyph, content.glyphColor) = ("✗", RV.red)
                } else if !found.isEmpty {
                    (content.glyph, content.glyphColor) = ("▲", RV.orange)
                } else {
                    (content.glyph, content.glyphColor) = ("•", RV.dim)
                }
                content.tooltip = found.isEmpty ? nil : found.map(\.message).joined(separator: "\n")
            }
            item.content = content
            item.children = makeItems(node.children, parentPath: path, prefix: childPrefix, reusing: existing)
            return item
        }
    }

    /// Title, role and badges: what a row shows in either mode.
    private func baseContent(_ node: WorkflowNode) -> OutlineRowContent {
        var c = OutlineRowContent()
        c.title = node.displayTitle
        switch node {
        case .step(let s): c.role = roleText(s.role, step: s.id)
        case .review(let r): c.role = roleText(r.role)
        case .approval: c.role = "approval"
        case .command: c.role = "command"
        case .loop(let l): c.badges = ["loop ×\(l.maxIterations)"]
        case .parallel(let p): c.badges = ["parallel"] + (p.joinPolicy == .all ? [] : [p.joinPolicy.rawValue])
        case .sequence: break
        }
        return c
    }

    /// The role, and in a run the agent it resolved to ("spec-writer · Opus"): the step's own agent when it has one.
    private func roleText(_ role: String, step: String? = nil) -> String {
        let own = step.flatMap { run?.agents[LaunchPlanner.stepKey($0)] }
        guard let agent = own ?? run?.agents[role] else { return role }
        let name = agent.model.flatMap { $0.isEmpty ? nil : $0 } ?? agent.profileID
        return name.isEmpty ? role : "\(role) · \(name)"
    }

    private func restoreExpansion(of nodes: [OutlineItem]) {
        for node in nodes where !node.children.isEmpty {
            if collapsed.contains(node.path) {
                if outline.isItemExpanded(node) { outline.collapseItem(node) }
            } else {
                if !outline.isItemExpanded(node) { outline.expandItem(node) }
                restoreExpansion(of: node.children)
            }
        }
    }

    // MARK: NSOutlineViewDataSource

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { children(of: item).count }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { children(of: item)[index] }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { !children(of: item).isEmpty }

    private func children(of item: Any?) -> [OutlineItem] { (item as? OutlineItem)?.children ?? (item == nil ? items : []) }

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard canEdit, let item = item as? OutlineItem else { return nil }
        let p = NSPasteboardItem()
        p.setString(item.node.id, forType: Self.nodeType)
        return p
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?,
                     proposedChildIndex index: Int) -> NSDragOperation {
        guard let id = draggedID(info) else { return [] }
        let target = dropTarget(item as? OutlineItem, index)
        guard canDrop(id, into: target.parent, at: target.index) else { return [] }
        if target.retarget {
            outlineView.setDropItem(target.parent.flatMap { self.item(forNode: $0) }, dropChildIndex: target.index)
        }
        return .move
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let id = draggedID(info) else { return false }
        let target = dropTarget(item as? OutlineItem, index)
        return performDrop(id, into: target.parent, at: target.index)
    }

    // MARK: NSOutlineViewDelegate

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { FlatRowView() }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? OutlineItem else { return nil }
        let id = NSUserInterfaceItemIdentifier("OutlineRowCell")
        let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? OutlineRowCell ?? {
            let c = OutlineRowCell(frame: .zero)
            c.identifier = id
            return c
        }()
        cell.show(item.content)
        let nodeID = item.node.id
        cell.onPass = { [weak self] pass in self?.choosePass(pass, forRepeat: nodeID) }
        return cell
    }

    func selectionShouldChange(in outlineView: NSOutlineView) -> Bool {
        if !updating { onSelectionWillChange?() }
        return true
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !updating else { return }
        onSelect?(selectedNodeID)
    }

    func outlineViewItemDidExpand(_ notification: Notification) { remember(notification, expanded: true) }
    func outlineViewItemDidCollapse(_ notification: Notification) { remember(notification, expanded: false) }

    private func remember(_ notification: Notification, expanded: Bool) {
        guard !updating, let item = notification.userInfo?["NSObject"] as? OutlineItem else { return }
        updating = true
        defer { updating = false }
        if expanded {
            collapsed.remove(item.path)
            restoreExpansion(of: item.children)
        } else {
            collapsed.insert(item.path)
        }
    }

    // MARK: Layout

    private func build() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .plain
        outline.backgroundColor = .clear
        outline.rowSizeStyle = .custom
        outline.rowHeight = 26
        outline.indentationPerLevel = 16
        outline.intercellSpacing = NSSize(width: 0, height: 1)
        outline.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outline.focusRingType = .none
        outline.dataSource = self
        outline.delegate = self
        outline.owner = self
        outline.setDraggingSourceOperationMask(.move, forLocal: true)
        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }
}

/// The outline that hands key presses (⌘D included, before the menu sees it) to its owner first.
private final class KeyedOutlineView: NSOutlineView {
    weak var owner: RecipeOutlineView?

    override func keyDown(with event: NSEvent) {
        if owner?.handleKey(event) != true { super.keyDown(with: event) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, event.modifierFlags.contains(.command), owner?.handleKey(event) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - Row

/// glyph · **title** · role · badges · progress or pass popup · note ········ verdict · duration
@MainActor final class OutlineRowCell: NSTableCellView {
    var onPass: ((Int) -> Void)?
    private let glyph = lineLabel(font: RV.mono(11), color: RV.dim)
    private let title = lineLabel(font: RV.sans(UI.Font.body, .semibold), color: RV.text)
    private let role = lineLabel(font: RV.sans(UI.Font.body), color: RV.secondary)
    private let badges = NSStackView()
    private let progress = lineLabel(font: RV.mono(10.5), color: RV.secondary)
    private let passPopup = FlatPopUpButton()
    private let note = lineLabel(font: RV.sans(UI.Font.body), color: RV.secondary)
    private let verdict = lineLabel(font: RV.sans(UI.Font.body, .medium), color: RV.dim)
    private let duration = lineLabel(font: RV.mono(10.5), color: RV.dim)

    override init(frame: NSRect) {
        super.init(frame: frame)
        badges.orientation = .horizontal
        badges.spacing = 4
        passPopup.target = self
        passPopup.action = #selector(passChosen)
        for v in [glyph, title, verdict, duration] { v.setContentCompressionResistancePriority(.init(700), for: .horizontal) }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [glyph, title, role, badges, progress, passPopup, note, spacer, verdict, duration])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        textField = title
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ c: OutlineRowContent) {
        glyph.stringValue = c.glyph
        glyph.textColor = c.glyphColor
        title.stringValue = c.title
        role.stringValue = c.role
        role.isHidden = c.role.isEmpty
        badges.setViews(c.badges.map { TagView($0, color: RV.secondary, filled: false, font: RV.mono(10)) }, in: .leading)
        badges.isHidden = c.badges.isEmpty
        progress.stringValue = c.progress
        progress.isHidden = c.progress.isEmpty || !c.passTitles.isEmpty
        passPopup.removeAllItems()
        for (i, t) in c.passTitles.enumerated() {
            passPopup.addItem(withTitle: t)
            passPopup.lastItem?.tag = i + 1
        }
        passPopup.selectItem(withTag: c.pass)
        passPopup.isHidden = c.passTitles.isEmpty
        note.stringValue = c.note
        note.isHidden = c.note.isEmpty
        verdict.stringValue = c.verdict
        verdict.textColor = c.verdictColor
        verdict.isHidden = c.verdict.isEmpty
        duration.stringValue = c.duration
        duration.isHidden = c.duration.isEmpty
        toolTip = c.tooltip
    }

    @objc private func passChosen() { onPass?(passPopup.selectedTag()) }
}
