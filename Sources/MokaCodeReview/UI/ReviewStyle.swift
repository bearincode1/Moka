import AppKit
import MokaCore
import MokaEditor
import MokaSyntax

// The review surfaces share one look, modelled on a terminal transcript: monospaced labels, "●" bullets, "└" connectors,
// code shown as real diff lines with numbers, and everything on rounded panels that follow the IDE theme.

/// Colours and fonts of the review surfaces. Every colour is dynamic, so views follow the theme and appearance
/// without refreshing.
public enum RV {
    private static func chrome(_ f: @escaping (ChromeTheme) -> NSColor) -> NSColor {
        NSColor(name: nil) { ap in
            f(ThemeRegistry.shared.resolvedChrome(dark: ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua))
        }
    }
    private static func pair(_ dark: UInt32, _ light: UInt32) -> NSColor {
        NSColor(name: nil) { ap in ChromeTheme.hex(ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light) }
    }

    public static let text = chrome { $0.text }
    public static let secondary = chrome { $0.secondaryText }
    public static let dim = chrome { $0.secondaryText.withAlphaComponent(0.7) }
    public static let accent = chrome { $0.accent }
    public static let panel = chrome { $0.panel }
    public static let editor = chrome { $0.editor }
    public static let hover = chrome { $0.hover }
    public static let line = chrome { $0.selected }

    /// A status colour: the Roast enamel under a Roast theme, today's terminal colour (dark, light) otherwise.
    private static func status(_ stripe: ChromeTheme.Stripe, _ dark: UInt32, _ light: UInt32) -> NSColor {
        NSColor(name: nil) { ap in
            let isDark = ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            if RoastStyle.for(ThemeRegistry.shared.resolvedTheme(dark: isDark)) != nil {
                return ThemeRegistry.shared.resolvedChrome(dark: isDark).enamel(stripe)
            }
            return ChromeTheme.hex(isDark ? dark : light)
        }
    }
    public static let red = status(.poppy, 0xF75464, 0xC7222D)
    public static let orange = status(.tangerine, 0xE5A04C, 0xB5651D)
    public static let yellow = status(.marigold, 0xD9B44A, 0x9A7300)
    public static let green = status(.meadow, 0x5FB865, 0x067D17)
    public static let blue = status(.lagoon, 0x548AF7, 0x2B5FD9)
    public static let purple = status(.plum, 0xA371F7, 0x8250DF)

    /// Colour of a request's state pill: open, merged, anything else (closed).
    public static func stateColor(_ state: String) -> NSColor {
        state == "open" ? green : state == "merged" ? purple : secondary
    }

    /// True when the theme in effect for the app's appearance is a Roast theme. The review views read it when they
    /// build, and rebuild when the theme or appearance changes.
    @MainActor public static var isRoast: Bool {
        let dark = NSApplication.shared.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return RoastStyle.for(ThemeRegistry.shared.resolvedTheme(dark: dark)) != nil
    }
    /// Labels, counts and captions: monospace in the terminal look; Instrument Sans under a Roast. Code and file paths
    /// keep `mono`.
    @MainActor public static func label(_ size: CGFloat = UI.Font.body, bold: Bool = false) -> NSFont {
        isRoast ? UI.Font.ui(size + 1, bold ? .semibold : .regular) : mono(size, bold: bold)
    }

    static func severity(_ s: FindingSeverity) -> NSColor {
        switch s {
        case .critical, .high: return red
        case .medium: return orange
        case .low: return yellow
        case .info: return blue
        case .unknown: return secondary
        }
    }

    static func score(_ value: Int?) -> NSColor {
        guard let value else { return dim }
        switch value {
        case 80...: return green
        case 50...79: return orange
        default: return red
        }
    }

    static func readiness(_ r: ScorecardReadiness) -> NSColor {
        switch r {
        case .ready: return green
        case .waiting: return yellow
        case .warnings, .needsAttention: return orange
        case .needsChanges: return red
        case .unavailable: return secondary
        }
    }

    static func level(_ l: MonitorLevel) -> NSColor {
        switch l {
        case .low: return green
        case .medium: return orange
        case .high: return red
        case .waiting: return yellow
        case .unavailable: return dim
        }
    }

