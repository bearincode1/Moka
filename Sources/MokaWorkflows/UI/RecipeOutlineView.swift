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
    /// The round badge on the timeline.
    var badge = StateBadge.Look(symbol: nil, tint: RV.dim, ring: true)
    /// Nesting depth (0 = a top-level node) and the timeline's lines through the row.
    var depth = 0
    var rail = TimelineRail()
    /// A container: the row shows a chevron that folds its children.
    var isContainer = false
    /// In a run: the step's number ("01", nested "3.1"), the execution's state, its time as "4m 12s", and whether it
    /// waits for the user. Drawn by `RunStepCell`; not part of `text`.
    var numeral = ""
    var state: NodeState?
    var shortDuration = ""
    var waiting: Bool { state == .needsUser }

    /// What VoiceOver reads for a run's step: its number, title, role and state.
    var accessibilityText: String {
        ([numeral, title, role, state.map(OutlineRowContent.stateWord) ?? "", verdict, shortDuration]
            .filter { !$0.isEmpty }).joined(separator: ", ")
    }

    static func stateWord(_ state: NodeState) -> String {
        switch state {
        case .pending: return "Not started"
        case .running: return "Running"
        case .needsUser: return "Waiting for you"
        case .done: return "Done"
        case .failed: return "Failed"
        case .skipped: return "Skipped"
        case .cancelled: return "Cancelled"
        case .interrupted: return "Interrupted"
        }
    }

    /// "45s", "4m 12s", "1h 5m".
    static func shortDuration(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(String(format: "%02d", s % 60))s" }
        return "\(s / 3600)h \((s % 3600) / 60)m"
    }

    /// `glyph title  role  badges  progress  note  verdict  duration`, without the empty parts.
    var text: String {
        ([glyph.isEmpty ? title : "\(glyph) \(title)", role] + badges + [progress, note, verdict, duration])
            .filter { !$0.isEmpty }.joined(separator: "  ")
    }
}

/// The timeline lines through a row: `true` where the line is drawn as done (the run went past it), `false` where
/// it is still ahead, nil where there is no line.
struct TimelineRail: Equatable {
    /// From the previous sibling down to this row's badge.
    var above: Bool?
    /// From this row's badge down to the next sibling.
    var below: Bool?
    /// The lines of the ancestors passing by on their way to their own next siblings, outermost first.
    var through: [Bool?] = []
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
    static let nodeType = NSPasteboard.PasteboardType("com.moka.workflows.node-id")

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

