import AppKit
import IDEmCodeReview
import IDEmCore

/// What the inspector shows about agents: the installed profiles, the models a profile advertises, and the agent a role
/// runs with in this project (its role setting, the role file, the default profile), nil when that cannot be told.
public struct InspectorAgents {
    public var profiles: () -> [AgentProfile]
    public var advertisedModels: (String) -> [String]
    public var roleAgent: (String) -> ResolvedAgent?

    public init(profiles: @escaping () -> [AgentProfile] = { [] },
                advertisedModels: @escaping (String) -> [String] = { _ in [] },
                roleAgent: @escaping (String) -> ResolvedAgent? = { _ in nil }) {
        self.profiles = profiles
        self.advertisedModels = advertisedModels
        self.roleAgent = roleAgent
    }
}

// MARK: - Single-line fields

/// Commits a single-line field (or combo box) when its editing ends (Return, Tab, the focus going elsewhere), never per
/// keystroke. Esc puts back the value shown and hands the focus back. While the user types something other than the
/// value shown, a refresh leaves the field alone; so does it while the field keeps text that was refused
/// (`keepsTypedText`, an invalid id) until Esc or another node.
@MainActor final class FieldCommit: NSObject, NSComboBoxDelegate {
    let field: NSTextField
    var onCommit: ((String) -> Void)?
    var onEscape: (() -> Void)?
    /// Esc put the value back (an owner clears its message).
    var onRevert: (() -> Void)?
    /// The value last shown from the recipe.
    private(set) var shown = ""
    var keepsTypedText = false

    init(_ field: NSTextField) {
        self.field = field
        super.init()
        field.delegate = self
    }

    var isEditing: Bool { field.currentEditor() != nil }
    /// What the field holds now, typed text included.
    var text: String { field.currentEditor()?.string ?? field.stringValue }

    /// Shows `value`, unless the user is typing something else or the field keeps refused text: then the typed text
    /// stays and `value` only becomes what Esc puts back. `force` (another node) shows it anyway. A value that is what
    /// the field holds (its own edit, committed) is taken.
    func show(_ value: String, force: Bool) {
        let typing = keepsTypedText || (isEditing && text != shown)
        if !force && typing && text != value {
            shown = value
            return
        }
        keepsTypedText = false
        shown = value
        setText(value)
    }

    /// Hands the text typed (the field may still be editing) to `onCommit` when it differs from the value shown.
    func commit() {
        let value = text
        guard value != shown else { keepsTypedText = false; return }
        onCommit?(value)
    }

    func revert() {
        keepsTypedText = false
        setText(shown)
        onRevert?()
    }

    private func setText(_ value: String) {
        if let editor = field.currentEditor() {
            if editor.string != value { editor.string = value }
        }
        if field.stringValue != value { field.stringValue = value }
    }

    func controlTextDidEndEditing(_ obj: Notification) { commit() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        revert()
        onEscape?()
        return true
    }

    /// A model picked from the list: the combo's text changes after this notification.
    func comboBoxSelectionDidChange(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let combo = self.field as? NSComboBox, let value = combo.objectValueOfSelectedItem as? String else { return }
            combo.stringValue = value
            self.commit()
        }
    }
}

// MARK: - Prompt

/// The prompt: multi-line and monospaced. It commits once the user stops typing for `pause` (so each burst of typing
/// is one edit, one undo step) and when it loses the focus. The text view keeps no undo of its own: Undo first commits
/// a burst still pending, then undoes edits of the recipe.
@MainActor final class PromptEditor: NSObject, NSTextViewDelegate {
    static let pause: TimeInterval = 0.5

    let textView = PromptTextView()
    let view = FlatScrollView()
    var onCommit: ((String) -> Void)?
    var onEscape: (() -> Void)?
    private(set) var shown = ""
    private var pending: DispatchWorkItem?

    override init() {
        super.init()
        textView.isRichText = false
        textView.allowsUndo = false
        textView.font = RV.mono(UI.Font.body)
        textView.textColor = RV.text
        textView.drawsBackground = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.textContainerInset = NSSize(width: 4, height: 6)
        textView.isVerticallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.delegate = self
        textView.beforeUndo = { [weak self] in self?.commit() }
        textView.onResign = { [weak self] in self?.commit() }
        textView.hasPendingEdit = { [weak self] in self?.isDirty ?? false }
        view.documentView = textView
        view.hasVerticalScroller = true
        view.autohidesScrollers = true
        view.translatesAutoresizingMaskIntoConstraints = false
        view.heightAnchor.constraint(equalToConstant: 170).isActive = true
    }