    public static func mono(_ size: CGFloat = UI.Font.body, bold: Bool = false) -> NSFont {
        NSFont(name: bold ? "JetBrainsMono-Bold" : "JetBrainsMono-Regular", size: size)
            ?? .monospacedSystemFont(ofSize: size, weight: bold ? .bold : .regular) // font-sweep: allow diff/code body font
    }
    public static func sans(_ size: CGFloat = UI.Font.base, _ weight: NSFont.Weight = .regular) -> NSFont {
        UI.Font.ui(size, weight)
    }

    public static func attributed(_ s: String, _ font: NSFont, _ color: NSColor) -> NSAttributedString {
        NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color])
    }
}

/// The triage groups of the brief, in the order a reviewer works through them.
enum FindingGroup: Int, CaseIterable {
    case blockers, shouldFix, advisory, dismissed

    var title: String {
        switch self {
        case .blockers: return "Blockers"
        case .shouldFix: return "Should fix"
        case .advisory: return "Advisory"
        case .dismissed: return "Dismissed"
        }
    }

    var color: NSColor {
        switch self {
        case .blockers: return RV.red
        case .shouldFix: return RV.orange
        case .advisory: return RV.blue
        case .dismissed: return RV.dim
        }
    }

    static func of(_ f: ReviewFinding) -> FindingGroup {
        if f.status == .rejected { return .dismissed }
        switch f.severity {
        case .critical, .high: return .blockers
        case .medium: return .shouldFix
        default: return .advisory
        }
    }

    static func grouped(_ findings: [ReviewFinding]) -> [(FindingGroup, [ReviewFinding])] {
        let rank: [FindingSeverity: Int] = [.critical: 0, .high: 1, .medium: 2, .low: 3, .info: 4, .unknown: 5]
        return allCases.compactMap { group in
            let items = findings.filter { of($0) == group }
                .sorted { (rank[$0.severity] ?? 9, $0.file, $0.line) < (rank[$1.severity] ?? 9, $1.file, $1.line) }
            return items.isEmpty ? nil : (group, items)
        }
    }
}

/// A rough review-effort estimate from the size of the change: 1 (trivial) to 5 (very complex), with a time to read.
struct ReviewEffort: Equatable {
    let level: Int
    let label: String
    let minutes: Int

    static func estimate(additions: Int, deletions: Int, files: Int) -> ReviewEffort {
        let lines = additions + deletions
        switch (lines, files) {
        case (...30, ...3): return ReviewEffort(level: 1, label: "Trivial", minutes: 5)
        case (...150, ...8): return ReviewEffort(level: 2, label: "Small", minutes: 15)
        case (...500, ...20): return ReviewEffort(level: 3, label: "Moderate", minutes: 30)
        case (...1500, ...50): return ReviewEffort(level: 4, label: "Complex", minutes: 60)
        default: return ReviewEffort(level: 5, label: "Very complex", minutes: 120)
        }
    }

    var duration: String { minutes >= 120 ? "2h+" : minutes >= 60 ? "~\(minutes / 60)h" : "~\(minutes) min" }
}

// MARK: - Small building blocks

/// A label that wraps to its own width (a plain wrapping NSTextField keeps the width it was first laid out at).
public final class WrapLabel: NSTextField {
    public convenience init(_ text: String = "", font: NSFont = RV.sans(), color: NSColor = RV.text) {
        self.init(wrappingLabelWithString: text)
        self.font = font; textColor = color
        isSelectable = false
        setContentCompressionResistancePriority(.init(250), for: .horizontal)
        setContentHuggingPriority(.init(250), for: .horizontal)
        translatesAutoresizingMaskIntoConstraints = false
    }
    /// No width of its own: the label takes the width it is given and reports only the height that needs, so it can
    /// grow again after being laid out narrow.
    public override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: super.intrinsicContentSize.height)
    }
    public override func layout() {
        super.layout()
        if abs(preferredMaxLayoutWidth - bounds.width) > 0.5 {
            preferredMaxLayoutWidth = bounds.width
            invalidateIntrinsicContentSize()
        }
    }
}