    /// A run's leaf steps done (or skipped) and in all, as the shown passes have them ("2 of 6").
    var progress: (done: Int, total: Int) {
        let leaves = OutlineItem.flatten(items).filter { !$0.node.isContainer }
        return (leaves.filter { $0.content.state == .done || $0.content.state == .skipped }.count, leaves.count)
    }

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
                           reusing existing: [String: OutlineItem], through: [Bool?] = [],
                           number: String? = nil) -> [OutlineItem] {
        var previousDone: Bool?
        return nodes.enumerated().map { index, node in
            let numeral = number.map { "\($0).\(index + 1)" } ?? String(format: "%02d", index + 1)
            let path = parentPath.map { "\($0)/\(node.id)" } ?? node.id
            let key = prefix.map { "\($0)/\(node.id)" } ?? node.id
            let item = existing[path] ?? OutlineItem(path: path, node: node)
            item.node = node
            item.key = key
            var childPrefix = key
            var content = baseContent(node)
            var done = false
            if let run {
                let execution = run.executions[key]
                let state = execution?.state ?? .pending
                done = state == .done || state == .skipped
                content.glyph = WorkflowStyle.glyph(for: state)
                content.glyphColor = WorkflowStyle.color(for: state)
                content.badge = node.isContainer ? WorkflowStyle.containerBadge(node, state: state)
                    : WorkflowStyle.badge(for: state)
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
                content.numeral = numeral
                content.state = state
                if node.children.isEmpty, let start = execution?.startedAt {
                    content.shortDuration = OutlineRowContent.shortDuration((execution?.endedAt ?? Date()).timeIntervalSince(start))
                }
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
                let symbol = found.contains(where: { $0.severity == .error }) ? "exclamationmark"
                    : found.isEmpty ? WorkflowStyle.symbol(for: node) : "exclamationmark.triangle.fill"
                content.badge = StateBadge.Look(symbol: symbol, tint: found.isEmpty ? RV.secondary : content.glyphColor)
            }
            content.depth = through.count
            content.isContainer = node.isContainer
            let below: Bool? = index < nodes.count - 1 ? done : nil
            content.rail = TimelineRail(above: index > 0 ? previousDone : nil, below: below, through: through)
            previousDone = done
            item.content = content
            item.children = makeItems(node.children, parentPath: path, prefix: childPrefix, reusing: existing,
                                      through: through + [below],
                                      number: number.map { "\($0).\(index + 1)" } ?? "\(index + 1)")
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

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        run != nil ? StepRowView() : TimelineRowView()
    }

    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        run != nil ? RunStepCell.height : OutlineRowCell.height
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? OutlineItem else { return nil }
        if run != nil {
            let id = NSUserInterfaceItemIdentifier("RunStepCell")
            let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? RunStepCell ?? {
                let c = RunStepCell(frame: .zero)
                c.identifier = id
                return c
            }()
            cell.show(item.content, expanded: outlineView.isItemExpanded(item))
            let nodeID = item.node.id
            cell.onPass = { [weak self] pass in self?.choosePass(pass, forRepeat: nodeID) }
            cell.onToggle = { [weak self, weak item] in
                guard let self, let item else { return }
                if self.outline.isItemExpanded(item) { self.outline.collapseItem(item) } else { self.outline.expandItem(item) }
            }
            return cell
        }
        let id = NSUserInterfaceItemIdentifier("OutlineRowCell")
        let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? OutlineRowCell ?? {
            let c = OutlineRowCell(frame: .zero)
            c.identifier = id
            return c
        }()
        cell.show(item.content, expanded: outlineView.isItemExpanded(item))
        let nodeID = item.node.id
        cell.onPass = { [weak self] pass in self?.choosePass(pass, forRepeat: nodeID) }
        cell.onToggle = { [weak self, weak item] in
            guard let self, let item else { return }
            if self.outline.isItemExpanded(item) { self.outline.collapseItem(item) } else { self.outline.expandItem(item) }
        }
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
        if let item = notification.userInfo?["NSObject"] as? OutlineItem {
            let row = outline.row(forItem: item)
            if row >= 0, let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? OutlineRowCell {
                cell.show(item.content, expanded: expanded)
            } else if row >= 0, let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? RunStepCell {
                cell.show(item.content, expanded: expanded)
            }
        }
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
        outline.rowHeight = OutlineRowCell.height
        // The cell indents itself and draws the timeline in the room; the disclosure triangle gives way to a chevron.
        outline.indentationPerLevel = 0
        outline.intercellSpacing = NSSize(width: 0, height: 0)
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
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 10, right: 0)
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

    /// The rows' cells take the whole width: they indent themselves to draw the timeline.
    override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
        let frame = super.frameOfCell(atColumn: column, row: row)
        return NSRect(x: 0, y: frame.minY, width: bounds.width, height: frame.height)
    }
    override func frameOfOutlineCell(atRow row: Int) -> NSRect { .zero }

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

/// The selected row of the recipe editor's outline: the selection wash, radius 7 (Folio II).
@MainActor final class TimelineRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let r = bounds.insetBy(dx: 8, dy: 2)
        ChromeTheme.current(for: self).selectionWash.setFill()
        NSBezierPath(roundedRect: r, xRadius: WF.controlRadius, yRadius: WF.controlRadius).fill()
    }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

/// A run's step row (Folio II): a hairline under it; selected, the selection wash with a 3 pt accent bar on the
/// leading edge.
@MainActor final class StepRowView: NSTableRowView {
    override var isSelected: Bool { didSet { for case let cell as RunStepCell in subviews { cell.isRowSelected = isSelected } } }
    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        (subview as? RunStepCell)?.isRowSelected = isSelected
    }
    override func drawBackground(in dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        t.hairline.setFill()
        NSRect(x: 0, y: isFlipped ? bounds.maxY - 1 : 0, width: bounds.width, height: 1).fill()
    }
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let t = ChromeTheme.current(for: self)
        t.selectionWash.setFill()
        bounds.fill()
        t.accent.setFill()
        NSRect(x: 0, y: 0, width: 3, height: bounds.height).fill()
    }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

