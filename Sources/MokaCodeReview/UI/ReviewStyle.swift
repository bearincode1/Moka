import AppKit
import MokaCore
import MokaEditor
import MokaSyntax

// The review surfaces share the Folio II look: Inter semibold section titles, Inter labels, JetBrains Mono for code,
// paths and counts, raised document cards (radius 12, hairline rim) on the editor paper, and diffs tinted in the
// theme's meadow and poppy.

/// Colours and fonts of the review surfaces. Every colour is dynamic, so views follow the theme and appearance
/// without refreshing.
public enum RV {
    private static func chrome(_ f: @escaping (ChromeTheme) -> NSColor) -> NSColor {
        NSColor(name: nil) { ap in
            f(ThemeRegistry.shared.resolvedChrome(dark: ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua))
        }
    }

    public static let text = chrome { $0.text }
    public static let secondary = chrome { $0.secondaryText }
    public static let dim = chrome { $0.mutedText }
    public static let accent = chrome { $0.accent }
    public static let panel = chrome { $0.panel }
    public static let editor = chrome { $0.editor }
    public static let hover = chrome { $0.hover }
    public static let line = chrome { $0.hairline }
    /// The raised document card inside the work area.
    public static let document = chrome { $0.document }

    /// Status colours: the theme's roles.
    public static let red = chrome { $0.poppy }
    public static let orange = chrome { $0.tangerine }
    public static let yellow = chrome { $0.marigold }
    public static let green = chrome { $0.meadow }
    public static let blue = chrome { $0.lagoon }
    public static let purple = chrome { $0.plum }

    /// Colour of a request's state pill: open, merged, anything else (closed).
    public static func stateColor(_ state: String) -> NSColor {
        state == "open" ? green : state == "merged" ? purple : secondary
    }

    /// Always true: the Folio look is the only one. Kept for MokaWorkflows' `WF.roast`, which reads it; remove both
    /// once that module drops its branches.
    @MainActor public static var isRoast: Bool { true }
    /// Labels, counts and captions in Inter (one point above the old mono size). Code and file paths keep
    /// `mono`.
    @MainActor public static func label(_ size: CGFloat = UI.Font.body, bold: Bool = false) -> NSFont {
        UI.Font.ui(size + 1, bold ? .semibold : .regular)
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

    /// JetBrains Mono: code, paths, hashes, counts.
    public static func mono(_ size: CGFloat = UI.Font.body, bold: Bool = false) -> NSFont {
        UI.Font.monoUI(size, bold ? .semibold : .regular)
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

    /// A Folio tag: Inter 11 semibold on a soft wash of its colour, radius 4 (`font` overrides the face).
    public init(_ text: String, color: NSColor, filled: Bool = true, font: NSFont? = nil) {
        self.text = text; self.color = color; self.filled = filled
        self.font = font ?? UI.Font.ui(11, .semibold)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError() }

    public override var intrinsicContentSize: NSSize {
        let size = (text as NSString).size(withAttributes: [.font: font])
        return NSSize(width: ceil(size.width) + 14, height: 20)
    }

    public override func draw(_ dirtyRect: NSRect) {
        // Resolve the dynamic colour for this view's appearance first: a translucent copy of an unresolved dynamic
        // colour can come out opaque, which hides the text.
        var resolved = color
        effectiveAppearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.sRGB) ?? color }
        let radius = UI.Radius.small
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        if filled { resolved.withAlphaComponent(0.13).setFill(); path.fill() }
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

    /// A raised Folio document card: `document` fill, radius 12, a 1 pt hairline rim.
    public init(_ views: [NSView] = [], fill: @escaping (ChromeTheme) -> NSColor = { $0.document },
         insets: NSEdgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 16, right: 18), spacing: CGFloat = 10) {
        super.init(frame: .zero)
        self.fill = fill
        cornerRadius = UI.Radius.large
        wantsLayer = true
        layer?.borderWidth = 1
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
            effectiveAppearance.performAsCurrentDrawingAppearance { layer?.borderColor = ChromeTheme.current(for: self).hairline.cgColor }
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
        let width = max(3, side / 16)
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
        let numberFont = UI.Font.display(side * 0.36)
        let attrs: [NSAttributedString.Key: Any] = [.font: numberFont, .foregroundColor: RV.text]
        let size = (number as NSString).size(withAttributes: attrs)
        (number as NSString).draw(at: NSPoint(x: center.x - size.width / 2, y: center.y - size.height / 2 + side * 0.04),
                                  withAttributes: attrs)
        let caption = score == nil ? "" : "of 100"
        let cattrs: [NSAttributedString.Key: Any] = [.font: UI.Font.ui(side * 0.13), .foregroundColor: RV.dim]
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
        // A Folio chip: document fill and hairline; selected, the selection wash inside an accent rim.
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: UI.Radius.medium, yRadius: UI.Radius.medium)
        t.document.setFill(); path.fill()
        if isSelected { t.selectionWash.setFill(); path.fill() } else if hovering { t.hoverWash.setFill(); path.fill() }
        (isSelected ? t.accent : t.hairline).setStroke(); path.lineWidth = 1; path.stroke()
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
        // A Inter semibold 17 section title in sentence case, the count beside it in the group's colour.
        let s = NSMutableAttributedString()
        header.image = FolioIconButton.glyph(isExpanded ? "chevron.down" : "chevron.right", size: 13)
        header.imagePosition = .imageLeading
        header.imageHugsTitle = true
        header.contentTintColor = RV.dim
        s.append(RV.attributed(" " + title, UI.Font.heading(17), RV.text))
        if !count.isEmpty { s.append(RV.attributed("   " + count, RV.mono(12), color)) }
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