/// One line of text that truncates.
@MainActor public func lineLabel(_ text: String = "", font: NSFont = RV.sans(), color: NSColor = RV.text) -> NSTextField {
    let l = NSTextField(labelWithString: text)
    l.font = font; l.textColor = color
    l.lineBreakMode = .byTruncatingTail
    l.maximumNumberOfLines = 1
    l.cell?.truncatesLastVisibleLine = true
    l.setContentCompressionResistancePriority(.init(200), for: .horizontal)
    l.translatesAutoresizingMaskIntoConstraints = false
    return l
}

/// A small rounded tag: tinted fill, coloured text ("HIGH", "security", "accepted").
public final class TagView: NSView {
    public var text: String { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    public var color: NSColor { didSet { needsDisplay = true } }
    public var filled: Bool
    private let font: NSFont

    private let roast: Bool

    public init(_ text: String, color: NSColor, filled: Bool = true, font: NSFont? = nil) {
        roast = RV.isRoast
        self.text = text; self.color = color; self.filled = filled
        self.font = roast ? UI.Font.ui(11, .semibold) : (font ?? RV.mono(10, bold: true))
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError() }

    public override var intrinsicContentSize: NSSize {
        let size = (text as NSString).size(withAttributes: [.font: font])
        return roast ? NSSize(width: ceil(size.width) + 18, height: 22) : NSSize(width: ceil(size.width) + 12, height: 18)
    }

    public override func draw(_ dirtyRect: NSRect) {
        // Resolve the dynamic colour for this view's appearance first: a translucent copy of an unresolved dynamic
        // colour can come out opaque, which hides the text.
        var resolved = color
        effectiveAppearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.sRGB) ?? color }
        let radius = roast ? bounds.height / 2 : 4   // Roast: a soft capsule
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        if filled { resolved.withAlphaComponent(roast ? 0.14 : 0.16).setFill(); path.fill() }
        else { resolved.withAlphaComponent(0.45).setStroke(); path.lineWidth = 1; path.stroke() }
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: resolved]
        let size = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2),
                                withAttributes: attrs)
    }
    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

/// A rounded panel ("island") holding a vertical stack.
@MainActor public final class ReviewIsland: ThemedView {
    public let stack = NSStackView()

    public init(_ views: [NSView] = [], fill: @escaping (ChromeTheme) -> NSColor = { $0.panel },
         insets: NSEdgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16), spacing: CGFloat = 10) {
        super.init(frame: .zero)
        self.fill = fill
        cornerRadius = RV.isRoast ? 16 : UI.Radius.large
        if RV.isRoast {  // Roast: the card look of the Agents screen, a 1-px rim around the island
            wantsLayer = true
            layer?.borderWidth = 1
        }
        translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        stack.edgeInsets = insets
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        views.forEach(add)
    }
    required init?(coder: NSCoder) { fatalError() }

    public func add(_ v: NSView) {
        v.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(v)
        v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -(stack.edgeInsets.left + stack.edgeInsets.right)).isActive = true
    }
    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if (layer?.borderWidth ?? 0) > 0 {
            effectiveAppearance.performAsCurrentDrawingAppearance { layer?.borderColor = ChromeTheme.current(for: self).rim.cgColor }
        }
    }
}

/// A horizontal row of views that wraps onto further lines when it runs out of width.
public final class FlowRow: NSView {
    public var spacing: CGFloat = 6, lineSpacing: CGFloat = 6
    public private(set) var items: [NSView] = []
    private var heightConstraint: NSLayoutConstraint!

    public init(_ items: [NSView] = []) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightConstraint = heightAnchor.constraint(equalToConstant: 20)
        heightConstraint.isActive = true
        set(items)
    }
    required init?(coder: NSCoder) { fatalError() }
    public override var isFlipped: Bool { true }

    public func set(_ views: [NSView]) {
        items.forEach { $0.removeFromSuperview() }
        items = views
        for v in views { v.translatesAutoresizingMaskIntoConstraints = true; addSubview(v) }
        needsLayout = true
    }

    public override func layout() {
        super.layout()
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for v in items {
            let size = v.fittingSize
            if x > 0, x + size.width > bounds.width { x = 0; y += rowHeight + lineSpacing; rowHeight = 0 }
            v.frame = NSRect(x: x, y: y, width: size.width, height: size.height)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        let height = items.isEmpty ? 0 : y + rowHeight
        if abs(heightConstraint.constant - height) > 0.5 { heightConstraint.constant = height }
    }
}