/// A step of a run (Folio II): its Inter semibold numeral (accent once reached), the title over its role — "Waiting for you"
/// in accent while it waits — then the badges, the pass popup and the fold chevron of a container, and on the right its
/// time, a mark for a step at work (the coffee cup), failed (✗) or waiting (›). The numeral and the marks are read out
/// with the state (`OutlineRowContent.accessibilityText`).
@MainActor final class RunStepCell: NSTableCellView {
    static let height: CGFloat = 61
    static let inset: CGFloat = 11
    static let step: CGFloat = 22

    var onPass: ((Int) -> Void)?
    var onToggle: (() -> Void)?
    var isRowSelected = false { didSet { if isRowSelected != oldValue { refreshColors() } } }
    private let numeral = lineLabel(font: UI.Font.display(18, weight: 420), color: RV.secondary)
    private let title = lineLabel(font: UI.Font.ui(15, .semibold), color: RV.text)
    private let subtitle = lineLabel(font: UI.Font.ui(13), color: RV.secondary)
    private let chevron = NSButton()
    private let badges = NSStackView()
    private let progress = lineLabel(font: WF.text(12, .medium), color: RV.secondary)
    private let passPopup = FlatPopUpButton()
    private let verdict = lineLabel(font: UI.Font.ui(12.5, .semibold), color: RV.dim)
    private let note = lineLabel(font: UI.Font.ui(12.5), color: RV.secondary)
    private let duration = lineLabel(font: UI.Font.ui(12.5), color: RV.secondary)
    private let cup = MokaLoadingView()
    private let mark = NSImageView()
    private var leading: NSLayoutConstraint!
    private var content = OutlineRowContent()
    private var expanded = true