    /// The code a finding is about, on the side it is on. None when that line reads differently now: the file changed
    /// since the review, and other code under the finding would mislead.
    static func lines(in file: ReviewDiffFile, for finding: ReviewFinding) -> [Line] {
        guard finding.anchored else { return [] }
        let shown: [Line]
        if let old = finding.oldLine {
            guard let hunk = file.hunks.first(where: { h in h.lines.contains { $0.kind == .deletion && $0.oldLine == old } }),
                  let i = hunk.lines.firstIndex(where: { $0.kind == .deletion && $0.oldLine == old }) else { return [] }
            shown = (max(0, i - 3)...min(hunk.lines.count - 1, i + 3)).map { n in
                let l = hunk.lines[n]
                return Line(old: l.oldLine, new: l.newLine, kind: l.kind, text: l.content, target: n == i)
            }
        } else {
            shown = lines(in: file, start: finding.startLine, line: finding.line)
        }
        guard let text = finding.lineText else { return shown }
        func squeezed(_ s: String) -> String { s.filter { !$0.isWhitespace } }
        return shown.last(where: \.target).map { squeezed($0.text) == squeezed(text) } == true ? shown : []
    }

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
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: UI.Radius.medium, yRadius: UI.Radius.medium)
        theme.background.setFill(); path.fill()
        t.hairline.setStroke(); path.lineWidth = 1; path.stroke()
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        let numberWidth = ceil(("00000" as NSString).size(withAttributes: [.font: font]).width)
        let numberAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: FolioTool.gutterText(t)]
        let added = FolioTool.addedLine(t), removed = FolioTool.removedLine(t)
        let codeX = 10 + numberWidth * 2 + 26
        for (i, line) in lines.enumerated() {
            let y = 6 + CGFloat(i) * lineHeight
            let row = NSRect(x: 0, y: y, width: bounds.width, height: lineHeight)
            switch line.kind {
            case .addition: added.setFill(); row.fill(using: .sourceOver)
            case .deletion: removed.setFill(); row.fill(using: .sourceOver)
            case .context: break
            }
            if line.target { t.accent.setFill(); NSRect(x: 0, y: y, width: 3, height: lineHeight).fill() }
            let baseline = y + (lineHeight - (font.ascender - font.descender)) / 2
            if let o = line.old { draw(String(o), rightAt: 8 + numberWidth, y: baseline, attrs: numberAttrs) }
            if let n = line.new { draw(String(n), rightAt: 14 + numberWidth * 2, y: baseline, attrs: numberAttrs) }
            let marker = line.kind == .addition ? "+" : line.kind == .deletion ? "−" : " "
            let markerColor = line.kind == .addition ? RV.green : line.kind == .deletion ? RV.red : FolioTool.gutterText(t)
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
