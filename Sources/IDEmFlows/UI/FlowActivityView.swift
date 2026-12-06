import AppKit
import IDEmCodeReview
import IDEmCore

/// The Activity tab: the flow's events as a terminal-style log ("● Plan started · Opus 4.5", "└ Spec v1 approved"),
/// coloured by level.
@MainActor final class FlowActivityView: NSView {
    private let scroll = NSScrollView()
    private let text = NSTextView()
    private var shown: [FlowEvent]?
    private static let time: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()

    override init(frame: NSRect) {
        super.init(frame: frame)
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: 16, height: 14)
        text.isVerticallyResizable = true
        text.minSize = .zero
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        // The log is a pane surface of its own: its scroller track and selection stay inside the shared radius.
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = UI.Radius.large
        scroll.layer?.cornerCurve = .continuous
        scroll.layer?.masksToBounds = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    var plainText: String { text.string }

    func update(events: [FlowEvent]) {
        guard events != shown else { return }
        shown = events
        text.textStorage?.setAttributedString(Self.render(events))
        text.scrollToEndOfDocument(nil)
    }

    /// Stage starts and the flow's creation are top-level lines ("●"); everything else hangs under them ("└").
    static func isMilestone(_ e: FlowEvent) -> Bool {
        e.text.hasPrefix("Flow created") || e.text.contains(" started") || e.text.hasPrefix("Finished")
    }

    static func color(_ level: String) -> NSColor {
        switch level {
        case "ok": return RV.green
        case "warn": return RV.orange
        case "error": return RV.red
        default: return RV.text
        }
    }

    static func render(_ events: [FlowEvent]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 3
        para.headIndent = 112 // wrapped lines align with the text, past the time and bullet
        for (i, e) in events.enumerated() {
            let milestone = isMilestone(e)
            if i > 0 { out.append(RV.attributed(milestone ? "\n\n" : "\n", RV.mono(6), RV.dim)) }
            out.append(RV.attributed(time.string(from: e.at) + "  ", RV.mono(11), RV.dim))
            let bulletColor = e.level == "info" ? (milestone ? RV.accent : RV.dim) : color(e.level)
            out.append(RV.attributed(milestone ? "●  " : "  └ ", RV.mono(11, bold: milestone), bulletColor))
            out.append(RV.attributed(e.text, RV.mono(12, bold: milestone), milestone && e.level == "info" ? RV.text : color(e.level)))
        }
        out.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: out.length))
        if events.isEmpty { out.append(RV.attributed("No activity yet.", RV.mono(12), RV.dim)) }
        return out
    }
}
