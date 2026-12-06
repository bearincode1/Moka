import AppKit
import IDEmCore
import IDEmReview

/// A selectable row of the review lists: drawn, with hover and selection fills that follow the theme.
@MainActor class ReviewRowView: NSView {
    var onClick: (() -> Void)?
    var isSelected = false { didSet { needsDisplay = true } }
    private var hovering = false { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        SidebarCard.drawBackground(in: bounds, for: self, selected: isSelected, hovering: hovering)
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) { onClick?() }
}

final class FlippedView: NSView { override var isFlipped: Bool { true } }

/// One request in the review list: number and title, branches and author, and the score badge on the right.
@MainActor final class RequestRowView: ReviewRowView {
    init(title: NSAttributedString, subtitle: NSAttributedString, badge: NSView?) {
        super.init(frame: .zero)
        let titleLabel = NSTextField(labelWithString: "")
        titleLabel.attributedStringValue = title
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 2
        titleLabel.cell?.wraps = true
        titleLabel.cell?.truncatesLastVisibleLine = true
        titleLabel.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        let subtitleLabel = NSTextField(labelWithString: "")
        // An attributed value replaces the field's line break mode, so truncation goes in the string itself.
        let single = NSMutableAttributedString(attributedString: subtitle)
        let para = NSMutableParagraphStyle(); para.lineBreakMode = .byTruncatingTail
        single.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: single.length))
        subtitleLabel.attributedStringValue = single
        subtitleLabel.maximumNumberOfLines = 1
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        let text = NSStackView(views: [titleLabel, subtitleLabel])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3
        let row = NSStackView(views: [text] + (badge.map { [$0] } ?? []))
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 7, left: 10, bottom: 7, right: 8)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// One request in the review list under a Roast theme, laid out like an agent session card: an enamel disc for the
/// request's state, the title with its age, "#number · author" with the score, and the branches in mono.
@MainActor final class RequestCardView: ReviewRowView {
    let disc: EnamelDiscView
    let titleLabel = NSTextField(labelWithString: "")
    let metaLabel = NSTextField(labelWithString: "")
    let branchLabel = NSTextField(labelWithString: "")
    let timeLabel = NSTextField(labelWithString: "")

