import AppKit
import MokaCore

/// Above the changes while files have conflicts or Git waits in the middle of a merge or a rebase: what is left to do,
/// and the ways out.
@MainActor final class OperationNotice: ThemedView {
    /// The panel is narrow: the ways out go under the text.
    var height: CGFloat { abort.isHidden ? 34 : 70 }
    var onAbort: (() -> Void)?
    var onContinue: (() -> Void)?
    private let label = ThemedLabel("", size: 12, role: .primary)
    let abort: RoastButton, proceed: RoastButton
    var message: String { label.stringValue }

    init() {
        abort = RoastButton.folio("Abort…", .secondary, compact: true, target: nil, action: nil)
        proceed = RoastButton.folio("Continue", .primary, compact: true, target: nil, action: nil)
        super.init(frame: .zero)
        fill = { $0.tangerine.withAlphaComponent(0.14) }
        bottomBorder = true
        clipsToBounds = true
        abort.target = self; abort.action = #selector(abortClicked)
        proceed.target = self; proceed.action = #selector(continueClicked)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.init(200), for: .horizontal)
        let buttons = NSStackView(views: [abort, proceed])
        buttons.spacing = UI.Space.s
        for v in [label, buttons] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12), label.centerYAnchor.constraint(equalTo: topAnchor, constant: 17),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            buttons.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10), buttons.centerYAnchor.constraint(equalTo: topAnchor, constant: 48),
            buttons.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Nil when there is nothing to say.
    static func text(_ operation: GitOperation?, conflicts: Int) -> String? {
        let left = conflicts == 0 ? "no conflicts left" : "\(conflicts) file\(conflicts == 1 ? " has" : "s have") conflicts"
        guard let operation else { return conflicts == 0 ? nil : left + ": resolve them before you commit" }
        let doing: String
        switch operation.kind {
        case .merge: doing = "Merging"
        case .rebase: doing = "Rebasing"
        case .cherryPick: doing = "Cherry-picking"
        case .revert: doing = "Reverting"
        }
        let step = operation.step.flatMap { at in operation.steps.flatMap { $0 > 1 ? " (\(at) of \($0))" : nil } } ?? ""
        return "\(doing) \(operation.name)\(step): \(left)"
    }

    /// Whether there is something to show.
    func show(_ operation: GitOperation?, conflicts: Int) -> Bool {
        guard let text = Self.text(operation, conflicts: conflicts) else { return false }
        label.stringValue = text
        label.toolTip = text
        setAccessibilityLabel(text)
        abort.isHidden = operation == nil; proceed.isHidden = operation == nil
        proceed.isEnabled = conflicts == 0
        if let operation {
            abort.title = "Abort…"
            proceed.title = "Continue \(operation.kind.title)"
            proceed.toolTip = conflicts == 0 ? nil : "Resolve every conflict first"
        }
        return true
    }

    @objc private func abortClicked() { onAbort?() }
    @objc private func continueClicked() { onContinue?() }
}
