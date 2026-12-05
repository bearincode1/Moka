import AppKit
import IDEmCodeReview
import IDEmCore

/// A recipe in the outline editor: the header (name, scope, Run…, Open JSON), the edit toolbar, the outline in edit mode
/// beside the inspector of the selected node, and the issues footer. Built-in recipes are read-only, with "Duplicate to
/// project" instead of the edit tools; project and user recipes are edited in place. Every edit is a `RecipeEditing`
/// operation on the recipe in memory, re-validated at once and saved to the recipe's file 300 ms after the last edit.
/// A change to the file by anyone else reloads the editor; with edits not saved yet, the user chooses which to keep.
@MainActor final class RecipeEditorView: ThemedView {
    enum ConflictChoice { case keepMine, useFile }

    /// Run… : the recipe as edited (saved first).
    var onRun: ((RecipeEntry) -> Void)?
    /// Open JSON: the recipe's file.
    var onOpenJSON: ((URL) -> Void)?
    /// "Duplicate to project" wrote a copy: its entry id (`project/<name>`).
    var onDuplicated: ((String) -> Void)?
    /// Asks which version to keep when the file changed on disk while edits were not saved yet. Tests replace it.
    var resolveConflict: (@escaping (ConflictChoice) -> Void) -> Void = { _ in }

    let entry: RecipeEntry
    let outline: RecipeOutlineView
    private(set) var recipe: WorkflowRecipe
    /// Edits not written to the file yet (a save is pending, or waits for the user's choice).
    private(set) var hasUnsavedEdits = false
    var isReadOnly: Bool { entry.scope == .builtIn }

    private let library: WorkflowLibrary
    private let roles: () -> [WorkflowRole]
    /// False while the recipe never parsed: there is no tree to edit.
    private var loaded: Bool
    private var issues: [ValidationIssue] = []
    private var parseError: String?
    private var saveError: String?
    /// The file's content as last written or read here: a watcher event finding the same bytes is not a change.
    private var diskBytes: Data?
    private var pendingSave: DispatchWorkItem?
    /// The user is choosing between their edits and the file.
    private var resolving = false

    private let titleLabel = lineLabel(font: RV.sans(UI.Font.title, .semibold), color: RV.text)
    private let scopeTag = TagView("", color: RV.secondary, filled: false, font: RV.mono(10))
    private let subtitle = WrapLabel("", font: RV.sans(UI.Font.body), color: RV.secondary)
    private let editRow = NSStackView()
    private let readOnlyNote = lineLabel("Built-in recipes are read-only. Duplicate one to the project to edit it.",
                                         font: RV.sans(UI.Font.body), color: RV.secondary)
    private var buttons: [Tool: FlatButton] = [:]
    private let split = ThemedSplitView()
    private let inspector = ThemedView()
    private let inspectorTitle = lineLabel(font: RV.sans(UI.Font.body, .semibold), color: RV.text)
    private let inspectorBody = WrapLabel("", font: RV.sans(UI.Font.body), color: RV.secondary)
    private let footer = IssuesFooter()

    private enum Tool: String, CaseIterable {
        case addStep = "+ Step", addReview = "+ Review", addCommand = "+ Command", addApproval = "+ Approval"
        case addLoop = "+ Loop", addParallel = "+ Parallel"
        case duplicate = "Duplicate", delete = "Delete", wrapLoop = "Wrap in Loop", wrapParallel = "Wrap in Parallel"
        case unwrap = "Unwrap"
        case duplicateToProject = "Duplicate to project", openJSON = "Open JSON", run = "Run…"

        static let editing: [Tool] = [.addStep, .addReview, .addCommand, .addApproval, .addLoop, .addParallel,
                                      .duplicate, .delete, .wrapLoop, .wrapParallel, .unwrap]
        static let header: [Tool] = [.duplicateToProject, .openJSON, .run]

        var newKind: NewNodeKind? {
            switch self {
            case .addStep: return .step
            case .addReview: return .review
            case .addCommand: return .command
            case .addApproval: return .approval
            case .addLoop: return .loop
            case .addParallel: return .parallel
            default: return nil
            }
        }
    }