    override init(frame: NSRect) {
        super.init(frame: frame)
        badges.orientation = .horizontal
        badges.spacing = 4
        passPopup.target = self
        passPopup.action = #selector(passChosen)
        chevron.isBordered = false
        chevron.imagePosition = .imageOnly
        chevron.target = self
        chevron.action = #selector(toggleTapped)
        chevron.translatesAutoresizingMaskIntoConstraints = false
        chevron.widthAnchor.constraint(equalToConstant: 18).isActive = true
        chevron.setAccessibilityLabel("Show or hide the steps inside")
        numeral.alignment = .left
        numeral.setAccessibilityElement(false)
        for v in [title, subtitle] { v.lineBreakMode = .byTruncatingTail }
        title.setContentCompressionResistancePriority(.init(740), for: .horizontal)
        subtitle.setContentCompressionResistancePriority(.init(400), for: .horizontal)
        passPopup.setContentCompressionResistancePriority(.init(600), for: .horizontal)
        for v in [duration, verdict] as [NSView] { v.setContentCompressionResistancePriority(.init(760), for: .horizontal) }
        let topSpacer = NSView()
        topSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let top = NSStackView(views: [title, chevron, badges, progress, passPopup, topSpacer])
        top.orientation = .horizontal
        top.alignment = .centerY
        top.spacing = 6
        top.setCustomSpacing(2, after: title)
        let bottomSpacer = NSView()
        bottomSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let bottom = NSStackView(views: [subtitle, verdict, note, bottomSpacer])
        bottom.orientation = .horizontal
        bottom.alignment = .firstBaseline
        bottom.spacing = 8
        let text = NSStackView(views: [top, bottom])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        for v in [top, bottom] { v.widthAnchor.constraint(equalTo: text.widthAnchor).isActive = true }
        cup.translatesAutoresizingMaskIntoConstraints = false
        cup.isHidden = true
        mark.translatesAutoresizingMaskIntoConstraints = false
        let trailing = NSStackView(views: [duration, cup, mark])
        trailing.orientation = .horizontal
        trailing.alignment = .centerY
        trailing.spacing = 8
        trailing.setHuggingPriority(.required, for: .horizontal)
        for v in [numeral, text, trailing] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        textField = title
        leading = numeral.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inset)
        NSLayoutConstraint.activate([
            leading, numeral.centerYAnchor.constraint(equalTo: centerYAnchor),
            numeral.widthAnchor.constraint(equalToConstant: 26),
            text.leadingAnchor.constraint(equalTo: numeral.trailingAnchor, constant: 10),
            text.centerYAnchor.constraint(equalTo: centerYAnchor),
            trailing.leadingAnchor.constraint(greaterThanOrEqualTo: text.trailingAnchor, constant: 8),
            trailing.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.inset),
            trailing.centerYAnchor.constraint(equalTo: centerYAnchor),
            text.trailingAnchor.constraint(equalTo: trailing.leadingAnchor, constant: -8).withPriority(.init(200)),
            cup.widthAnchor.constraint(equalToConstant: 16), cup.heightAnchor.constraint(equalToConstant: 16),
            mark.widthAnchor.constraint(equalToConstant: 14), mark.heightAnchor.constraint(equalToConstant: 14),
        ])
        setAccessibilityRole(.row)
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ c: OutlineRowContent, expanded: Bool = true) {
        content = c
        self.expanded = expanded
        leading.constant = Self.inset + CGFloat(c.depth) * Self.step
        numeral.stringValue = c.numeral
        numeral.font = c.depth == 0 ? UI.Font.display(18, weight: 420) : UI.Font.display(15, weight: 420)
        title.stringValue = c.title
        chevron.isHidden = !c.isContainer
        chevron.image = WF.symbol(expanded ? "down" : "next", size: 11, weight: .bold, color: RV.secondary, for: self)
        badges.setViews(c.badges.map {
            let tag = TagView($0, color: RV.secondary, filled: true, font: WF.text(11, .medium))
            tag.setContentCompressionResistancePriority(.init(650), for: .horizontal)
            return tag
        }, in: .leading)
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
        subtitle.stringValue = c.waiting ? "Waiting for you" : Self.humanRole(c.role)
        subtitle.isHidden = subtitle.stringValue.isEmpty
        note.stringValue = c.note
        note.isHidden = c.note.isEmpty
        verdict.stringValue = c.verdict
        verdict.textColor = c.verdictColor
        verdict.isHidden = c.verdict.isEmpty
        duration.stringValue = c.waiting ? "" : c.shortDuration
        duration.isHidden = duration.stringValue.isEmpty
        let running = c.state == .running && !c.isContainer
        cup.isHidden = !running
        if running { cup.startAnimation(nil) } else { cup.stopAnimation(nil) }
        toolTip = c.tooltip
        setAccessibilityLabel(c.accessibilityText)
        refreshColors()
    }

    private func refreshColors() {
        let c = content
        let reached = c.state.map { $0 != .pending && $0 != .skipped && $0 != .cancelled } ?? false
        numeral.textColor = c.state == .failed ? RV.red : reached ? RV.accent : RV.secondary
        title.textColor = c.waiting || isRowSelected ? RV.accent : RV.text
        subtitle.textColor = c.waiting ? RV.accent : RV.secondary
        let symbol: String? = c.waiting ? "next" : c.state == .failed ? "xmark.circle" : nil
        mark.isHidden = symbol == nil
        mark.image = symbol.flatMap { WF.symbol($0, size: 11, weight: .regular, color: c.waiting ? RV.accent : RV.red, for: self) }
        mark.setAccessibilityElement(false)
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); show(content, expanded: expanded) }

    /// "spec-writer · Opus" → "Spec writer · Opus".
    static func humanRole(_ role: String) -> String {
        var parts = role.components(separatedBy: " · ")
        guard let first = parts.first, !first.isEmpty else { return role }
        let words = first.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
        parts[0] = words.prefix(1).uppercased() + words.dropFirst()
        return parts.joined(separator: " · ")
    }

    @objc private func passChosen() { onPass?(passPopup.selectedTag()) }
    @objc private func toggleTapped() { onToggle?() }
}

/// A node on the timeline: its badge on the line, then **title** · badges · pass, and under it role · verdict ·
/// duration · note. A container has a chevron that folds its children.
@MainActor final class OutlineRowCell: NSTableCellView {
    static let height: CGFloat = 52
    /// Where the first level's badge sits, and how far each level steps in.
    static let inset: CGFloat = 18
    static let step: CGFloat = 28
    static let badgeSize: CGFloat = 26

    var onPass: ((Int) -> Void)?
    var onToggle: (() -> Void)?
    private let badge = StateBadge(diameter: OutlineRowCell.badgeSize)
    private let title = lineLabel(font: WF.text(14, .semibold), color: RV.text)
    private let chevron = NSButton()
    private let badges = NSStackView()
    private let progress = lineLabel(font: WF.text(12, .medium), color: RV.secondary)
    private let passPopup = FlatPopUpButton()
    private let role = lineLabel(font: WF.text(12.5), color: RV.secondary)
    private let note = lineLabel(font: WF.text(12.5), color: RV.secondary)
    private let verdict = lineLabel(font: WF.text(12.5, .semibold), color: RV.dim)
    private let duration = lineLabel(font: WF.mono(11.5), color: RV.dim)
    private var leading: NSLayoutConstraint!
    private var content = OutlineRowContent()