    init(request p: PullRequestSummary, badge: NSView?, now: Date = Date()) {
        let look = Self.stateLook(p)
        disc = EnamelDiscView(stripe: look.stripe, symbol: look.symbol)
        super.init(frame: .zero)
        let t = ChromeTheme.current(for: self)
        disc.toolTip = look.word
        disc.muted = p.state != "open"
        let para = NSMutableParagraphStyle(); para.lineBreakMode = .byTruncatingTail
        titleLabel.attributedStringValue = NSAttributedString(string: p.title, attributes: [
            .font: UI.Font.ui(13, .medium), .foregroundColor: p.state == "open" ? t.text : t.secondaryText, .paragraphStyle: para])
        titleLabel.maximumNumberOfLines = 2
        titleLabel.cell?.wraps = true
        titleLabel.cell?.truncatesLastVisibleLine = true
        metaLabel.attributedStringValue = Self.metaLine(p, theme: t)
        metaLabel.lineBreakMode = .byTruncatingTail
        branchLabel.stringValue = "\(p.sourceBranch) → \(p.targetBranch)"
        branchLabel.font = UI.Font.monoUI(11)
        branchLabel.textColor = t.secondaryText
        branchLabel.lineBreakMode = .byTruncatingTail
        timeLabel.stringValue = p.updatedAt.map { Self.relative($0, now: now) } ?? ""
        timeLabel.font = UI.Font.monoUI(11)
        timeLabel.textColor = t.secondaryText
        timeLabel.alignment = .right
        for l in [titleLabel, metaLabel, branchLabel] { l.setContentCompressionResistancePriority(.init(250), for: .horizontal) }
        for v in [timeLabel] + (badge.map { [$0] } ?? []) as [NSView] {
            v.setContentCompressionResistancePriority(.required, for: .horizontal)
            v.setContentHuggingPriority(.required, for: .horizontal)
        }
        let views: [NSView] = [disc, titleLabel, metaLabel, branchLabel, timeLabel] + (badge.map { [$0] } ?? [])
        for v in views { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        let inset = SidebarCard.inset
        let left = inset.width + SidebarCard.paddingH, right = -(inset.width + SidebarCard.paddingH)
        let top = inset.height + SidebarCard.paddingV, bottom = -(inset.height + SidebarCard.paddingV)
        var c: [NSLayoutConstraint] = [
            disc.leadingAnchor.constraint(equalTo: leadingAnchor, constant: left),
            disc.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.leadingAnchor.constraint(equalTo: disc.trailingAnchor, constant: 10),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: top),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: timeLabel.leadingAnchor, constant: -8),
            timeLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: right),
            timeLabel.firstBaselineAnchor.constraint(equalTo: titleLabel.firstBaselineAnchor),
            metaLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            metaLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 3),
            branchLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            branchLabel.topAnchor.constraint(equalTo: metaLabel.bottomAnchor, constant: 3),
            branchLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: right),
            branchLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: bottom),
        ]
        if let badge {
            c += [badge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: right),
                  badge.centerYAnchor.constraint(equalTo: metaLabel.centerYAnchor),
                  metaLabel.trailingAnchor.constraint(lessThanOrEqualTo: badge.leadingAnchor, constant: -8)]
        } else {
            c.append(metaLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: right))
        }
        NSLayoutConstraint.activate(c)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("#\(p.number) \(p.title), \(look.word)")
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The disc's colour, symbol and word for a request's state.
    static func stateLook(_ p: PullRequestSummary) -> (stripe: ChromeTheme.Stripe, symbol: String, word: String) {
        if p.state == "merged" { return (.plum, "arrow.triangle.merge", "Merged") }
        if p.state == "closed" { return (.poppy, "xmark", "Closed") }
        if p.isDraft { return (.marigold, "pencil", "Draft") }
        return (.meadow, "arrow.triangle.pull", "Open")
    }

    /// "#32 · author", then the review decision and checks, in the theme's enamels.
    static func metaLine(_ p: PullRequestSummary, theme t: ChromeTheme) -> NSAttributedString {
        let out = NSMutableAttributedString()
        func add(_ s: String, _ c: NSColor, mono: Bool = false) {
            out.append(NSAttributedString(string: s, attributes: [.font: mono ? UI.Font.monoUI(11) : UI.Font.ui(12), .foregroundColor: c]))
        }
        add("#\(p.number)", t.secondaryText, mono: true)
        add(" · \(p.author)", t.secondaryText)
        if p.isDraft { add(" · Draft", t.enamel(.marigold)) }
        switch p.reviewDecision {
        case "approved": add(" · Approved", t.enamel(.meadow))
        case "changes_requested": add(" · Changes requested", t.enamel(.poppy))
        default: break
        }
        switch p.checksStatus {
        case "failure": add(" · Checks failing", t.enamel(.poppy))
        case "pending": add(" · Checks running", t.enamel(.marigold))
        default: break
        }
        let para = NSMutableParagraphStyle(); para.lineBreakMode = .byTruncatingTail
        out.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: out.length))
        return out
    }

    static func relative(_ d: Date, now: Date) -> String {
        let s = max(0, Int(now.timeIntervalSince(d)))
        if s < 60 { return "now" }
        if s < 3600 { return "\(s / 60)m" }
        if s < 86400 { return "\(s / 3600)h" }
        if s < 86400 * 30 { return "\(s / 86400)d" }
        return "\(s / (86400 * 30))mo"
    }
}

/// A vertical list of card rows in a scroll view, with single selection.
@MainActor final class ReviewRowsList: NSView {
    var onSelect: ((Int?) -> Void)?
    private let scroll = NSScrollView()
    private let document = FlippedView()
    private let stack = NSStackView()
    private var rows: [ReviewRowView] = []
    private var selected: Int?

    /// `scrolls == false` lays the rows out at their natural height, for use inside a scrolling column.
    init(scrolls: Bool = true) {
        super.init(frame: .zero)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 1
        stack.translatesAutoresizingMaskIntoConstraints = false
        if scrolls {
            document.translatesAutoresizingMaskIntoConstraints = false
            document.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 2),
                stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
                stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -2),
            ])
            scroll.documentView = document
            scroll.hasVerticalScroller = true
            scroll.drawsBackground = false
            scroll.translatesAutoresizingMaskIntoConstraints = false
            addSubview(scroll)
            NSLayoutConstraint.activate([
                scroll.topAnchor.constraint(equalTo: topAnchor),
                scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
                scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
                scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
                document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
                document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
                document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            ])
        } else {
            addSubview(stack)
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: topAnchor, constant: 2),
                stack.leadingAnchor.constraint(equalTo: leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: trailingAnchor),
                stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            ])
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    var rowCount: Int { rows.count }
    var rowViewsForTesting: [NSView] { rows }

    func setRows(_ newRows: [ReviewRowView]) {
        rows = newRows
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (index, row) in newRows.enumerated() {
            row.onClick = { [weak self] in self?.select(index) }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        selected = nil
    }

    func select(_ index: Int?) {
        selected = index
        for (i, row) in rows.enumerated() { row.isSelected = i == index }
        onSelect?(index)
    }
}