    init(entry: RecipeEntry, library: WorkflowLibrary, roles: @escaping () -> [WorkflowRole]) {
        self.entry = entry
        self.library = library
        self.roles = roles
        recipe = entry.recipe ?? WorkflowRecipe(version: 1, name: entry.name, description: nil, inputs: [:], steps: [])
        loaded = entry.recipe != nil
        parseError = entry.error
        diskBytes = entry.url != nil ? Data(entry.text.utf8) : nil
        outline = RecipeOutlineView(recipe: recipe, mode: .edit)
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        resolveConflict = { [weak self] done in self?.conflictAlert(done) }
        build()
        refresh(select: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// A pending save is written before the editor leaves the window (another selection, the panel going away), and
    /// its undo actions go: nothing is left to undo them.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, window != nil {
            flushPendingSave()
            undoManager?.removeAllActions(withTarget: self)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    // MARK: Disk

    /// Writes edits not saved yet now. A file deleted meanwhile stays deleted: the edits are dropped. A file someone
    /// else changed since it was last written or read here is not overwritten: that is a change on disk
    /// (`reloadFromDisk`), unless the user chose to keep their edits (`force`).
    func flushPendingSave() { save(force: false) }

    private func save(force: Bool) {
        pendingSave?.cancel()
        pendingSave = nil
        guard hasUnsavedEdits, !resolving, let url = entry.url else { return }
        guard let current = try? Data(contentsOf: url) else {
            hasUnsavedEdits = false
            return
        }
        if !force, current != diskBytes {
            reloadFromDisk()
            return
        }
        do {
            diskBytes = try library.save(recipe, to: url)
            hasUnsavedEdits = false
            saveError = nil
            parseError = nil
        } catch {
            saveError = "Could not save: \(error.localizedDescription)"
        }
        refreshFooter()
        refreshControls()
    }

    /// The library changed (its watcher): the same bytes as last written or read are no change to the file, but the
    /// recipe is validated again (roles may have changed). A file that no longer parses keeps the tree and shows why in
    /// the footer. A file that parses replaces the tree. Either way, with edits not saved yet the user chooses first:
    /// nothing is ever written over someone else's change without asking. The choice outlives the editor (another
    /// selection meanwhile).
    func reloadFromDisk() {
        guard !resolving else { return }
        guard let url = entry.url, let data = try? Data(contentsOf: url), data != diskBytes else {
            refresh(select: nil)
            return
        }
        switch WorkflowLibrary.parse(data, name: entry.name) {
        case .failure(let error):
            // The known bytes stay: the broken file still counts as a change, so no save writes over it unasked.
            parseError = error.message
            refreshFooter()
            if hasUnsavedEdits { askWhichToKeep() }
        case .success(let theirs):
            guard hasUnsavedEdits, theirs != recipe else { adopt(theirs, data); return }
            askWhichToKeep()
        }
    }

    /// "The file changed on disk": Keep mine writes the edits over the file; Use the file drops them.
    private func askWhichToKeep() {
        pendingSave?.cancel()
        pendingSave = nil
        resolving = true
        resolveConflict { choice in
            self.resolving = false
            switch choice {
            case .keepMine: self.save(force: true)
            case .useFile: self.useFile()
            }
        }
    }

    /// Drops the edits not saved yet and takes the file as it is now (not as it was when the question was asked). A
    /// file that does not parse leaves the editor as for a recipe that never parsed: shown, not editable, until the file
    /// parses again.
    private func useFile() {
        hasUnsavedEdits = false
        guard let url = entry.url, let data = try? Data(contentsOf: url) else { return }
        switch WorkflowLibrary.parse(data, name: entry.name) {
        case .success(let theirs):
            adopt(theirs, data)
        case .failure(let error):
            diskBytes = nil
            parseError = error.message
            loaded = false
            undoManager?.removeAllActions(withTarget: self)
            refresh(select: nil)
        }
    }

    private func adopt(_ theirs: WorkflowRecipe, _ data: Data) {
        pendingSave?.cancel()
        pendingSave = nil
        hasUnsavedEdits = false
        diskBytes = data
        parseError = nil
        saveError = nil
        recipe = theirs
        loaded = true
        undoManager?.removeAllActions(withTarget: self)
        refresh(select: nil)
    }

    private func scheduleSave() {
        pendingSave?.cancel()
        let item = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.flushPendingSave() } }
        pendingSave = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(300), execute: item)
    }

    private func conflictAlert(_ done: @escaping (ConflictChoice) -> Void) {
        let alert = NSAlert()
        alert.messageText = "The file changed on disk"
        alert.informativeText = "“\(entry.name)” was changed outside the editor while your edits were not saved yet."
        alert.addButton(withTitle: "Keep mine")
        alert.addButton(withTitle: "Use the file")
        let finish: (NSApplication.ModalResponse) -> Void = { done($0 == .alertFirstButtonReturn ? .keepMine : .useFile) }
        if let window { alert.beginSheetModal(for: window, completionHandler: finish) } else { finish(alert.runModal()) }
    }

    // MARK: Edits

    private var canEdit: Bool { !isReadOnly && loaded }

    /// Applies `op` to a copy of the recipe; it returns the node to select. A failing op beeps and changes nothing; one
    /// that changes nothing (a node dropped where it is) does nothing.
    private func edit(_ name: String, _ op: (inout WorkflowRecipe) throws -> String?) {
        guard canEdit else { NSSound.beep(); return }
        var next = recipe
        let select: String?
        do { select = try op(&next) } catch { NSSound.beep(); return }
        guard next != recipe else { return }
        commit(next, select: select, actionName: name)
    }

    /// Makes `next` the recipe (undoably: undo restores the snapshot and selection before), validates and saves it.
    private func commit(_ next: WorkflowRecipe, select: String?, actionName: String) {
        let previous = recipe
        let previousSelection = outline.selectedNodeID
        undoManager?.registerUndo(withTarget: self) { editor in
            MainActor.assumeIsolated { editor.commit(previous, select: previousSelection, actionName: actionName) }
        }
        undoManager?.setActionName(actionName)
        recipe = next
        hasUnsavedEdits = true
        refresh(select: select)
        scheduleSave()
    }

    private func add(_ kind: NewNodeKind) {
        let node = RecipeEditing.newNode(kind, in: recipe)
        let selected = outline.selectedNodeID.flatMap(recipe.node)
        edit("Add \(node.typeName.capitalized)") { r in
            if let selected, selected.isContainer {
                try RecipeEditing.insert(node, after: nil, inside: selected.id, in: &r)
            } else {
                try RecipeEditing.insert(node, after: selected?.id, inside: nil, in: &r)
            }
            return node.id
        }
    }

    private func perform(_ command: RecipeOutlineView.EditCommand) {
        guard let id = outline.selectedNodeID, let loc = RecipeEditing.locate(id, in: recipe.steps) else {
            NSSound.beep()
            return
        }
        let siblings = siblings(in: loc.parent)
        switch command {
        case .moveUp, .moveDown:
            let target = loc.index + (command == .moveUp ? -1 : 1)
            guard siblings.indices.contains(target) else { NSSound.beep(); return }
            // The index counts the node itself: below the next sibling is past it.
            edit("Move") { r in
                try RecipeEditing.move(id, toParent: loc.parent, index: command == .moveUp ? target : target + 1, in: &r)
                return id
            }
        case .nest:
            guard loc.index > 0, siblings[loc.index - 1].isContainer else { NSSound.beep(); return }
            let container = siblings[loc.index - 1]
            edit("Move") { r in
                try RecipeEditing.move(id, toParent: container.id, index: container.children.count, in: &r)
                return id
            }
        case .unnest:
            guard let parent = loc.parent, let outer = RecipeEditing.locate(parent, in: recipe.steps) else {
                NSSound.beep()
                return
            }
            edit("Move") { r in
                try RecipeEditing.move(id, toParent: outer.parent, index: outer.index + 1, in: &r)
                return id
            }
        case .delete:
            let next = selectionAfterRemoving(id, at: loc)
            edit("Delete") { r in
                RecipeEditing.delete(id, in: &r)
                return next
            }
        case .duplicate:
            edit("Duplicate") { r in
                guard let copy = RecipeEditing.duplicate(id, in: &r) else { throw RecipeEditError.unknownID(id) }
                return copy
            }
        }
    }

    private func wrapSelection(in kind: NewNodeKind) {
        guard let id = outline.selectedNodeID else { NSSound.beep(); return }
        edit("Wrap") { r in try RecipeEditing.wrap([id], in: kind, in: &r) }
    }

    private func unwrapSelection() {
        guard let id = outline.selectedNodeID, let node = recipe.node(id),
              let loc = RecipeEditing.locate(id, in: recipe.steps) else { NSSound.beep(); return }
        let next = node.children.first?.id ?? selectionAfterRemoving(id, at: loc)
        edit("Unwrap") { r in
            try RecipeEditing.unwrap(id, in: &r)
            return next
        }
    }

    private func move(_ id: String, into parent: String?, at index: Int) {
        edit("Move") { r in
            try RecipeEditing.move(id, toParent: parent, index: index, in: &r)
            return id
        }
    }

    private func siblings(in parent: String?) -> [WorkflowNode] {
        parent.flatMap { recipe.node($0)?.children } ?? recipe.steps
    }

    /// What to select once a node is gone: its next sibling, else its previous one, else its parent.
    private func selectionAfterRemoving(_ id: String, at loc: (parent: String?, index: Int)) -> String? {
        let siblings = siblings(in: loc.parent)
        if loc.index + 1 < siblings.count { return siblings[loc.index + 1].id }
        if loc.index > 0 { return siblings[loc.index - 1].id }
        return loc.parent
    }

    /// Copies the built-in recipe to `.idem/workflows/<name>.workflow.json`, or `<name>-copy`, `<name>-copy-2`… when
    /// the name is taken.
    private func duplicateToProject() {
        var attempt = 0
        while true {
            let name = attempt == 0 ? entry.name : attempt == 1 ? "\(entry.name)-copy" : "\(entry.name)-copy-\(attempt)"
            do {
                _ = try library.duplicateToProject(entry, as: name)
                onDuplicated?("\(WorkflowScope.project.rawValue)/\(name)")
                return
            } catch WorkflowLibraryError.alreadyExists {
                attempt += 1
            } catch {
                let alert = NSAlert()
                alert.messageText = "Could not duplicate the recipe"
                alert.informativeText = error.localizedDescription
                if let window { alert.beginSheetModal(for: window, completionHandler: nil) } else { alert.runModal() }
                return
            }
        }
    }

    /// Run… : saves, then launches the recipe as it is now; not when it could not be saved (the launch's recipe text is
    /// the file's).
    private func runRecipe() {
        flushPendingSave()
        guard !hasUnsavedEdits, saveError == nil else { NSSound.beep(); return }
        var current = entry
        current.recipe = recipe
        current.error = nil
        if let diskBytes { current.text = String(decoding: diskBytes, as: UTF8.self) }
        onRun?(current)
    }

    // MARK: Refresh

    /// Validates, shows the tree with its issues, and selects `select` (revealing it) when given.
    private func refresh(select: String?) {
        let known = Dictionary(roles().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        issues = loaded ? RecipeValidator.validate(recipe, role: { known[$0] }) : []
        outline.issues = Dictionary(grouping: issues.filter { $0.nodeID != nil }, by: { $0.nodeID ?? "" })
        outline.update(recipe: recipe, mode: .edit)
        if let select {
            outline.reveal(node: select)
            outline.selectedNodeID = select
        }
        titleLabel.stringValue = entry.name
        let text = loaded ? (recipe.description ?? "") : (parseError ?? entry.error ?? "")
        subtitle.stringValue = text
        subtitle.isHidden = text.isEmpty
        refreshFooter()
        refreshControls()
        refreshInspector()
    }

    private func refreshControls() {
        let selected = outline.selectedNodeID.flatMap(recipe.node)
        let hasErrors = issues.contains { $0.severity == .error }
        for (tool, button) in buttons {
            switch tool {
            case .duplicateToProject: button.isHidden = !isReadOnly; button.isEnabled = entry.recipe != nil
            case .openJSON: button.isHidden = entry.url == nil
            case .run: button.isEnabled = loaded && !hasErrors && saveError == nil
            case .duplicate, .delete, .wrapLoop, .wrapParallel: button.isEnabled = canEdit && selected != nil
            case .unwrap: button.isEnabled = canEdit && selected?.isContainer == true
            default: button.isEnabled = canEdit
            }
        }
        editRow.isHidden = isReadOnly
        readOnlyNote.isHidden = !isReadOnly
        outline.isEditable = canEdit
    }

    /// Until the node inspectors: the selected node's kind and its validation messages.
    private func refreshInspector() {
        guard let node = outline.selectedNodeID.flatMap(recipe.node) else {
            inspectorTitle.stringValue = "Recipe"
            let messages = issues.filter { $0.nodeID == nil }.map(\.message)
            inspectorBody.stringValue = messages.isEmpty ? "Select a node to see its problems." : messages.joined(separator: "\n")
            return
        }
        inspectorTitle.stringValue = "\(node.typeName) · \(node.id)"
        let messages = issues.filter { $0.nodeID == node.id }.map(\.message)
        inspectorBody.stringValue = messages.isEmpty ? "No problems." : messages.joined(separator: "\n")
    }

    /// The parse or save error first, then every validation issue; clicking one selects its node.
    private func refreshFooter() {
        var rows: [IssuesFooter.Row] = []
        for message in [parseError, saveError].compactMap({ $0 }) {
            rows.append(.init(text: "✗ \(message)", color: RV.red, nodeID: nil))
        }
        for issue in issues {
            let error = issue.severity == .error
            rows.append(.init(text: "\(error ? "✗" : "▲") \(issue.message)", color: error ? RV.red : RV.orange,
                              nodeID: issue.nodeID))
        }
        footer.show(rows)
    }

    private func selectIssue(_ row: IssuesFooter.Row) {
        guard let id = row.nodeID, recipe.node(id) != nil else { return }
        outline.reveal(node: id)
        outline.selectedNodeID = id
        refreshControls()
        refreshInspector()
    }

    // MARK: Test hooks

    /// The titles of the toolbar's visible buttons, header first.
    var toolbarTitles: [String] {
        (Tool.header + Tool.editing).filter { tool in
            guard let button = buttons[tool], !button.isHidden else { return false }
            return !(Tool.editing.contains(tool) && editRow.isHidden)
        }.map(\.rawValue)
    }

    func isEnabled(_ title: String) -> Bool {
        refreshControls()   // the selection may have been set without `onSelect`
        return Tool(rawValue: title).flatMap { buttons[$0] }?.isEnabled ?? false
    }

    /// Taps a visible, enabled toolbar button.
    func tap(_ title: String) {
        guard toolbarTitles.contains(title), isEnabled(title), let tool = Tool(rawValue: title) else { return }
        toolTapped(tool)
    }

    var issueTexts: [String] { footer.rows.map(\.text) }
    func tapIssue(_ index: Int) { selectIssue(footer.rows[index]) }
    var inspectorText: String { "\(inspectorTitle.stringValue)\n\(inspectorBody.stringValue)" }
    var titleText: String { titleLabel.stringValue }
    var subtitleText: String { subtitle.isHidden ? "" : subtitle.stringValue }

    // MARK: Layout

    @objc private func buttonTapped(_ sender: FlatButton) {
        guard let tool = buttons.first(where: { $0.value === sender })?.key else { return }
        toolTapped(tool)
    }

    private func toolTapped(_ tool: Tool) {
        if let kind = tool.newKind { add(kind); return }
        switch tool {
        case .duplicate: perform(.duplicate)
        case .delete: perform(.delete)
        case .wrapLoop: wrapSelection(in: .loop)
        case .wrapParallel: wrapSelection(in: .parallel)
        case .unwrap: unwrapSelection()
        case .duplicateToProject: duplicateToProject()
        case .openJSON: if let url = entry.url { onOpenJSON?(url) }
        case .run: runRecipe()
        default: break
        }
    }

    private func build() {
        fill = { $0.editor }
        for tool in Tool.allCases {
            let button = FlatButton(title: tool.rawValue, style: tool == .run ? .primary : .secondary, size: .small,
                                    target: self, action: #selector(buttonTapped(_:)))
            buttons[tool] = button
        }
        outline.onSelect = { [weak self] _ in
            self?.refreshControls()
            self?.refreshInspector()
        }
        outline.onEditCommand = { [weak self] in self?.perform($0) }
        outline.onMove = { [weak self] id, parent, index in self?.move(id, into: parent, at: index) }
        footer.onSelect = { [weak self] in self?.selectIssue($0) }
        scopeTag.text = WorkflowStyle.scopeTitle(entry.scope)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.init(200), for: .horizontal)
        let titleRow = NSStackView(views: [titleLabel, scopeTag, spacer] + Tool.header.compactMap { buttons[$0] })
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 8
        editRow.orientation = .horizontal
        editRow.alignment = .centerY
        editRow.spacing = 6
        editRow.setViews(Tool.editing.compactMap { buttons[$0] }, in: .leading)
        // Too narrow: the row is cut rather than widening the panel.
        editRow.setClippingResistancePriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [titleRow, subtitle, editRow, readOnlyNote])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 6
        header.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 10, right: 12)
        titleRow.widthAnchor.constraint(equalTo: header.widthAnchor, constant: -28).isActive = true
        subtitle.widthAnchor.constraint(equalTo: header.widthAnchor, constant: -28).isActive = true
        editRow.widthAnchor.constraint(lessThanOrEqualTo: header.widthAnchor, constant: -28).isActive = true

        // The inspector (Task 25 fills it): for now the selected node's validation messages.
        inspector.fill = { $0.editor }
        let inspectorStack = NSStackView(views: [inspectorTitle, inspectorBody])
        inspectorStack.orientation = .vertical
        inspectorStack.alignment = .leading
        inspectorStack.spacing = 6
        inspectorStack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        inspectorStack.translatesAutoresizingMaskIntoConstraints = false
        inspector.addSubview(inspectorStack)
        NSLayoutConstraint.activate([
            inspectorStack.topAnchor.constraint(equalTo: inspector.topAnchor),
            inspectorStack.leadingAnchor.constraint(equalTo: inspector.leadingAnchor),
            inspectorStack.trailingAnchor.constraint(equalTo: inspector.trailingAnchor),
            inspectorBody.widthAnchor.constraint(equalTo: inspectorStack.widthAnchor, constant: -24),
        ])

        split.isVertical = true
        // The panes start at sizes their minimum widths fit in; at zero size the split's first layout breaks them.
        split.frame = NSRect(x: 0, y: 0, width: 800, height: 400)
        outline.frame = NSRect(x: 0, y: 0, width: 520, height: 400)
        inspector.frame = NSRect(x: 521, y: 0, width: 279, height: 400)
        split.addArrangedSubview(outline)
        split.addArrangedSubview(inspector)
        split.setHoldingPriority(.init(240), forSubviewAt: 0)
        split.setHoldingPriority(.init(260), forSubviewAt: 1)
        NSLayoutConstraint.activate([
            outline.widthAnchor.constraint(greaterThanOrEqualToConstant: 200),
            inspector.widthAnchor.constraint(greaterThanOrEqualToConstant: 180),
            inspector.widthAnchor.constraint(equalToConstant: 280).withPriority(.init(250)),
        ])

        for v in [header, split, footer] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor), header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            split.topAnchor.constraint(equalTo: header.bottomAnchor), split.leadingAnchor.constraint(equalTo: leadingAnchor),
            split.trailingAnchor.constraint(equalTo: trailingAnchor),
            footer.topAnchor.constraint(equalTo: split.bottomAnchor), footer.leadingAnchor.constraint(equalTo: leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: trailingAnchor), footer.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
}