/// The score as a ring coloured by its numeric value, with the number in the middle (a dash when nothing is scorable).
final class ScoreRingView: NSView {
    var score: Int? { didSet { needsDisplay = true } }
    var color: NSColor = RV.green { didSet { needsDisplay = true } }
    private let side: CGFloat

    init(side: CGFloat = 72) {
        self.side = side
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: side).isActive = true
        heightAnchor.constraint(equalToConstant: side).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        let roast = RV.isRoast
        let width = roast ? max(3, side / 16) : max(4, side / 12)
        let radius = side / 2 - width
        let track = NSBezierPath()
        track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
        track.lineWidth = width
        color.withAlphaComponent(0.18).setStroke()
        track.stroke()
        if let score {
            let arc = NSBezierPath()
            arc.appendArc(withCenter: center, radius: radius, startAngle: 90,
                          endAngle: 90 - 360 * max(0.001, min(1, CGFloat(score) / 100)), clockwise: true)
            arc.lineWidth = width
            arc.lineCapStyle = .round
            color.setStroke()
            arc.stroke()
        }
        let number = score.map(String.init) ?? "–"
        let numberFont = roast ? UI.Font.heading(side * 0.36) : RV.mono(side * 0.32, bold: true)
        let attrs: [NSAttributedString.Key: Any] = [.font: numberFont, .foregroundColor: roast ? RV.text : color]
        let size = (number as NSString).size(withAttributes: attrs)
        (number as NSString).draw(at: NSPoint(x: center.x - size.width / 2, y: center.y - size.height / 2 + side * 0.04),
                                  withAttributes: attrs)
        let caption = score == nil ? "" : (roast ? "of 100" : "score /100")
        let cattrs: [NSAttributedString.Key: Any] = [.font: roast ? UI.Font.ui(side * 0.13) : RV.mono(side * 0.12), .foregroundColor: RV.dim]
        let csize = (caption as NSString).size(withAttributes: cattrs)
        (caption as NSString).draw(at: NSPoint(x: center.x - csize.width / 2, y: center.y - size.height / 2 - csize.height * 0.55),
                                   withAttributes: cattrs)
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

/// Five dots for the effort level ("●●●○○").
func effortDots(_ level: Int, color: NSColor) -> NSAttributedString {
    let out = NSMutableAttributedString()
    for i in 1...5 {
        out.append(RV.attributed(i <= level ? "●" : "○", RV.mono(10), i <= level ? color : RV.dim))
    }
    return out
}

/// A clickable chip: dot, name and level ("● Security  high").
@MainActor final class SignalChip: NSView {
    var onClick: (() -> Void)?
    var isSelected = false { didSet { needsDisplay = true } }
    private let label = NSTextField(labelWithString: "")
    private var hovering = false { didSet { needsDisplay = true } }

    init(monitor: ScorecardMonitor) {
        super.init(frame: .zero)
        let level = monitor.level
        let s = NSMutableAttributedString()
        s.append(RV.attributed("● ", RV.label(10), RV.level(level)))
        s.append(RV.attributed(monitor.kind.displayName, RV.sans(UI.Font.body, .medium), RV.text))
        s.append(RV.attributed("  " + Self.levelWord(level), RV.label(11), RV.level(level)))
        label.attributedStringValue = s
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 24),
        ])
        toolTip = monitor.reasons.joined(separator: "\n")
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    static func levelWord(_ l: MonitorLevel) -> String {
        switch l {
        case .low: return "ok"
        case .medium: return "warn"
        case .high: return "high"
        case .waiting: return "pending"
        case .unavailable: return "n/a"
        }
    }

    /// The label's natural width: its fitting size shrinks to nothing once a FlowRow has pinned the chip to a frame.
    override var fittingSize: NSSize { NSSize(width: ceil(label.attributedStringValue.size().width) + 4 + 18, height: 24) }
    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
        if RV.isRoast {  // the quiet fill and the rim of the Roast controls
            (isSelected ? t.selected : hovering ? t.hover : t.fill).setFill(); path.fill()
            (isSelected ? t.accent : t.rim).setStroke(); path.lineWidth = 1; path.stroke()
            return
        }
        (isSelected ? t.selected : hovering ? t.hover : t.editor).setFill(); path.fill()
        (isSelected ? t.accent : t.selected).setStroke(); path.lineWidth = 1; path.stroke()
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) { onClick?() }
}

