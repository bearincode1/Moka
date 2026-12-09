import AppKit
import MokaCodeReview
import MokaCore

/// What a section shows: the node (nil = the recipe itself) within its recipe, and the choices around it.
struct InspectorContext {
    var node: WorkflowNode?
    var recipe: WorkflowRecipe
    var roles: [WorkflowRole]
    var references: [TemplateRef]
    var profiles: [AgentProfile]
    var agents: InspectorAgents
}

/// One group of fields of the inspector (a node type's, or the recipe's).
@MainActor protocol InspectorSection: AnyObject {
    /// Top to bottom.
    var rows: [NSView] { get }
    /// Shows the context's node; `force` when it is another node than the one shown before (fields being typed in are
    /// overwritten then).
    func update(_ ctx: InspectorContext, force: Bool)
}

/// The inspector's controls by name, the factories that wire them (commit, Esc), and the edits they make to the node
/// shown. Every control is registered under a name the tests use (`id`, `role`, `artifact.0.path`, …).
@MainActor final class InspectorForm {
    private(set) var controls: [String: NSView] = [:]
    private(set) var fields: [String: FieldCommit] = [:]
    private(set) var errors: [String: WrapLabel] = [:]
    private var actions: [String: ControlAction] = [:]
    /// Controls the node's state turns off (the model without a profile), whatever `isEditable` says.
    private var unavailable: Set<String> = []
    var prompt: PromptEditor?

    var node: WorkflowNode?
    var recipe = WorkflowRecipe(version: 1, name: "", description: nil, inputs: [:], steps: [])
    var isEditable = true
    var onChange: (WorkflowNode) -> Void = { _ in }
    var onRecipeChange: (WorkflowRecipe) -> Void = { _ in }
    var onEscape: () -> Void = {}
    /// "Edit roles…" in a role picker.
    var onEditRoles: () -> Void = {}

    /// Forgets every control (the form is built again for another kind of node).
    func reset() {
        controls = [:]; fields = [:]; errors = [:]; actions = [:]; unavailable = []
        prompt = nil
    }

    /// Forgets the controls whose names start with `prefix` (rows that went away).
    func remove(prefix: String) {
        for name in controls.keys where name.hasPrefix(prefix) {
            controls[name] = nil; fields[name] = nil; actions[name] = nil; unavailable.remove(name)
        }
    }

    // MARK: Edits

    /// Edits the node shown; nothing happens when the edit changes nothing.
    func change(_ body: (inout WorkflowNode) -> Void) {
        guard var next = node else { return }
        body(&next)
        if next != node { onChange(next) }
    }

    func changeRecipe(_ body: (inout WorkflowRecipe) -> Void) {
        var next = recipe
        body(&next)
        if next != recipe { onRecipeChange(next) }
    }

    func step(_ body: @escaping (inout StepNode) -> Void) {
        change { if case .step(var n) = $0 { body(&n); $0 = .step(n) } }
    }
    func review(_ body: @escaping (inout ReviewNode) -> Void) {
        change { if case .review(var n) = $0 { body(&n); $0 = .review(n) } }
    }
    func command(_ body: @escaping (inout CommandNode) -> Void) {
        change { if case .command(var n) = $0 { body(&n); $0 = .command(n) } }
    }
    func approval(_ body: @escaping (inout ApprovalNode) -> Void) {
        change { if case .approval(var n) = $0 { body(&n); $0 = .approval(n) } }
    }
    func loop(_ body: @escaping (inout RepeatNode) -> Void) {
        change { if case .loop(var n) = $0 { body(&n); $0 = .loop(n) } }
    }
    func parallel(_ body: @escaping (inout ParallelNode) -> Void) {
        change { if case .parallel(var n) = $0 { body(&n); $0 = .parallel(n) } }
    }

    // MARK: Factories

    @discardableResult
    func field(_ name: String, mono: Bool = false, placeholder: String? = nil,
               commit: @escaping (String) -> Void) -> FieldCommit {
        let field = WorkflowField()
        configure(field, mono: mono, placeholder: placeholder)
        return register(name, field, commit: commit)
    }

