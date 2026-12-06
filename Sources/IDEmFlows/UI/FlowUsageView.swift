import AppKit
import IDEmAgents
import IDEmCodeReview
import IDEmCore

/// The selected flow's reported token usage: per stage and the flow total, on a line that wraps when the pane is
/// narrow. A stage whose work reported no counts reads "Unavailable"; counts that cover only some of the executed
/// work are marked partial.
@MainActor final class FlowUsageView: NSView {
    private struct Part: Equatable {
        var title: String
        var value: String
        var partial: Bool
    }

    private let row = FlowRow()
    private var signature = ""
    /// The line as plain text (tests).
    private(set) var text = ""
    /// Whether the flow total covers only some of the executed work (tests).
    private(set) var isPartial = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        row.spacing = 14
        row.lineSpacing = 4
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setAccessibilityElement(true)
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(flow: Flow?) {
        let parts = Self.parts(for: flow)
        let sig = parts.map { "\($0.title)|\($0.value)|\($0.partial)" }.joined(separator: "|")
        guard sig != signature else { return }
        signature = sig
        text = parts.map { "\($0.title) \($0.value)" + ($0.partial ? " (partial)" : "") }.joined(separator: "  ·  ")
        isPartial = flow?.totalUsage.isPartial ?? false
        toolTip = Self.tooltip(for: flow)
        setAccessibilityLabel(text)
        row.set(parts.map(Self.label))
    }

    private static func parts(for flow: Flow?) -> [Part] {
        guard let flow else { return [] }
        var parts = [FlowStageKind.plan, .code, .review].map { kind -> Part in
            let usage = flow.usage(kind)
            return Part(title: kind.title, value: value(of: usage), partial: usage.isPartial)
        }
        let total = flow.totalUsage
        parts.append(Part(title: "Total", value: value(of: total), partial: total.isPartial))
        return parts
    }

    /// What a stage (or the flow) shows: nothing before it has run, "Unavailable" when its agents reported no counts.
    private static func value(of usage: FlowUsageTotal) -> String {
        if usage.isEmpty { return "—" }
        if usage.isUnavailable { return "Unavailable" }
        return SessionFormat.grouped(usage.total)
    }

    private static func label(_ part: Part) -> NSView {
        let s = NSMutableAttributedString()
        s.append(RV.attributed(part.title + " ", RV.sans(UI.Font.caption, .semibold), RV.secondary))
        let plain = part.value == "—" || part.value == "Unavailable"
        s.append(RV.attributed(part.value, RV.mono(UI.Font.caption, bold: true), plain ? RV.dim : RV.text))
        if part.partial { s.append(RV.attributed(" (partial)", RV.sans(UI.Font.caption), RV.orange)) }
        let l = lineLabel()
        l.attributedStringValue = s
        l.setContentHuggingPriority(.required, for: .horizontal)
        return l
    }

    private static func tooltip(for flow: Flow?) -> String? {
        guard let flow else { return nil }
        let total = flow.totalUsage
        guard !total.isEmpty else { return "No agent has reported token counts for this flow yet." }
        var lines = ["Tokens the agents reported: input \(SessionFormat.grouped(total.input)) · output \(SessionFormat.grouped(total.output))"
                     + (total.cachedInput > 0 ? " · of the input cached \(SessionFormat.grouped(total.cachedInput))" : "")]
        if total.isUnavailable {
            lines.append("The agents reported no token counts for this work.")
        } else if total.isPartial {
            lines.append("\(total.unreported) of \(total.executed) turns or reviews reported no counts, so the total is partial.")
        }
        return lines.joined(separator: "\n")
    }
}