/// "▾ RISKS  6": a caption that folds the content under it.
@MainActor public final class FoldSection: NSView {
    private let header = NSButton(title: "", target: nil, action: nil)
    public let content = NSStackView()
    private let title: String
    private let count: String
    private let color: NSColor
    public var isExpanded: Bool { didSet { refresh() } }
    public var onToggle: ((Bool) -> Void)?

    public init(title: String, count: String = "", color: NSColor = RV.secondary, expanded: Bool, views: [NSView] = []) {
        self.title = title; self.count = count; self.color = color; self.isExpanded = expanded
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        header.isBordered = false
        header.alignment = .left
        header.target = self; header.action = #selector(toggle)
        header.translatesAutoresizingMaskIntoConstraints = false
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 6
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(header); addSubview(content)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor), header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            content.leadingAnchor.constraint(equalTo: leadingAnchor), content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        views.forEach(add)
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    public func add(_ v: NSView) {
        v.translatesAutoresizingMaskIntoConstraints = false
        content.addArrangedSubview(v)
        v.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
    }

    private var collapsedBottom: NSLayoutConstraint?
    private func refresh() {
        let s = NSMutableAttributedString()
        if RV.isRoast {  // a Fraunces section title in sentence case, the count beside it in the group's enamel
            s.append(RV.attributed(isExpanded ? "▾  " : "▸  ", UI.Font.ui(11), RV.dim))
            s.append(RV.attributed(title, UI.Font.heading(16), RV.text))
            if !count.isEmpty { s.append(RV.attributed("   " + count, UI.Font.ui(12, .semibold), color)) }
        } else {
            s.append(RV.attributed(isExpanded ? "▾ " : "▸ ", RV.mono(10), RV.dim))
            s.append(RV.attributed(title.uppercased(), RV.sans(UI.Font.caption, .semibold), RV.secondary))
            if !count.isEmpty { s.append(RV.attributed("  " + count, RV.mono(11, bold: true), color)) }
        }
        header.attributedTitle = s
        content.isHidden = !isExpanded
        if collapsedBottom == nil { collapsedBottom = header.bottomAnchor.constraint(equalTo: bottomAnchor) }
        collapsedBottom?.isActive = !isExpanded
    }

    @objc private func toggle() { isExpanded.toggle(); onToggle?(isExpanded) }
}

/// "●  text" lines, like an agent transcript.
@MainActor public func bulletRow(_ text: String, color: NSColor = RV.dim, textColor: NSColor = RV.text,
                          symbol: String = "●") -> NSView {
    let dot = lineLabel(symbol, font: RV.label(9), color: color)
    dot.setContentHuggingPriority(.required, for: .horizontal)
    let body = WrapLabel(text, font: RV.sans(UI.Font.base), color: textColor)
    let row = NSStackView(views: [dot, body])
    row.orientation = .horizontal
    row.alignment = .firstBaseline
    row.spacing = 8
    row.translatesAutoresizingMaskIntoConstraints = false
    return row
}

// MARK: - Code

/// A few lines of a diff drawn like a terminal diff block: old and new line numbers, a +/− marker, red and green
/// rows, syntax colours, and an accent bar on the lines a finding is about.
final class CodeSnippetView: NSView {
    struct Line: Equatable {
        var old: Int?
        var new: Int?
        var kind: ReviewDiffLine.Kind
        var text: String
        var target: Bool
        var gap: Bool = false
    }

    private(set) var lines: [Line]
    private let language: Language
    private let font = RV.mono(UI.Font.body)
    private var lineHeight: CGFloat { ceil(font.ascender - font.descender + font.leading) + 3 }

