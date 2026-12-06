import AppKit
import IDEmAgents
import IDEmCodeReview
import IDEmCore

/// A strip at the top of a detail view: content on the left, controls on the right.
@MainActor func detailBar(_ left: [NSView], _ right: [NSView]) -> NSStackView {
    let spacer = NSView()
    spacer.setContentHuggingPriority(.init(1), for: .horizontal)
    let bar = NSStackView(views: left + [spacer] + right)
    bar.orientation = .horizontal
    bar.alignment = .centerY
    bar.spacing = 8
    bar.edgeInsets = NSEdgeInsets(top: 6, left: 16, bottom: 6, right: 12)
    bar.translatesAutoresizingMaskIntoConstraints = false
    return bar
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

// MARK: - Other nodes

/// Until their own detail views exist: a container's or gate's state and error.
@MainActor final class NodeStateView: NSView {
    let key: String
    private let captionLabel = lineLabel(font: RV.mono(11), color: RV.secondary)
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
