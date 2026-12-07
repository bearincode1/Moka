import AppKit
import MokaCodeReview
import MokaCore

/// The fields of the node selected in the recipe editor, or of the recipe itself when none is: the node's issues at the
/// top, then its id and title, then its type's fields (`Inspector/*`). Single-line fields commit when their editing
/// ends, the prompt after a pause in typing, popups and checkboxes at once; each commit is an edit of the editor
/// (`onChange`, `onRecipeChange`, `onRename`, `onRenameRecipe`), so validation, undo and saving apply. Esc in any field
/// puts back what it showed and hands the focus back to the outline (`onExit`). Read-only (`isEditable` false), every
/// value shows with its control off.
///
/// Showing the same node again (after an edit, an undo, a reload) refreshes the fields in place; a field the user is
/// typing something else in keeps it, and keeps the focus.
@MainActor final class NodeInspector: ThemedView {
    var onChange: ((WorkflowNode) -> Void)? { didSet { form.onChange = { [weak self] in self?.onChange?($0) } } }
    /// The recipe's description or inputs changed (its name goes through `onRenameRecipe`).
    var onRecipeChange: ((WorkflowRecipe) -> Void)? {
        didSet { form.onRecipeChange = { [weak self] in self?.onRecipeChange?($0) } }
    }
    /// The id field: (old, new) → why the rename was refused, nil when it was done.
    var onRename: ((String, String) -> String?)?
    /// The recipe's name: the new name → why it was refused, nil when the recipe is being renamed.
    var onRenameRecipe: ((String) -> String?)?
    /// Esc: back to the outline.
    var onExit: (() -> Void)?
    /// "Edit roles…" in the role picker (the node's role stays as it is).
    var onEditRoles: (() -> Void)? { didSet { form.onEditRoles = { [weak self] in self?.onEditRoles?() } } }
    var agents = InspectorAgents()
    var isEditable = true { didSet { form.isEditable = isEditable; form.applyEditable() } }

