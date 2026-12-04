import AppKit
import IDEmCodeReview
import IDEmCore

/// "● Plan ─── ● Code ─── ◐ Review (round 2/3) ─── ○ Done", with the agent, model and duration under each stage.
@MainActor final class FlowStageRail: NSView {
    struct Node: Equatable {
        var glyph: String
        var title: String
        var detail: String
        var state: FlowStageState
    }

    private let stack = NSStackView()
    private(set) var nodes: [Node] = []

    /// Each node as "<glyph> <title>\n<detail>" (tests).
    var labels: [String] { nodes.map { "\($0.glyph) \($0.title)\n\($0.detail)" } }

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
            return Node(glyph: FlowFormat.stageGlyph(s.state).0, title: title, detail: parts.joined(separator: " · "), state: s.state)
        }
        let done: Bool
        var detail = ""
        switch flow.status {
        case .passed: done = true
        case .finished(let outcome): done = true; detail = outcome
        default: done = false
        }
        out.append(Node(glyph: done ? "●" : "○", title: "Done", detail: detail, state: done ? .done : .pending))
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
        let color = FlowFormat.stageGlyph(node.state).1
        let head = NSMutableAttributedString()
        head.append(RV.attributed(node.glyph + " ", RV.mono(12, bold: true), color))
        head.append(RV.attributed(node.title, RV.sans(UI.Font.base, .semibold),
                                  node.state == .pending ? RV.secondary : RV.text))
        let top = lineLabel(); top.attributedStringValue = head
        top.setContentCompressionResistancePriority(.init(700), for: .horizontal)
        let detail = lineLabel(node.detail, font: RV.mono(10.5), color: RV.dim)
        detail.setContentCompressionResistancePriority(.init(300), for: .horizontal)
        // The detail line sits under the title, indented past the glyph.
        let indent = NSView()
        indent.translatesAutoresizingMaskIntoConstraints = false
        indent.widthAnchor.constraint(equalToConstant: 8).isActive = true
        let under = NSStackView(views: [indent, detail])
        under.orientation = .horizontal
        under.spacing = 8
        let col = NSStackView(views: [top, under])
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