    init(lines: [Line], path: String) {
        self.lines = lines
        self.language = Language.detect(path: path)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .vertical)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: CGFloat(lines.count) * lineHeight + 12) }

    /// The lines around `line` (head numbering) in `file`, up to `context` lines either side within its hunk.
    static func lines(in file: ReviewDiffFile, start: Int?, line: Int, context: Int = 3) -> [Line] {
        let first = min(start ?? line, line)
        guard let hunk = file.hunks.first(where: { h in h.lines.contains { ($0.newLine ?? -1) >= first && ($0.newLine ?? Int.max) <= line } })
                ?? file.hunks.first(where: { h in h.lines.contains { $0.newLine == line } }) else { return [] }
        let all = hunk.lines
        let targetIndices = all.indices.filter { i in all[i].newLine.map { $0 >= first && $0 <= line } ?? false }
        guard let lo = targetIndices.first, let hi = targetIndices.last else { return [] }
        // Long ranges keep their first and last lines with a gap marker in between.
        var picked = Array(max(0, lo - context)...min(all.count - 1, hi + context))
        var gapAfter: Int?
        if hi - lo > 12 { picked = Array(max(0, lo - context)...(lo + 4)) + Array((hi - 4)...min(all.count - 1, hi + context)); gapAfter = lo + 4 }
        return picked.map { i in
            let l = all[i]
            return Line(old: l.oldLine, new: l.newLine, kind: l.kind, text: l.content,
                        target: targetIndices.contains(i), gap: i == gapAfter)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let theme = EditorTheme.current(for: effectiveAppearance)
        let dark = t.isDark
        let path = NSBezierPath(roundedRect: bounds, xRadius: UI.Radius.medium, yRadius: UI.Radius.medium)
        theme.background.setFill(); path.fill()
        t.selected.setStroke(); path.lineWidth = 1; path.stroke()
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        let numberWidth = ceil(("00000" as NSString).size(withAttributes: [.font: font]).width)
        let numberAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: theme.gutterText]
        let added = ChromeTheme.hex(dark ? 0x294436 : 0xE9F5E6), removed = ChromeTheme.hex(dark ? 0x45302F : 0xFBEAEA)
        let codeX = 10 + numberWidth * 2 + 26
        for (i, line) in lines.enumerated() {
            let y = 6 + CGFloat(i) * lineHeight
            let row = NSRect(x: 0, y: y, width: bounds.width, height: lineHeight)
            switch line.kind {
            case .addition: added.setFill(); row.fill()
            case .deletion: removed.setFill(); row.fill()
            case .context: break
            }
            if line.target { t.accent.setFill(); NSRect(x: 0, y: y, width: 3, height: lineHeight).fill() }
            let baseline = y + (lineHeight - (font.ascender - font.descender)) / 2
            if let o = line.old { draw(String(o), rightAt: 8 + numberWidth, y: baseline, attrs: numberAttrs) }
            if let n = line.new { draw(String(n), rightAt: 14 + numberWidth * 2, y: baseline, attrs: numberAttrs) }
            let marker = line.kind == .addition ? "+" : line.kind == .deletion ? "−" : " "
            let markerColor = line.kind == .addition ? RV.green : line.kind == .deletion ? RV.red : theme.gutterText
            (marker as NSString).draw(at: NSPoint(x: codeX - 14, y: baseline), withAttributes: [.font: font, .foregroundColor: markerColor])
            highlighted(line.text, theme: theme).draw(at: NSPoint(x: codeX, y: baseline))
            if line.gap {
                let dots = "⋯" as NSString
                dots.draw(at: NSPoint(x: codeX, y: y + lineHeight - 4), withAttributes: [.font: RV.mono(9), .foregroundColor: theme.gutterText])
            }
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    private func draw(_ s: String, rightAt x: CGFloat, y: CGFloat, attrs: [NSAttributedString.Key: Any]) {
        let size = (s as NSString).size(withAttributes: attrs)
        (s as NSString).draw(at: NSPoint(x: x - size.width, y: y), withAttributes: attrs)
    }

    private func highlighted(_ text: String, theme: EditorTheme) -> NSAttributedString {
        let s = NSMutableAttributedString(string: text.replacingOccurrences(of: "\t", with: "    "),
                                          attributes: [.font: font, .foregroundColor: theme.foreground])
        guard language != .plain else { return s }
        let hl = SyntaxHighlighter(language: language)
        let ns = s.string as NSString
        hl.reset(text: ns)
        for token in hl.tokens(in: NSRange(location: 0, length: ns.length)) {
            if let c = theme.colors[token.kind] { s.addAttribute(.foregroundColor, value: c, range: token.range) }
        }
        return s
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}
