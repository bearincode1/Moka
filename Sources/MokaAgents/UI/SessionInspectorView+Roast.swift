import AppKit
import MokaCore

/// The Roast look of the Details inspector: a heading title, sentence-case section labels, the status dot with its
/// glow, 3-pt progress bars in Tangerine on `fill`, a +N/−M split bar and mono paths, models and numbers. Every other
/// theme keeps today's views, which `SessionInspectorView.update` still builds.
extension SessionInspectorView {
    // MARK: Pure helpers

    /// done/total clamped to 0…1; 0 when there are no steps.
    static func progress(done: Int, total: Int) -> Double {
        guard total > 0 else { return 0 }
        return max(0, min(1, Double(done) / Double(total)))
    }

    /// The share of the Changes bar for added and removed lines. (0, 0) splits as (0, 0): no bar is shown then.
    static func changesSplit(added: Int, removed: Int) -> (added: Double, removed: Double) {
        let a = max(0, added), r = max(0, removed)
        guard a + r > 0 else { return (0, 0) }
        return (Double(a) / Double(a + r), Double(r) / Double(a + r))
    }

    // MARK: Styling

    /// The title follows the theme: Fraunces "Details" at 17 under a Roast, today's semibold label otherwise.
    func applyRoastTitle(_ style: TranscriptStyle) {
        if style.roast != nil {
            titleLabel.font = UI.Font.heading(17); titleLabel.textColor = style.chrome.text
        } else {
            titleLabel.font = UI.Font.ui(UI.Font.base, .semibold); titleLabel.textColor = .labelColor
        }
    }

    func roastCostLine(_ cost: Double, _ style: TranscriptStyle) -> NSTextField {
        let s = NSMutableAttributedString(string: "Cost ", attributes: [.font: UI.Font.ui(12), .foregroundColor: style.chrome.secondaryText])
        s.append(NSAttributedString(string: SessionFormat.cost(cost), attributes: [.font: UI.Font.monoUI(12), .foregroundColor: style.chrome.text]))
        let l = NSTextField(wrappingLabelWithString: "")
        l.attributedStringValue = s
        return l
    }

    /// "+128 −34" in Meadow and Poppy, mono.
    static func roastDiffString(_ d: DiffStat, _ style: TranscriptStyle) -> NSAttributedString {
        let f = UI.Font.monoUI(11)
        let s = NSMutableAttributedString(string: "+" + SessionFormat.grouped(d.added), attributes: [.font: f, .foregroundColor: style.chrome.enamel(.meadow)])
        s.append(NSAttributedString(string: " ", attributes: [.font: f]))
        s.append(NSAttributedString(string: "−" + SessionFormat.grouped(d.removed), attributes: [.font: f, .foregroundColor: style.chrome.enamel(.poppy)]))
        return s
    }

    // MARK: Test hooks

    var isRoastLook: Bool { TranscriptStyle.resolve(for: self).roast != nil }
    var titleText: String { titleLabel.stringValue }
    var titleFont: NSFont { titleLabel.font ?? UI.Font.ui(13) }
    private var headings: [SectionHeading] { stack.arrangedSubviews.compactMap { $0 as? SectionHeading } }
    var sectionHeaderStrings: [String] { headings.map { $0.label.stringValue } }
    var sectionHeaderFont: NSFont? { headings.first?.label.font }
    var sectionHeaderColour: NSColor? { headings.first?.label.textColor }
    private var statusRow: NSView? { stack.arrangedSubviews.first { $0 is StatusLine || $0 is RoastStatusLine } }
    var statusLabel: String? {
        (statusRow?.subviews.compactMap { $0 as? NSTextField }.first)?.stringValue
    }
    var statusDotSpec: StatusDot? { (statusRow as? RoastStatusLine)?.dotSpec }
    var progressBars: [(fraction: CGFloat, height: CGFloat)] {
        stack.arrangedSubviews.compactMap { ($0 as? ProgressBar).map { ($0.fraction, $0.barHeight) } }
    }
    var changesBar: (added: Double, removed: Double)? { (stack.arrangedSubviews.first { $0 is SplitBar } as? SplitBar)?.split }
    var changesBarWidthForTesting: CGFloat? { stack.arrangedSubviews.first { $0 is SplitBar }?.frame.width }
    var costText: String? {
        stack.arrangedSubviews.compactMap { $0 as? NSTextField }.map(\.stringValue).first { $0.hasPrefix("Cost ") }
    }
    var workspacePathIsMono: Bool {
        stack.arrangedSubviews.compactMap { $0 as? NSStackView }
            .compactMap { $0.arrangedSubviews.last as? NSTextField }
            .contains { $0.stringValue.hasPrefix("Worktree") && ($0.font?.fontName == UI.Font.monoUI(12).fontName) }
    }
}

/// The status dot (with glow when its status has one) and the coffee label: "● Brewing…".
@MainActor final class RoastStatusLine: NSStackView {
    let dotSpec: StatusDot?

    init(status: SessionStatus, style: TranscriptStyle) {
        dotSpec = StatusDot.dot(for: status)
        super.init(frame: .zero)
        let dot = RoastDotView(spec: dotSpec)
        let l = oneLineLabel(size: 13)
        l.font = UI.Font.ui(13, .medium)
        l.textColor = style.chrome.text
        l.stringValue = RoastWording.label(for: status, roast: true, today: SessionFormat.statusText(status))
        addArrangedSubview(dot); addArrangedSubview(l)
        spacing = 6; alignment = .centerY
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// A 16-pt slot holding the status dot; empty for statuses without one so labels line up.
@MainActor private final class RoastDotView: NSView {
    let spec: StatusDot?
    init(spec: StatusDot?) {
        self.spec = spec
        super.init(frame: NSRect(x: 0, y: 0, width: 16, height: 16))
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 16).isActive = true
        heightAnchor.constraint(equalToConstant: 16).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isOpaque: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        spec?.draw(at: NSPoint(x: bounds.midX, y: bounds.midY), radius: 3.75, chrome: ChromeTheme.current(for: self))
    }
}

/// The Changes bar: meadow for added lines and poppy for removed, split by their share, 3 pt high on `fill`.
@MainActor final class SplitBar: NSView {
    let split: (added: Double, removed: Double)
    init(added: Int, removed: Int, style: TranscriptStyle) {
        split = SessionInspectorView.changesSplit(added: added, removed: removed)
        super.init(frame: .zero)
        heightAnchor.constraint(equalToConstant: 3).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let track = NSBezierPath(roundedRect: bounds, xRadius: 1.5, yRadius: 1.5)
        t.fill.setFill(); track.fill()
        NSGraphicsContext.saveGraphicsState()
        track.addClip()
        let addedWidth = (bounds.width * split.added).rounded()
        t.enamel(.meadow).setFill(); NSRect(x: 0, y: 0, width: addedWidth, height: bounds.height).fill()
        t.enamel(.poppy).setFill(); NSRect(x: addedWidth, y: 0, width: bounds.width * split.removed, height: bounds.height).fill()
        NSGraphicsContext.restoreGraphicsState()
    }
}
