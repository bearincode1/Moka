import AppKit
import MokaAgents
import MokaCodeReview
import MokaCore

/// A strip at the top of a detail view: content on the left, controls on the right.
@MainActor func detailBar(_ left: [NSView], _ right: [NSView]) -> NSStackView {
    let spacer = NSView()
    spacer.setContentHuggingPriority(.init(1), for: .horizontal)
    let bar = NSStackView(views: left + [spacer] + right)
    bar.orientation = .horizontal
    bar.alignment = .centerY
    bar.spacing = 8
    bar.edgeInsets = NSEdgeInsets(top: 12, left: 18, bottom: 8, right: 12)
    bar.translatesAutoresizingMaskIntoConstraints = false
    return bar
}

/// The title of a detail card: the node and its pass ("design-review · pass 2").
@MainActor func detailTitle() -> NSTextField {
    lineLabel(font: WF.text(15, .semibold), color: RV.text)
}

@MainActor func pin(_ v: NSView, to host: NSView) {
    v.translatesAutoresizingMaskIntoConstraints = false
    host.addSubview(v)
    NSLayoutConstraint.activate([
        v.topAnchor.constraint(equalTo: host.topAnchor), v.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        v.leadingAnchor.constraint(equalTo: host.leadingAnchor), v.trailingAnchor.constraint(equalTo: host.trailingAnchor),
    ])
}

/// What a needs-you pane says while its controls wait for the run's walker (a node in a parallel branch waits for its
/// siblings to settle).
let waitingForBranchesNote = "Waiting for the other branches to finish."

/// "design-review · pass 2": the node's title and the pass of its innermost repeat.
@MainActor func executionCaption(_ title: String, key: String) -> String {
    WorkflowStyle.passes(in: key).last.map { "\(title) · pass \($0.pass)" } ?? title
}

// MARK: - Placeholder

/// The note a detail pane shows in place of content that is not there ("No output yet."). While the node is at work
/// (`working`), the moka pot heats beside the text; any other note is plain text from the leading edge.
@MainActor final class DetailPlaceholder: NSView {
    static let potSide: CGFloat = 40
    let pot = MokaLoadingView()
    let label: WrapLabel
    private let row = NSStackView()

    var stringValue: String {
        get { label.stringValue }
        set { label.stringValue = newValue }
    }

    var working = false {
        didSet {
            guard working != oldValue else { return }
            pot.isHidden = !working   // hidden, the stack gives its place to the text
            if working { pot.startAnimation(nil) } else { pot.stopAnimation(nil) }
        }
    }

    init(font: NSFont) {
        label = WrapLabel("", font: font, color: RV.secondary)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        pot.translatesAutoresizingMaskIntoConstraints = false
        pot.isHidden = true
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        row.addArrangedSubview(pot)
        row.addArrangedSubview(label)
        pin(row, to: self)
        NSLayoutConstraint.activate([
            pot.widthAnchor.constraint(equalToConstant: Self.potSide), pot.heightAnchor.constraint(equalToConstant: Self.potSide),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}

// MARK: - Other nodes

/// Until their own detail views exist: a container's or gate's state and error.
@MainActor final class NodeStateView: NSView {
    let key: String
    private let captionLabel = detailTitle()
    private let stateLabel = WrapLabel("", font: RV.sans(UI.Font.base), color: RV.text)

    init(key: String, title: String) {
        self.key = key
        super.init(frame: .zero)
        captionLabel.stringValue = executionCaption(title, key: key)
        let column = NSStackView(views: [detailBar([captionLabel], []), stateLabel])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 4
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: topAnchor), column.leadingAnchor.constraint(equalTo: leadingAnchor),
            column.trailingAnchor.constraint(equalTo: trailingAnchor),
            stateLabel.leadingAnchor.constraint(equalTo: column.leadingAnchor, constant: 16),
            stateLabel.trailingAnchor.constraint(equalTo: column.trailingAnchor, constant: -16),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(execution: NodeExecution?) {
        let state = execution?.state ?? .pending
        stateLabel.stringValue = ["\(WorkflowStyle.glyph(for: state)) \(state.rawValue)", execution?.error]
            .compactMap { $0 }.joined(separator: " · ")
        stateLabel.textColor = WorkflowStyle.color(for: state)
    }
}