    private let form = InspectorForm()
    /// The kind of node the form is built for (`typeName`, or `recipe`).
    private var kind: String?
    private var nodeID: String?
    /// The id the node shown is being renamed to: showing it is showing the same node.
    private var renamedTo: String?
    private var sections: [InspectorSection] = []
    private let titleLabel = lineLabel(font: RV.sans(UI.Font.body, .semibold), color: RV.text)
    private let issuesStack = NSStackView()
    private let body = NSStackView()

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 280, height: 400))
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Shows `node` (nil: the recipe) with its `issues`. `references` are the template references valid at the node.
    func show(node: WorkflowNode?, recipe: WorkflowRecipe, roles: [WorkflowRole], references: [TemplateRef],
              profiles: [AgentProfile], issues: [ValidationIssue] = []) {
        let kind = node?.typeName ?? "recipe"
        let same = kind == self.kind && (node?.id == nodeID || (renamedTo != nil && node?.id == renamedTo))
        renamedTo = nil
        if kind != self.kind { rebuild(kind) }
        nodeID = node?.id
        form.node = node
        form.recipe = recipe
        titleLabel.stringValue = node.map { "\($0.typeName) · \($0.id)" } ?? "Recipe"
        issuesStack.setViews(issues.map { issue in
            let error = issue.severity == .error
            return WrapLabel("\(error ? "✗" : "▲") \(issue.message)", font: RV.sans(UI.Font.body),
                             color: error ? RV.red : RV.orange)
        }, in: .top)
        for v in issuesStack.arrangedSubviews { v.widthAnchor.constraint(equalTo: issuesStack.widthAnchor).isActive = true }
        issuesStack.isHidden = issues.isEmpty
        if !same { form.errors.keys.forEach { form.setError($0, nil) } }
        let ctx = InspectorContext(node: node, recipe: recipe, roles: roles, references: references, profiles: profiles,
                                   agents: agents)
        for section in sections { section.update(ctx, force: !same) }
        form.applyEditable()
    }

    /// Return in the outline: the first field (the id, or the recipe's name) takes the focus.
    func focusFirstField() { _ = focus(kind == "recipe" ? "name" : "id") }

    @discardableResult
    func focus(_ name: String) -> Bool {
        guard let control = form.controls[name], let window else { return false }
        return window.makeFirstResponder(control)
    }

    /// Commits what is being typed: the single-line field being edited (it keeps the focus) and a prompt burst waiting
    /// for its pause. The editor calls it before any action of its own, so nothing typed is lost or lands elsewhere.
    func endEditing() {
        for field in form.fields.values where field.isEditing { field.commit() }
        form.prompt?.commit()
    }

    /// Esc on a control that is not a text field (popups, checkboxes, buttons): their key presses come up to here.
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onExit?() } else { super.keyDown(with: event) }
    }

    override func cancelOperation(_ sender: Any?) { onExit?() }

    // MARK: Building

    private func rebuild(_ kind: String) {
        self.kind = kind
        form.reset()
        form.isEditable = isEditable
        form.onEscape = { [weak self] in self?.onExit?() }
        var sections: [InspectorSection] = []
        if kind != "recipe" { sections.append(NodeHeaderSection(form, rename: { [weak self] in self?.rename($0, $1) })) }
        switch kind {
        case "recipe": sections.append(RecipeSection(form, rename: { [weak self] in self?.onRenameRecipe?($0) }))
        case "step": sections.append(StepSection(form))
        case "review": sections.append(ReviewSection(form))
        case "command": sections.append(CommandSection(form))
        case "approval": sections.append(ApprovalSection(form))
        case "repeat": sections.append(RepeatSection(form))
        case "parallel": sections.append(ParallelSection(form))
        default: break
        }
        self.sections = sections
        let rows = sections.flatMap(\.rows)
        body.setViews(rows, in: .top)
        for row in rows { row.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -24).isActive = true }
    }

    /// Renames the node shown; nil when done.
    private func rename(_ old: String, _ new: String) -> String? {
        renamedTo = new
        let refusal = onRename?(old, new)
        if refusal != nil { renamedTo = nil }
        return refusal
    }

    private func build() {
        fill = { $0.editor }
        issuesStack.orientation = .vertical
        issuesStack.alignment = .leading
        issuesStack.spacing = 4
        issuesStack.isHidden = true
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = 12
        body.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 16, right: 12)
        let top = NSStackView(views: [titleLabel, issuesStack])
        top.orientation = .vertical
        top.alignment = .leading
        top.spacing = 6
        top.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 0, right: 12)
        let column = NSStackView(views: [top, body])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 12
        let document = FlippedView()
        let scroll = NSScrollView()
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        for v in [column, top, body, issuesStack, document, scroll] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false }
        document.addSubview(column)
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            column.topAnchor.constraint(equalTo: document.topAnchor), column.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            column.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            top.widthAnchor.constraint(equalTo: column.widthAnchor), body.widthAnchor.constraint(equalTo: column.widthAnchor),
            issuesStack.widthAnchor.constraint(equalTo: top.widthAnchor, constant: -24),
        ])
    }

    // MARK: Test hooks

    var titleText: String { titleLabel.stringValue }
    var issueTexts: [String] { issuesStack.arrangedSubviews.compactMap { ($0 as? NSTextField)?.stringValue } }
    /// The inline messages shown, one per line.
    var errorText: String {
        form.errors.keys.sorted().compactMap { key in form.errors[key].flatMap { $0.isHidden ? nil : $0.stringValue } }
            .joined(separator: "\n")
    }
    var controlNames: [String] { form.controls.keys.sorted() }
    var enabledControlNames: [String] {
        controlNames.filter { isEnabled($0) }
    }

    /// A field's text (the prompt's included).
    func text(_ name: String) -> String? {
        if let field = form.fields[name] { return field.text }
        return (form.controls[name] as? NSTextView)?.string
    }

    /// Types `value` into a single-line field and presses Return.
    func enter(_ name: String, _ value: String) {
        guard let field = form.fields[name] else { return }
        field.field.stringValue = value
        field.commit()
    }

    /// Esc in a single-line field.
    func escape(_ name: String) {
        guard let field = form.fields[name] else { return }
        field.revert()
        field.onEscape?()
    }

    func isEditing(_ name: String) -> Bool { form.fields[name]?.isEditing ?? false }

    /// A key pressed while the control has the focus.
    func sendKey(_ event: NSEvent, to name: String) { form.controls[name]?.keyDown(with: event) }

    func isEnabled(_ name: String) -> Bool {
        switch form.controls[name] {
        case let text as NSTextView: return text.isEditable
        case let control as NSControl: return control.isEnabled
        default: return false
        }
    }

    func isHidden(_ name: String) -> Bool { form.controls[name]?.isHiddenOrHasHiddenAncestor ?? true }

    func titles(_ popup: String) -> [String] { (form.controls[popup] as? NSPopUpButton)?.itemTitles ?? [] }
    func selectedTitle(_ popup: String) -> String? { (form.controls[popup] as? NSPopUpButton)?.titleOfSelectedItem }

    func choose(_ popup: String, _ title: String) {
        guard let button = form.controls[popup] as? NSPopUpButton, button.isEnabled, button.item(withTitle: title) != nil else { return }
        button.selectItem(withTitle: title)
        button.sendAction(button.action, to: button.target)
    }

    func isChecked(_ name: String) -> Bool { (form.controls[name] as? NSButton)?.state == .on }

    func setChecked(_ name: String, _ on: Bool) {
        guard let button = form.controls[name] as? NSButton, button.isEnabled else { return }
        button.state = on ? .on : .off
        button.sendAction(button.action, to: button.target)
    }

    func toggleNames(prefix: String) -> [String] {
        controlNames.filter { $0.hasPrefix(prefix) && form.controls[$0] is FlatToggleButton }
    }

    func tap(_ name: String) {
        guard let button = form.controls[name] as? NSButton, button.isEnabled else { return }
        button.sendAction(button.action, to: button.target)
    }

    func setStepper(_ name: String, _ value: Int) {
        guard let stepper = form.controls["\(name).stepper"] as? NSStepper, stepper.isEnabled else { return }
        stepper.integerValue = value
        stepper.sendAction(stepper.action, to: stepper.target)
    }

    var modelChoices: [String] { (form.controls["model"] as? NSComboBox)?.objectValues.compactMap { $0 as? String } ?? [] }

    /// The Insert reference menu, without its title.
    var referenceTitles: [String] { Array(titles("references").dropFirst()) }
    func insertReference(_ title: String) { choose("references", title) }

    /// Types at the end of the prompt, as the user does: it commits after the pause.
    func typeInPrompt(_ text: String) {
        guard let view = form.prompt?.textView else { return }
        view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
        view.insertText(text, replacementRange: view.selectedRange())
    }
    func selectPrompt(_ range: NSRange) { form.prompt?.textView.setSelectedRange(range) }
    var promptView: PromptTextView? { form.prompt?.textView }
    /// The prompt loses the focus.
    func endPromptEditing() { form.prompt?.commit() }
}