    override init(frame: NSRect) {
        super.init(frame: frame)
        badges.orientation = .horizontal
        badges.spacing = 4
        passPopup.target = self
        passPopup.action = #selector(passChosen)
        chevron.isBordered = false
        chevron.imagePosition = .imageOnly
        chevron.target = self
        chevron.action = #selector(toggleTapped)
        chevron.translatesAutoresizingMaskIntoConstraints = false
        chevron.widthAnchor.constraint(equalToConstant: 18).isActive = true
        for v in [verdict, duration] { v.setContentCompressionResistancePriority(.init(700), for: .horizontal) }
        // The title gives way last: the badges and the pass popup shorten before it.
        title.setContentCompressionResistancePriority(.init(760), for: .horizontal)
        passPopup.setContentCompressionResistancePriority(.init(600), for: .horizontal)
        title.setContentHuggingPriority(.required, for: .horizontal)
        let topSpacer = NSView()
        topSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let top = NSStackView(views: [title, chevron, badges, progress, passPopup, topSpacer])
        top.orientation = .horizontal
        top.alignment = .centerY
        top.spacing = 6
        top.setCustomSpacing(2, after: title)
        let bottomSpacer = NSView()
        bottomSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let bottom = NSStackView(views: [role, verdict, note, bottomSpacer, duration])
        bottom.orientation = .horizontal
        bottom.alignment = .firstBaseline
        bottom.spacing = 8
        let text = NSStackView(views: [top, bottom])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        text.translatesAutoresizingMaskIntoConstraints = false
        for v in [top, bottom] { v.widthAnchor.constraint(equalTo: text.widthAnchor).isActive = true }
        addSubview(badge)
        addSubview(text)
        textField = title
        leading = badge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inset)
        NSLayoutConstraint.activate([
            leading, badge.centerYAnchor.constraint(equalTo: centerYAnchor),
            text.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 11),
            text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            text.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The x of the timeline at `depth`: the centre of that level's badges.
    static func railX(_ depth: Int) -> CGFloat { inset + badgeSize / 2 + CGFloat(depth) * step }

    func show(_ c: OutlineRowContent, expanded: Bool = true) {
        content = c
        leading.constant = Self.inset + CGFloat(c.depth) * Self.step
        badge.look = c.badge
        title.stringValue = c.title
        chevron.isHidden = !c.isContainer
        chevron.image = WF.symbol(expanded ? "chevron.down" : "chevron.right", size: 9.5, weight: .bold, color: RV.secondary, for: self)
        badges.setViews(c.badges.map {
            let tag = TagView($0, color: RV.secondary, filled: true, font: WF.text(11, .medium))
            tag.setContentCompressionResistancePriority(.init(650), for: .horizontal)
            return tag
        }, in: .leading)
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
        role.stringValue = c.role
        role.isHidden = c.role.isEmpty
        note.stringValue = c.note
        note.isHidden = c.note.isEmpty
        verdict.stringValue = c.verdict
        verdict.textColor = c.verdictColor
        verdict.isHidden = c.verdict.isEmpty
        duration.stringValue = c.duration
        duration.isHidden = c.duration.isEmpty
        toolTip = c.tooltip
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let rail = content.rail
        func line(_ depth: Int, from y0: CGFloat, to y1: CGFloat, done: Bool) {
            WF.resolve(done ? WF.railDone : WF.rail, for: self).setFill()
            NSRect(x: Self.railX(depth) - 1, y: min(y0, y1), width: 2, height: abs(y1 - y0)).fill()
        }
        for (depth, through) in rail.through.enumerated() {
            if let done = through { line(depth, from: 0, to: bounds.height, done: done) }
        }
        let mid = bounds.midY, half = Self.badgeSize / 2 + 3
        // Not flipped: the top of the row is maxY.
        let top = isFlipped ? bounds.minY : bounds.maxY, bottom = isFlipped ? bounds.maxY : bounds.minY
        let towardTop: CGFloat = isFlipped ? -half : half
        if let done = rail.above { line(content.depth, from: top, to: mid + towardTop, done: done) }
        if let done = rail.below { line(content.depth, from: mid - towardTop, to: bottom, done: done) }
    }

    @objc private func passChosen() { onPass?(passPopup.selectedTag()) }
    @objc private func toggleTapped() { onToggle?() }
}
