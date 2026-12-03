import AppKit

/// A circular 0–100 dial, or a dash when nothing is scorable.
@MainActor final class ScoreGaugeView: NSView {
    var score: Int? { didSet { needsDisplay = true } }
    var color: NSColor = .systemGreen { didSet { needsDisplay = true } }

    override var intrinsicContentSize: NSSize { NSSize(width: 64, height: 64) }

    override func draw(_ dirtyRect: NSRect) {
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        let radius = max(4, min(bounds.width, bounds.height) / 2 - 5)

        let track = NSBezierPath()
        track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
        track.lineWidth = 6
        color.withAlphaComponent(0.18).setStroke()
        track.stroke()

        if let score {
            let fraction = max(0, min(1, CGFloat(score) / 100))
            let arc = NSBezierPath()
            arc.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - 360 * fraction,
                          clockwise: true)
            arc.lineWidth = 6
            arc.lineCapStyle = .round
            color.setStroke()
            arc.stroke()
        }

        let text = score.map(String.init) ?? "—"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 18, weight: .bold),
            .foregroundColor: color,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: NSPoint(x: center.x - size.width / 2, y: center.y - size.height / 2),
                                withAttributes: attrs)
    }
}
