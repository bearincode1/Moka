import AppKit
import IDEmCodeReview
import IDEmCore

/// "Plan ─── Code ─── Review (round 2/3) ─── Done", each with its status cue, and the agent, model and duration under
/// each stage.
@MainActor final class FlowStageRail: NSView {
    struct Node: Equatable {
        var title: String
        var detail: String
        var state: FlowStageState
        /// The shared status cue shown before the title.
        var cue: FlowStatusCue
    }

    private let stack = NSStackView()
    private(set) var nodes: [Node] = []

    /// Each node as "<title>\n<detail>" (tests).
    var labels: [String] { nodes.map { "\($0.title)\n\($0.detail)" } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .top
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// `reportedModel` is the model the stage's session reports it runs, which wins over the chosen one.
    static func nodes(for flow: Flow, profiles: [AgentProfile], now: Date = Date(),
                      reportedModel: (FlowStage) -> String? = { _ in nil }) -> [Node] {
        var out: [Node] = flow.stages.map { s in
            var title = s.kind.title
            if s.kind == .review, s.state == .running || !s.rounds.isEmpty {
                title += " (round \(FlowFormat.reviewRound(flow))/\(flow.maxRounds))"
            }
            let agent = profiles.first { $0.id == s.choice.profileID }?.name ?? s.choice.profileID
            let chosen = s.choice.model?.isEmpty == false ? s.choice.model : nil
            var parts = [agent, reportedModel(s) ?? chosen ?? "default model"]
            if let d = FlowFormat.stageDuration(s, now: now) { parts.append(d) }
            return Node(title: title, detail: parts.joined(separator: " · "), state: s.state, cue: FlowFormat.stageCue(s.state))
        }
        let done: Bool
        var detail = ""
        switch flow.status {
        case .passed: done = true
        case .finished(let outcome): done = true; detail = outcome
        default: done = false
        }
        let doneState: FlowStageState = done ? .done : .pending
        out.append(Node(title: "Done", detail: detail, state: doneState, cue: FlowFormat.stageCue(doneState)))
        return out
    }

    func update(flow: Flow?, profiles: [AgentProfile], reportedModel: (FlowStage) -> String? = { _ in nil }) {
        let new = flow.map { Self.nodes(for: $0, profiles: profiles, reportedModel: reportedModel) } ?? []
        guard new != nodes else { return }
        nodes = new
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (i, node) in new.enumerated() {
            if i > 0 { stack.addArrangedSubview(connector(done: new[i - 1].state == .done)) }
            stack.addArrangedSubview(column(node))
        }
    }

    private func column(_ node: Node) -> NSView {
        let status = FlowStatusView()
        status.show(node.cue)
        let top = lineLabel(node.title, font: RV.sans(UI.Font.base, .semibold),
                            color: node.state == .pending ? RV.secondary : RV.text)
        top.setContentCompressionResistancePriority(.init(700), for: .horizontal)
        let head = NSStackView(views: [status, top])
        head.orientation = .horizontal
        head.alignment = .centerY
        head.spacing = 4
        let detail = lineLabel(node.detail, font: RV.mono(10.5), color: RV.dim)
        detail.setContentCompressionResistancePriority(.init(300), for: .horizontal)
        // The detail line sits under the title, indented past the status cue.
        let indent = NSView()
        indent.translatesAutoresizingMaskIntoConstraints = false
        indent.widthAnchor.constraint(equalToConstant: UI.Icon.regular + 4).isActive = true
        let under = NSStackView(views: [indent, detail])
        under.orientation = .horizontal
        under.spacing = 4
        let col = NSStackView(views: [head, under])
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 3
        return col
    }

    private func connector(done: Bool) -> NSView {
        let box = NSView()
        box.translatesAutoresizingMaskIntoConstraints = false
        let line = ThemedView()
        line.fill = { done ? $0.secondaryText.withAlphaComponent(0.6) : $0.selected }
        line.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(line)
        NSLayoutConstraint.activate([
            box.heightAnchor.constraint(equalToConstant: 17),
            box.widthAnchor.constraint(greaterThanOrEqualToConstant: 10),
            box.widthAnchor.constraint(lessThanOrEqualToConstant: 72),
            box.widthAnchor.constraint(equalToConstant: 28).withPriority(.init(200)),
            line.heightAnchor.constraint(equalToConstant: 1),
            line.leadingAnchor.constraint(equalTo: box.leadingAnchor), line.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            line.centerYAnchor.constraint(equalTo: box.centerYAnchor),
        ])
        box.setContentHuggingPriority(.init(200), for: .horizontal)
        return box
    }
}
