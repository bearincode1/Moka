import AppKit
import MokaCodeReview
import MokaCore

/// The roles steps can use: the list (name, id, scope) on the left, the selected role on the right. Built-in roles are
/// read-only, with "Customize for project" (a project copy with the same id, which then applies). Project and user roles
/// are edited in place: name, access, instructions, profile and model. As in the recipe inspector, single-line fields
/// commit when their editing ends, the instructions after a pause in typing and when they lose the focus (or the sheet
/// closes), popups at once; every commit writes the role's file (`WorkflowLibrary.saveRole`). A role that shadows one
/// of the same id offers "Revert to built-in" (or to the user role), any other one Delete, both after asking. New role
/// asks for the id first; it is fixed once the role exists. When the project's Workflows settings pick the agent for a
/// role, a note says so: they apply over the role's own profile and model.
@MainActor public final class RolesSheet: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    /// Asks before a role file is deleted: message, informative text, the button that confirms, and the answer.
    typealias Confirm = (_ message: String, _ informative: String, _ button: String, _ done: @escaping (Bool) -> Void) -> Void

    /// A role was written or deleted (the library has read it already).
    public var onChange: (() -> Void)?
    /// Tests replace it.
    var confirm: Confirm = { _, _, _, _ in }

    private struct Entry { let role: WorkflowRole; let scope: WorkflowScope }

    private let library: WorkflowLibrary
    private let profiles: [AgentProfile]
    private let advertisedModels: (String) -> [String]
    private let roleSetting: (String) -> FlowStageChoice?
    private var entries: [Entry] = []
    /// The role the fields show (and edit).
    private var shownID: String?
    /// New role: the id is being entered.
    private var creating = false
    /// Set while the sheet changes the table itself, so its notifications are not taken for the user's.
    private var updating = false
    private var panel: NSPanel?
    private static var presented: [RolesSheet] = []

    private let table = NSTableView()
    private let form = InspectorForm()
    private var name: FieldCommit!
    private var access: FlatPopUpButton!
    private var profile: FlatPopUpButton!
    private var model: FieldCommit!
    private var instructions: PromptEditor!
    private let titleLabel = lineLabel(font: RV.sans(UI.Font.title, .semibold), color: RV.text)
    private let scopeTag = TagView("", color: RV.secondary, filled: false, font: RV.mono(10))
    private let idLabel = lineLabel(font: RV.mono(UI.Font.body), color: RV.secondary)
    private let note = WrapLabel("", font: RV.sans(UI.Font.body), color: RV.secondary)
    private let saveError = WrapLabel("", font: RV.sans(UI.Font.body), color: RV.red)
    private let customizeButton = WorkflowButton(title: "Customize for project", style: .secondary, size: .small, target: nil, action: nil)
    private let revertButton = WorkflowButton(title: "Revert to built-in", style: .secondary, size: .small, target: nil, action: nil)
    private let deleteButton = WorkflowButton(title: "Delete", style: .secondary, size: .small, target: nil, action: nil)
    private let newButton = WorkflowButton(title: "+ New role", style: .secondary, size: .small, target: nil, action: nil)
    private let doneButton = WorkflowButton(title: "Done", style: .primary, target: nil, action: nil)
    private var doneTwin: RoastButtonTwin!
    private var createTwin: RoastButtonTwin!
    private var cancelTwin: RoastButtonTwin!
    private let draftTitle = lineLabel("New role", font: RV.sans(UI.Font.title, .semibold), color: RV.text)
    private var observer: RoastAppearanceObserver?
    private let detail = NSStackView()
    private let draft = NSStackView()
    private let idField = WorkflowField()
    private let idError = WrapLabel("", font: RV.sans(UI.Font.body), color: RV.red)

    /// `advertisedModels`: a profile's models; `roleSetting`: the project's Workflows setting for a role, if any.
    public init(library: WorkflowLibrary, profiles: [AgentProfile],
                advertisedModels: @escaping (String) -> [String] = { _ in [] },
                roleSetting: @escaping (String) -> FlowStageChoice? = { _ in nil }) {
        self.library = library
        self.profiles = profiles
        self.advertisedModels = advertisedModels
        self.roleSetting = roleSetting
        super.init(nibName: nil, bundle: nil)
        confirm = { [weak self] message, informative, button, done in self?.ask(message, informative, button, done) }
        makeControls()
        reloadEntries()
        show(entries.first?.role.id)
    }
    required init?(coder: NSCoder) { fatalError() }

    public override func loadView() {
        let root = RoastSheetRoot(frame: NSRect(x: 0, y: 0, width: 760, height: 540))
        root.fill = { $0.panel }
        view = root
        observer = RoastAppearanceObserver { [weak self] in self?.refreshRoast() }
        root.roastObserver = observer
        layout(in: root)
        refreshRoast()
        selectRow(of: shownID)
    }

    /// The sheet on `window`; Done closes it.
    public func present(in window: NSWindow) {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 760, height: 540), styleMask: [.titled, .resizable],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.title = "Roles"
        panel.contentViewController = self
        panel.minSize = NSSize(width: 640, height: 480)
        self.panel = panel
        Self.presented.append(self)
        window.beginSheet(panel) { [weak self] _ in
            guard let self else { return }
            self.panel?.contentViewController = nil
            self.panel = nil
            Self.presented.removeAll { $0 === self }
        }
    }

    /// What is being typed is committed whichever way the sheet goes.
    public override func viewWillDisappear() {
        endEditing()
        super.viewWillDisappear()
    }

    // MARK: Showing

    private func reloadEntries() {
        entries = library.roles.compactMap { role in library.roleScope(role.id).map { Entry(role: role, scope: $0) } }
    }

    /// Re-reads the roles; the table keeps its rows (and selection) when the same roles are listed.
    private func refreshList() {
        let before = entries.map(\.role.id)
        reloadEntries()
        guard isViewLoaded else { return }
        if entries.map(\.role.id) == before {
            table.reloadData(forRowIndexes: IndexSet(integersIn: 0..<entries.count), columnIndexes: IndexSet(integer: 0))
        } else {
            updating = true
            table.reloadData()
            updating = false
            selectRow(of: creating ? nil : shownID)
        }
    }

    private func selectRow(of id: String?) {
        guard isViewLoaded else { return }
        updating = true
        defer { updating = false }
        if let i = entries.firstIndex(where: { $0.role.id == id }) {
            table.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
            table.scrollRowToVisible(i)
        } else {
            table.deselectAll(nil)
        }
    }

    /// Shows role `id` (nil: none), its fields overwritten.
    private func show(_ id: String?) {
        creating = false
        shownID = id
        refreshDetail(force: true)
    }

    /// Shows the role's current file; a field the user is typing something else in keeps it unless `force`.
    private func refreshDetail(force: Bool) {
        draft.isHidden = !creating
        guard !creating, let id = shownID, let role = library.role(id), let scope = library.roleScope(id) else {
            detail.isHidden = true
            return
        }
        detail.isHidden = false
        titleLabel.stringValue = role.name
        scopeTag.text = WorkflowStyle.scopeTitle(scope)
        idLabel.stringValue = role.id
        name.show(role.name, force: force)
        access.selectItem(at: role.access == .write ? 1 : 0)

        profile.removeAllItems()
        profile.addItem(withTitle: "Default")
        for p in profiles {
            profile.addItem(withTitle: p.name)
            profile.lastItem?.representedObject = p.id
        }
        if let id = role.profile, !profiles.contains(where: { $0.id == id }) {
            profile.addItem(withTitle: "\(id) (not installed)")
            profile.lastItem?.representedObject = id
        }
        profile.selectItem(at: profile.itemArray.firstIndex { $0.representedObject as? String == role.profile } ?? 0)
        let combo = model.field as! NSComboBox
        let models = role.profile.map(advertisedModels) ?? []
        if combo.objectValues.compactMap({ $0 as? String }) != models {
            combo.removeAllItems()
            combo.addItems(withObjectValues: models)
            combo.numberOfVisibleItems = max(1, min(10, models.count))
        }
        model.show(role.model ?? "", force: force)
        instructions.show(role.instructions, force: force)
        form.isEditable = scope != .builtIn
        form.setAvailable("model", role.profile != nil)

        note.stringValue = overrideNote(id) ?? ""
        note.isHidden = note.stringValue.isEmpty
        let fallback = fallbackScope(id, below: scope)
        customizeButton.isHidden = scope != .builtIn
        revertButton.isHidden = scope == .builtIn || fallback == nil
        revertButton.title = fallback == .user ? "Revert to user role" : "Revert to built-in"
        deleteButton.isHidden = scope == .builtIn || fallback != nil
    }

    /// "This project runs this role with Codex · gpt-5 (Settings ▸ Workflows)." when the project's setting for the
    /// role names a profile installed here (a missing one is skipped, as at launch).
    private func overrideNote(_ id: String) -> String? {
        guard let setting = roleSetting(id), let p = profiles.first(where: { $0.id == setting.profileID }) else { return nil }
        let model = setting.model.map { $0.isEmpty ? "" : " · \($0)" } ?? ""
        return "This project runs this role with \(p.name)\(model) (Settings ▸ Workflows)."
    }

    /// The scope whose role `id` applies once the file of `scope` is gone.
    private func fallbackScope(_ id: String, below scope: WorkflowScope) -> WorkflowScope? {
        [WorkflowScope.user, .builtIn].first { $0 > scope && library.role(id, in: $0) != nil }
    }

    // MARK: Edits

    /// Edits the role shown, in its own scope's file; nothing is written when nothing changes or the role is built in.
    private func edit(_ body: (inout WorkflowRole) -> Void) {
        guard let id = shownID, let role = library.role(id), let scope = library.roleScope(id), scope != .builtIn else { return }
        var next = role
        body(&next)
        guard next != role else { return }
        write(show: id) { try self.library.saveRole(next, scope: scope) }
    }

    /// Runs a write, then shows `id` (`written`); a failure shows why and changes nothing else.
    private func write(show id: String?, _ body: () throws -> Void) {
        do {
            try body()
        } catch {
            saveError.stringValue = "Could not save: \(error.localizedDescription)"
            saveError.isHidden = false
            return
        }
        written(show: id)
    }

    /// A role file was written or deleted: the roles are read again, `id` shows, and the owner hears of it.
    private func written(show id: String?) {
        saveError.isHidden = true
        library.reload()
        let other = id != shownID
        shownID = id
        refreshList()
        refreshDetail(force: other)
        if other { selectRow(of: id) }
        onChange?()
    }

    /// Commits what is being typed in the fields of the role shown.
    private func endEditing() {
        for field in form.fields.values where field.isEditing { field.commit() }
        instructions.commit()
    }

    private func customize() {
        guard let id = shownID, let role = library.role(id), library.roleScope(id) == .builtIn else { return }
        write(show: id) { try self.library.saveRole(role, scope: .project) }
    }

    /// Revert (a role of a lower scope takes over) or Delete (the next role is shown), after asking.
    private func remove() {
        endEditing()
        guard let id = shownID, let scope = library.roleScope(id), scope != .builtIn else { return }
        let fallback = fallbackScope(id, below: scope)
        let message: String, informative: String, button: String
        if let fallback {
            let to = fallback == .builtIn ? "the built-in role" : "the user role"
            message = "Revert “\(id)” to \(to)?"
            informative = "The \(WorkflowStyle.scopeTitle(scope).lowercased()) copy of this role is deleted."
            button = "Revert"
        } else {
            message = "Delete role “\(id)”?"
            informative = "Recipes that use “\(id)” will show an error until you pick another role."
            button = "Delete"
        }
        // Reverted, the role stays (from the lower scope); deleted, the role that takes its row shows, else the last one.
        let index = entries.firstIndex { $0.role.id == id } ?? 0
        let others = entries.map(\.role.id).filter { $0 != id }
        let next = fallback != nil ? id : (others.indices.contains(index) ? others[index] : others.last)
        confirm(message, informative, button) { [weak self] ok in
            guard ok, let self else { return }
            self.write(show: next) { try self.library.deleteRole(id, scope: scope) }
        }
    }

    // MARK: New role

    private func startNewRole() {
        endEditing()
        creating = true
        idField.stringValue = ""
        idError.isHidden = true
        selectRow(of: nil)
        refreshDetail(force: true)
        view.window?.makeFirstResponder(idField)
    }

    /// Creates a read-only project role with the id entered; an id of the wrong shape or already used is refused
    /// under the field.
    private func createRole() {
        let id = idField.stringValue.trimmingCharacters(in: .whitespaces)
        let refusal: String?
        if !RecipeValidator.isValidID(id) {
            refusal = WorkflowLibraryError.invalidRoleID(id).localizedDescription
        } else if library.role(id) != nil {
            refusal = "Role id “\(id)” is already used."
        } else {
            refusal = nil
        }
        idError.stringValue = refusal ?? ""
        idError.isHidden = refusal == nil
        guard refusal == nil else { return }
        do {
            try library.saveRole(WorkflowRole(id: id, name: id, description: "", access: .readOnly, instructions: ""),
                                 scope: .project)
        } catch {
            idError.stringValue = "Could not save: \(error.localizedDescription)"
            idError.isHidden = false
            return
        }
        creating = false
        written(show: id)
    }

    private func cancelNewRole() {
        show(entries.first?.role.id)
        selectRow(of: shownID)
    }

    private func done() {
        endEditing()
        if let panel { panel.sheetParent?.endSheet(panel) }
    }

    private func ask(_ message: String, _ informative: String, _ button: String, _ done: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = informative
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        let finish: (NSApplication.ModalResponse) -> Void = { done($0 == .alertFirstButtonReturn) }
        if let window = view.window { alert.beginSheetModal(for: window, completionHandler: finish) } else { finish(alert.runModal()) }
    }

    // MARK: NSTableView

    public func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    public func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { FlatRowView() }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("RoleCell")
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? RoleCell ?? RoleCell()
        cell.identifier = id
        cell.show(entries[row].role, scope: entries[row].scope)
        return cell
    }

    /// The user picked a role: what was typed commits to the role it belongs to, then the role picked shows.
    public func tableViewSelectionDidChange(_ notification: Notification) {
        guard !updating else { return }
        endEditing()
        let row = table.selectedRow
        guard entries.indices.contains(row) else { return }
        show(entries[row].role.id)
    }

    // MARK: Test hooks

    /// `name · id · scope` per row.
    var rows: [String] { entries.map { "\($0.role.name) · \($0.role.id) · \(WorkflowStyle.scopeTitle($0.scope))" } }
    var selectedRoleID: String? { creating ? nil : shownID }
    var isEditingNewRole: Bool { creating }
    var noteText: String? { note.isHidden ? nil : note.stringValue }
    /// The messages shown: the new id's, the last save's.
    var errorText: String {
        [(creating && !idError.isHidden) ? idError.stringValue : nil, saveError.isHidden ? nil : saveError.stringValue]
            .compactMap { $0 }.joined(separator: "\n")
    }
    var actionTitles: [String] { [customizeButton, revertButton, deleteButton].filter { !$0.isHidden }.map(\.title) }
    var modelChoices: [String] { (model.field as? NSComboBox)?.objectValues.compactMap { $0 as? String } ?? [] }

    /// Clicks the role's row.
    func select(_ id: String) {
        guard let i = entries.firstIndex(where: { $0.role.id == id }) else { return }
        table.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
    }

    func text(_ name: String) -> String? {
        form.fields[name]?.text ?? (form.controls[name] as? NSTextView)?.string
    }

    /// Types `value` into a single-line field and presses Return.
    func enter(_ name: String, _ value: String) {
        guard let field = form.fields[name], field.field.isEnabled else { return }
        field.field.stringValue = value
        field.commit()
    }

    func titles(_ popup: String) -> [String] { (form.controls[popup] as? NSPopUpButton)?.itemTitles ?? [] }

    func choose(_ popup: String, _ title: String) {
        guard let button = form.controls[popup] as? NSPopUpButton, button.isEnabled, button.item(withTitle: title) != nil else { return }
        button.selectItem(withTitle: title)
        button.sendAction(button.action, to: button.target)
    }

    func isEnabled(_ name: String) -> Bool {
        switch form.controls[name] {
        case let text as NSTextView: return text.isEditable
        case let control as NSControl: return control.isEnabled
        default: return false
        }
    }

    /// Types at the end of the instructions without leaving them.
    func typeInstructions(_ text: String) {
        let view = instructions.textView
        view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
        view.insertText(text, replacementRange: view.selectedRange())
    }

    /// Taps a visible action button.
    func tap(_ title: String) {
        guard let button = [customizeButton, revertButton, deleteButton].first(where: { !$0.isHidden && $0.title == title })
        else { return }
        button.sendAction(button.action, to: button.target)
    }

    func tapNewRole() { newButton.sendAction(newButton.action, to: newButton.target) }

    /// Enters `id` as the new role's and presses Return.
    func createRole(_ id: String) {
        idField.stringValue = id
        idField.sendAction(idField.action, to: idField.target)
    }

    func tapDone() { doneTapped() }
    var dialogButtonsForTesting: [NSButton] { _ = view; return [doneTwin.visible, createTwin.visible, cancelTwin.visible] }
    var headingFontsForTesting: [NSFont] { _ = view; return [titleLabel.font, draftTitle.font].compactMap { $0 } }

    /// Under a Roast theme the headings take the heading face and the sheet's own buttons the Roast look.
    private func refreshRoast() {
        let isRoast = IconCatalog.isRoast(for: view)
        for twin in [doneTwin, createTwin, cancelTwin] { twin?.apply(isRoast: isRoast) }
        for label in [titleLabel, draftTitle] { label.font = isRoast ? UI.Font.heading(20) : RV.sans(UI.Font.title, .semibold) }
    }

    // MARK: Building

    private func makeControls() {
        name = form.field("name") { [weak self] value in
            let name = value.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { self?.name.revert(); return }
            self?.edit { $0.name = name }
        }
        access = form.popup("access") { [weak self] popup in
            let access: RoleAccess = popup.indexOfSelectedItem == 1 ? .write : .readOnly
            self?.edit { $0.access = access }
        }
        access.addItems(withTitles: ["read-only", "write"])
        // Another profile: its own models, so the model goes.
        profile = form.popup("profile") { [weak self] popup in
            let id = popup.selectedItem?.representedObject as? String
            self?.edit { r in
                guard r.profile != id else { return }
                r.profile = id
                r.model = nil
            }
        }
        model = form.combo("model", placeholder: "Profile default") { [weak self] value in
            let model = value.trimmingCharacters(in: .whitespaces)
            self?.edit { $0.model = model.isEmpty ? nil : model }
        }
        instructions = form.promptEditor("instructions") { [weak self] text in self?.edit { $0.instructions = text } }
        instructions.textView.font = RV.sans(UI.Font.base)

        for (button, action) in [(customizeButton, #selector(customizeTapped)), (revertButton, #selector(removeTapped)),
                                 (deleteButton, #selector(removeTapped)), (newButton, #selector(newTapped))] {
            button.target = self
            button.action = action
        }
        idField.font = WF.mono(12.5)
        idField.placeholderString = "role-id"
        idField.target = self
        idField.action = #selector(createTapped)
        idField.translatesAutoresizingMaskIntoConstraints = false
        idError.isHidden = true
        saveError.isHidden = true
        note.isHidden = true
    }

    @objc private func customizeTapped() { customize() }
    @objc private func removeTapped() { remove() }
    @objc private func newTapped() { startNewRole() }
    @objc private func createTapped() { createRole() }
    @objc private func cancelTapped() { cancelNewRole() }
    @objc private func doneTapped() { done() }

    private func layout(in root: NSView) {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("role"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.rowSizeStyle = .custom
        table.rowHeight = 40
        table.intercellSpacing = NSSize(width: 0, height: 1)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.focusRingType = .none
        table.dataSource = self
        table.delegate = self
        let scroll = FlatScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let list = NSStackView(views: [scroll, newButton])
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 8
        scroll.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true

        let spacer = NSView()
        let header = inspectorRow([titleLabel, scopeTag, spacer], flexible: [spacer])
        let actionSpacer = NSView()
        let actions = inspectorRow([customizeButton, revertButton, deleteButton, actionSpacer], flexible: [actionSpacer])
        let agent = inspectorRow([profile, model.field], flexible: [model.field])
        let fields = inspectorColumn([
            inspectorColumn([header, idLabel], spacing: 2),
            labeled("Name", name.field),
            labeled("Access", access, fill: false),
            labeled("Agent", inspectorColumn([agent, note], spacing: 4)),
            labeled("Instructions", instructions.view),
            actions,
            saveError,
        ], spacing: 12)
        detail.setViews([fields], in: .top)
        detail.orientation = .vertical
        fields.widthAnchor.constraint(equalTo: detail.widthAnchor).isActive = true

        cancelTwin = RoastButtonTwin(native: WorkflowButton(title: "Cancel", style: .secondary, size: .small, target: nil, action: nil),
                                     kind: .text(quiet: false), title: "Cancel", target: self, action: #selector(cancelTapped))
        createTwin = RoastButtonTwin(native: WorkflowButton(title: "Create", style: .primary, size: .small, target: nil, action: nil),
                                     kind: .primary(shortcut: nil), title: "Create", target: self, action: #selector(createTapped))
        doneTwin = RoastButtonTwin(native: doneButton, kind: .primary(shortcut: nil), title: "Done",
                                   target: self, action: #selector(doneTapped))
        let draftSpacer = NSView()
        let draftFields = inspectorColumn([
            draftTitle,
            labeled("ID", idField),
            idError,
            inspectorRow(createTwin.views + cancelTwin.views + [draftSpacer], flexible: [draftSpacer]),
        ], spacing: 12)
        draft.setViews([draftFields], in: .top)
        draft.orientation = .vertical
        draftFields.widthAnchor.constraint(equalTo: draft.widthAnchor).isActive = true

        let bottomSpacer = NSView()
        let bottom = inspectorRow([bottomSpacer] + doneTwin.views, flexible: [bottomSpacer])
        for v in [list, detail, draft, bottom] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        NSLayoutConstraint.activate([
            list.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            list.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            list.widthAnchor.constraint(equalToConstant: 240),
            list.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -12),
            detail.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            detail.leadingAnchor.constraint(equalTo: list.trailingAnchor, constant: 20),
            detail.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            detail.bottomAnchor.constraint(lessThanOrEqualTo: bottom.topAnchor, constant: -12),
            draft.topAnchor.constraint(equalTo: detail.topAnchor),
            draft.leadingAnchor.constraint(equalTo: detail.leadingAnchor),
            draft.trailingAnchor.constraint(equalTo: detail.trailingAnchor),
            bottom.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            bottom.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            bottom.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
        ])
    }
}

/// A role row: its name over its id, and its scope.
@MainActor private final class RoleCell: NSTableCellView {
    private let name = lineLabel(font: RV.sans(UI.Font.body, .medium), color: RV.text)
    private let id = lineLabel(font: RV.mono(10.5), color: RV.dim)
    private let scope = TagView("", color: RV.secondary, filled: false, font: RV.mono(10))

    init() {
        super.init(frame: .zero)
        let text = NSStackView(views: [name, id])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        text.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [text, scope])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        textField = name
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ role: WorkflowRole, scope s: WorkflowScope) {
        name.stringValue = role.name
        id.stringValue = role.id
        scope.text = WorkflowStyle.scopeTitle(s)
    }
}