// MARK: - Issues footer

/// The recipe's problems, one clickable line each, under a hairline; hidden when there are none.
@MainActor private final class IssuesFooter: ThemedView {
    struct Row {
        var text: String
        var color: NSColor
        var nodeID: String?
    }

    var onSelect: ((Row) -> Void)?
    private(set) var rows: [Row] = []
    private let stack = NSStackView()
    private let scroll = NSScrollView()
    private lazy var height = scroll.heightAnchor.constraint(equalToConstant: 0)
    private static let rowHeight: CGFloat = 20

    override init(frame: NSRect) {
        super.init(frame: frame)
        fill = { $0.editor }
        topBorder = true
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 12, bottom: 4, right: 12)
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor, constant: 1), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor), stack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            height,
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ new: [Row]) {
        rows = new
        stack.setViews(new.enumerated().map { i, row in
            let button = NSButton(title: "", target: self, action: #selector(rowTapped(_:)))
            button.isBordered = false
            button.tag = i
            button.alignment = .left
            button.lineBreakMode = .byTruncatingTail
            button.attributedTitle = NSAttributedString(string: row.text, attributes: [
                .font: RV.sans(UI.Font.body), .foregroundColor: row.color,
            ])
            button.toolTip = row.text
            button.heightAnchor.constraint(equalToConstant: Self.rowHeight).isActive = true
            button.setContentCompressionResistancePriority(.init(200), for: .horizontal)
            return button
        }, in: .top)
        isHidden = new.isEmpty
        height.constant = new.isEmpty ? 0 : CGFloat(min(new.count, 5)) * Self.rowHeight + 8
    }

    @objc private func rowTapped(_ sender: NSButton) {
        guard rows.indices.contains(sender.tag) else { return }
        onSelect?(rows[sender.tag])
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