    @discardableResult
    func combo(_ name: String, placeholder: String? = nil, commit: @escaping (String) -> Void) -> FieldCommit {
        let combo = WorkflowComboBox()
        combo.completes = true
        configure(combo, mono: false, placeholder: placeholder)
        return register(name, combo, commit: commit)
    }

    func popup(_ name: String, pullsDown: Bool = false, action: @escaping (FlatPopUpButton) -> Void) -> FlatPopUpButton {
        let popup = FlatPopUpButton(pullsDown: pullsDown)
        popup.size = .regular
        popup.boxed = true
        popup.boxedHeight = WF.fieldHeight
        popup.maxTitleWidth = 240
        wire(name, popup) { action($0 as! FlatPopUpButton) }
        return popup
    }

    func toggle(_ name: String, title: String, action: @escaping (Bool) -> Void) -> WorkflowSwitch {
        let toggle = WorkflowSwitch(title: title, target: nil, action: nil)
        wire(name, toggle) { action(($0 as! NSButton).state == .on) }
        return toggle
    }

    func button(_ name: String, title: String, action: @escaping () -> Void) -> WorkflowButton {
        let button = WorkflowButton(title: title, style: .secondary, size: .small, target: nil, action: nil)
        wire(name, button) { _ in action() }
        return button
    }

    func stepper(_ name: String, range: ClosedRange<Int>, action: @escaping (Int) -> Void) -> NSStepper {
        let stepper = NSStepper()
        stepper.minValue = Double(range.lowerBound)
        stepper.maxValue = Double(range.upperBound)
        stepper.increment = 1
        stepper.valueWraps = false
        stepper.translatesAutoresizingMaskIntoConstraints = false
        wire(name, stepper) { action(($0 as! NSStepper).integerValue) }
        return stepper
    }

    func promptEditor(_ name: String, commit: @escaping (String) -> Void) -> PromptEditor {
        let editor = PromptEditor()
        editor.onCommit = commit
        editor.onEscape = { [weak self] in self?.onEscape() }
        prompt = editor
        controls[name] = editor.textView
        return editor
    }

    /// A red message under a field, hidden while empty.
    func errorLabel(_ key: String) -> WrapLabel {
        let label = WrapLabel("", font: WF.text(12.5), color: RV.red)
        label.isHidden = true
        errors[key] = label
        return label
    }

    func setError(_ key: String, _ message: String?) {
        errors[key]?.stringValue = message ?? ""
        errors[key]?.isHidden = message == nil
    }

    func setAvailable(_ name: String, _ available: Bool) {
        if available { unavailable.remove(name) } else { unavailable.insert(name) }
        applyEditable()
    }

    /// Turns every control on or off as `isEditable` (and the node's state) says.
    func applyEditable() {
        for (name, view) in controls {
            let on = isEditable && !unavailable.contains(name)
            if let text = view as? NSTextView {
                text.isEditable = on
            } else if let control = view as? NSControl, control.isEnabled != on {
                control.isEnabled = on
            }
        }
    }

    // MARK: Plumbing

    private func configure(_ field: NSTextField, mono: Bool, placeholder: String?) {
        field.font = mono ? WF.mono(12.5) : WF.text(13)
                field.placeholderString = placeholder
        field.cell?.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.translatesAutoresizingMaskIntoConstraints = false
        field.setContentCompressionResistancePriority(.init(200), for: .horizontal)
    }

    private func register(_ name: String, _ field: NSTextField, commit: @escaping (String) -> Void) -> FieldCommit {
        let committer = FieldCommit(field)
        committer.onCommit = commit
        committer.onEscape = { [weak self] in self?.onEscape() }
        fields[name] = committer
        controls[name] = field
        return committer
    }

    private func wire(_ name: String, _ control: NSControl, _ body: @escaping (NSControl) -> Void) {
        let action = ControlAction(body)
        control.target = action
        control.action = #selector(ControlAction.fire(_:))
        actions[name] = action
        controls[name] = control
    }
}
