import AppKit
import IDEmCore

/// Where Ask Agent sends: a new session, or one of the sessions in the panel's tabs.
public enum AskTarget: Equatable, Hashable {
    case newSession
    case session(UUID)
}

/// ⌃⌘K / Ask Agent… / Fix with Agent…: an instruction, a target and the code as a chip, anchored at the selection.
/// Return sends; ⌥Return only adds the code to the target's composer.
@MainActor
public final class AskAgentPopover: NSViewController, NSTextFieldDelegate {
    public var onSend: ((AskTarget, String, Attachment) -> Void)?
    public var onAddOnly: ((AskTarget, Attachment) -> Void)?

    private let attachment: Attachment
    private let targets: [AskTarget]
    private let titles: [UUID: String]
    private let prefill: String
    private let field = NSTextField()
    private let targetPopUp = FieldPopUpButton()
    private let chip = ContextChipsView()

    static let newSessionTitle = "New session"

    /// The tabs' sessions as targets after "New session"; the default is the selected session unless it is busy
    /// working (a message would only queue), else a new session.
    public static func targets(tabs: [AgentSessionRecord], selected: UUID?) -> (options: [AskTarget], default: AskTarget) {
        let options = [AskTarget.newSession] + tabs.map { .session($0.id) }
        guard let selected, let r = tabs.first(where: { $0.id == selected }), r.status != .working, r.status != .starting else {
            return (options, .newSession)
        }
        return (options, .session(r.id))
    }

    public init(attachment: Attachment, targets: [AskTarget], default chosen: AskTarget, titles: [UUID: String], prefill: String) {
        self.attachment = attachment
        self.targets = targets.isEmpty ? [.newSession] : targets
        self.titles = titles
        self.prefill = prefill
        super.init(nibName: nil, bundle: nil)
        for t in self.targets { targetPopUp.addItem(withTitle: title(t)) }
        if let i = self.targets.firstIndex(of: chosen) { targetPopUp.selectItem(at: i) }
    }
    required init?(coder: NSCoder) { fatalError() }

    private func title(_ t: AskTarget) -> String {
        switch t {
        case .newSession: return Self.newSessionTitle
        case .session(let id): return titles[id] ?? "Session"
        }
    }

    public override func loadView() {
        let root = ThemedView()
        root.fill = { $0.panel }
        field.placeholderString = "What should the agent do?"
        field.stringValue = prefill
        field.font = UI.Font.ui(UI.Font.base)
        field.delegate = self
        field.setAccessibilityLabel("Instruction")
        targetPopUp.setAccessibilityLabel("Send to")
        chip.show([attachment.chipName])
        let to = NSTextField(labelWithString: "To")
        to.font = UI.Font.ui(12, .medium)
        to.textColor = .secondaryLabelColor
        let targetRow = NSStackView(views: [to, targetPopUp])
        targetRow.spacing = 8
        let hint = NSTextField(labelWithString: "↩ Send   ⌥↩ Add to the composer")
        hint.font = UI.Font.ui(UI.Font.caption)
        hint.textColor = .tertiaryLabelColor
        let stack = NSStackView(views: [chip, field, targetRow, hint])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            field.widthAnchor.constraint(equalTo: stack.widthAnchor),
            targetRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            root.widthAnchor.constraint(equalToConstant: 360),
        ])
        view = root
    }

    public override func viewDidAppear() {
        super.viewDidAppear()
        focusInstruction()
    }

    /// Puts the cursor at the end of the instruction ("Fix |").
    public func focusInstruction() {
        _ = view
        view.window?.makeFirstResponder(field)
        let end = (field.stringValue as NSString).length
        field.currentEditor()?.selectedRange = NSRange(location: end, length: 0)
    }

    private var selectedTarget: AskTarget {
        let i = targetPopUp.indexOfSelectedItem
        return targets.indices.contains(i) ? targets[i] : .newSession
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): send(); return true
        case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)): addOnly(); return true   // ⌥↩
        case #selector(NSResponder.cancelOperation(_:)): dismiss(nil); return true
        default: return false
        }
    }

    private func send() {
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        onSend?(selectedTarget, text, attachment)
    }

    private func addOnly() { onAddOnly?(selectedTarget, attachment) }

    // MARK: Test hooks

    var instructionText: String {
        get { field.stringValue }
        set { field.stringValue = newValue }
    }
    var instructionSelectionForTesting: NSRange? { field.currentEditor()?.selectedRange }
    var chipTitleForTesting: String? { chip.chipTitles.first }
    var targetTitlesForTesting: [String] { targetPopUp.itemTitles }
    func chooseTargetForTesting(_ t: AskTarget) { if let i = targets.firstIndex(of: t) { targetPopUp.selectItem(at: i) } }
    func pressReturnForTesting() { _ = control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))) }
    func pressOptionReturnForTesting() {
        _ = control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)))
    }
}