    /// Typed text not committed yet.
    var isDirty: Bool { textView.string != shown }

    /// Shows `value` unless a burst of typing with other text is pending (`force`: another node); the burst then commits
    /// over `value`.
    func show(_ value: String, force: Bool) {
        if !force && isDirty && textView.string != value {
            shown = value
            return
        }
        pending?.cancel()
        pending = nil
        shown = value
        if textView.string != value { textView.string = value }
    }

    func commit() {
        pending?.cancel()
        pending = nil
        guard isDirty else { return }
        onCommit?(textView.string)
    }

    /// Replaces the selection with `text` as typing it does, puts the caret after it, and commits.
    func insert(_ text: String) {
        let range = textView.selectedRange()
        guard textView.isEditable, textView.shouldChangeText(in: range, replacementString: text) else { return }
        textView.textStorage?.replaceCharacters(in: range, with: text)
        textView.didChangeText()
        textView.setSelectedRange(NSRange(location: range.location + (text as NSString).length, length: 0))
        commit()
    }

    func textDidChange(_ notification: Notification) {
        pending?.cancel()
        let item = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.commit() } }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.pause, execute: item)
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        commit()
        onEscape?()
        return true
    }
}

/// The prompt's text view: a pending burst is committed when the focus leaves it (`onResign`; a text view that is not
/// the first responder also "ends editing" after every change made to it, so that notification is no focus change)
/// and before Undo / Redo (keys or menu) reach the undo manager: Undo mid-burst takes the burst back.
final class PromptTextView: NSTextView {
    var beforeUndo: (() -> Void)?
    var onResign: (() -> Void)?
    /// Typing not committed yet.
    var hasPendingEdit: () -> Bool = { false }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { onResign?() }
        return resigned
    }

    /// The window's: the one the recipe's edits are registered with (a text view without undo of its own has none).
    private var recipeUndo: UndoManager? { window?.undoManager }

    @objc func undo(_ sender: Any?) {
        beforeUndo?()
        recipeUndo?.undo()
    }

    @objc func redo(_ sender: Any?) {
        beforeUndo?()
        recipeUndo?.redo()
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        validate(item.action) ?? super.validateUserInterfaceItem(item)
    }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        validate(item.action) ?? super.validateMenuItem(item)
    }

    /// Undo while typing is pending, or with something to undo; Redo with something to redo and nothing pending (a
    /// commit would clear it).
    private func validate(_ action: Selector?) -> Bool? {
        switch action {
        case #selector(undo(_:)): return hasPendingEdit() || recipeUndo?.canUndo == true
        case #selector(redo(_:)): return !hasPendingEdit() && recipeUndo?.canRedo == true
        default: return nil
        }
    }
}

// MARK: - Actions

/// Runs a closure as a control's action.
@MainActor final class ControlAction: NSObject {
    private let body: (NSControl) -> Void
    init(_ body: @escaping (NSControl) -> Void) { self.body = body }
    @objc func fire(_ sender: NSControl) { body(sender) }
}

// MARK: - Layout helpers

@MainActor func inspectorCaption(_ text: String) -> NSTextField {
    lineLabel(text.uppercased(), font: RV.sans(UI.Font.caption, .semibold), color: RV.secondary)
}

/// A caption above a control that fills the width.
@MainActor func labeled(_ caption: String, _ control: NSView, fill: Bool = true) -> NSStackView {
    let stack = NSStackView(views: [inspectorCaption(caption), control])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 4
    stack.translatesAutoresizingMaskIntoConstraints = false
    if fill { control.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
    return stack
}

/// Controls side by side; the views in `flexible` take the room left.
@MainActor func inspectorRow(_ views: [NSView], flexible: [NSView] = []) -> NSStackView {
    let row = NSStackView(views: views)
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 6
    row.translatesAutoresizingMaskIntoConstraints = false
    for v in views where !flexible.contains(where: { $0 === v }) {
        v.setContentHuggingPriority(.init(260), for: .horizontal)
    }
    for v in flexible { v.setContentHuggingPriority(.init(1), for: .horizontal) }
    return row
}

/// A vertical list that fills its own width.
@MainActor func inspectorColumn(_ views: [NSView], spacing: CGFloat = 6) -> NSStackView {
    let column = NSStackView(views: views)
    column.orientation = .vertical
    column.alignment = .leading
    column.spacing = spacing
    column.translatesAutoresizingMaskIntoConstraints = false
    for v in views { v.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true }
    return column
}