/// id and title, for every node.
@MainActor final class NodeHeaderSection: InspectorSection {
    private(set) var rows: [NSView] = []
    private let form: InspectorForm
    private var id: FieldCommit!
    private var title: FieldCommit!

    init(_ form: InspectorForm, rename: @escaping (String, String) -> String?) {
        self.form = form
        let error = form.errorLabel("id")
        id = form.field("id", mono: true) { [weak self] value in
            guard let self, let old = form.node?.id else { return }
            if let refusal = rename(old, value) {
                form.setError("id", refusal)
                self.id.keepsTypedText = true
            } else {
                form.setError("id", nil)
            }
        }
        id.onRevert = { form.setError("id", nil) }
        title = form.field("title") { value in
            form.change { $0.setTitle(value.isEmpty ? nil : value) }
        }
        rows = [labeled("ID", inspectorColumn([id.field, error], spacing: 4)), labeled("Title", title.field)]
    }

    func update(_ ctx: InspectorContext, force: Bool) {
        guard let node = ctx.node else { return }
        id.show(node.id, force: force)
        title.show(node.title ?? "", force: force)
        title.field.placeholderString = node.id
    }
}

private extension WorkflowNode {
    mutating func setTitle(_ title: String?) {
        switch self {
        case .step(var n): n.title = title; self = .step(n)
        case .sequence(var n): n.title = title; self = .sequence(n)
        case .parallel(var n): n.title = title; self = .parallel(n)
        case .loop(var n): n.title = title; self = .loop(n)
        case .approval(var n): n.title = title; self = .approval(n)
        case .command(var n): n.title = title; self = .command(n)
        case .review(var n): n.title = title; self = .review(n)
        }
    }
}
