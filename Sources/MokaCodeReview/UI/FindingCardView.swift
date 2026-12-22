import AppKit
import MokaCore

/// One finding, in the brief and under its line in the editor: a "● title" row with its tags and "└ file:line", and,
/// opened, the comment, the code it is about, the suggested next step and the decisions (Accept, Edit, Reject).
@MainActor final class FindingBlockView: NSView {
    var onStatus: ((FindingStatus) -> Void)?
    var onEdit: (() -> Void)?
    var onOpen: (() -> Void)?
    /// The card was opened or closed (the brief remembers it).
    var onToggle: ((Bool) -> Void)?

    let finding: ReviewFinding
    private(set) var isExpanded: Bool
    private let collapsible: Bool
    private let readOnly: Bool
    private let snippet: [CodeSnippetView.Line]
    private let showsLocation: Bool
    private let wrapWidth: CGFloat?
    private let canOpen: Bool
    private let openTip: String
    private let canEdit: Bool
    /// Shows Accept/Restore, Edit… and Dismiss; off where no one records the decisions (workflow reviews).
    private let showsDecisions: Bool
    private let stack = NSStackView()
    private var body: NSView?
    private var hovering = false { didSet { needsDisplay = true } }

    /// `wrapWidth`: a fixed width for hosts that size the card from its fitting size (the editor).
    init(finding: ReviewFinding, snippet: [CodeSnippetView.Line] = [], expanded: Bool, collapsible: Bool = true,
                readOnly: Bool = false, showsLocation: Bool = true, wrapWidth: CGFloat? = nil, canOpen: Bool = true,
                openTip: String = "Open in Editor", canEdit: Bool = true, showsDecisions: Bool = true) {
        self.canOpen = canOpen
        self.openTip = openTip
        self.canEdit = canEdit
        self.showsDecisions = showsDecisions
        self.finding = finding; self.snippet = snippet; self.isExpanded = expanded || !collapsible
        self.collapsible = collapsible; self.readOnly = readOnly; self.showsLocation = showsLocation
        self.wrapWidth = wrapWidth
        super.init(frame: NSRect(x: 0, y: 0, width: wrapWidth ?? 400, height: 40))
        translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        if let wrapWidth { widthAnchor.constraint(equalToConstant: wrapWidth).isActive = true }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        setAccessibilityRole(.group)
        setAccessibilityLabel("\(finding.severity.displayName) finding: \(finding.heading)")
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    private var innerWidth: CGFloat? { wrapWidth.map { $0 - stack.edgeInsets.left - stack.edgeInsets.right } }

    private func add(_ v: NSView, indent: CGFloat = 0) {
        v.translatesAutoresizingMaskIntoConstraints = false
        if indent > 0 {
            let wrap = NSView(); wrap.translatesAutoresizingMaskIntoConstraints = false
            wrap.addSubview(v)
            NSLayoutConstraint.activate([
                v.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: indent), v.trailingAnchor.constraint(equalTo: wrap.trailingAnchor),
                v.topAnchor.constraint(equalTo: wrap.topAnchor), v.bottomAnchor.constraint(equalTo: wrap.bottomAnchor),
            ])
            stack.addArrangedSubview(wrap)
            wrap.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -(stack.edgeInsets.left + stack.edgeInsets.right)).isActive = true
            return
        }
        stack.addArrangedSubview(v)
        v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -(stack.edgeInsets.left + stack.edgeInsets.right)).isActive = true
    }

    private func wrap(_ text: String, font: NSFont, color: NSColor, indent: CGFloat = 0) -> WrapLabel {
        let l = WrapLabel(text, font: font, color: color)
        if let w = innerWidth { l.preferredMaxLayoutWidth = w - indent }
        return l
    }

    private static let indent: CGFloat = 18

    private func build() {
        let color = RV.severity(finding.severity)
        // ● Title ……………… [category] [status] [SEVERITY]
        let dot = lineLabel("●", font: RV.label(11), color: finding.status == .rejected ? RV.dim : color)
        dot.setContentHuggingPriority(.required, for: .horizontal)
        dot.setContentCompressionResistancePriority(.required, for: .horizontal)
        let titleText = finding.title.isEmpty ? (finding.id.hasPrefix("manual-") ? "Your comment" : finding.comment) : finding.title
        let title: NSTextField = isExpanded ? wrap(titleText, font: RV.sans(UI.Font.base, .semibold), color: RV.text, indent: 200)
                                            : lineLabel(titleText, font: RV.sans(UI.Font.base, .semibold), color: RV.text)
        if finding.status == .rejected {
            title.attributedStringValue = NSAttributedString(string: titleText, attributes: [
                .font: RV.sans(UI.Font.base, .semibold), .foregroundColor: RV.dim,
                .strikethroughStyle: NSUnderlineStyle.single.rawValue])
        }
        var tags: [NSView] = []
        if finding.category != .unknown { tags.append(TagView(finding.category.displayName.lowercased(), color: RV.secondary, filled: false, font: RV.mono(10))) }
        if finding.status != .rejected {
            if finding.history == .new { tags.append(TagView("new", color: RV.accent, filled: false, font: RV.mono(10))) }
            if finding.check == .unproven { tags.append(TagView("unproven", color: RV.dim, filled: false, font: RV.mono(10))) }
        }
        if let tag = Self.statusTag(finding.status) { tags.append(tag) }
        if !finding.id.hasPrefix("manual-") { tags.append(TagView(finding.severity.displayName, color: color)) }
        let header = NSStackView(views: [dot, title] + tags)
        header.orientation = .horizontal
        header.alignment = isExpanded ? .top : .centerY
        header.spacing = 8
        add(header)

        // └ path:line · not anchored
        if showsLocation {
            let loc = NSMutableAttributedString()
            loc.append(RV.attributed("└ ", RV.mono(11), RV.dim))
            loc.append(RV.attributed(finding.locationLabel, RV.mono(11), RV.secondary))
            if !finding.anchored { loc.append(RV.attributed("  · not on a changed line, cannot be posted", RV.label(11), RV.orange)) }
            if let error = finding.postError { loc.append(RV.attributed("  · " + error, RV.label(11), RV.red)) }
            let l = lineLabel(font: RV.mono(11)); l.attributedStringValue = loc
            l.lineBreakMode = .byTruncatingMiddle
            add(l, indent: 0)
            stack.setCustomSpacing(6, after: header)
        }

        guard isExpanded else { return }
        let content = NSStackView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 10
        content.edgeInsets = NSEdgeInsets(top: 6, left: 0, bottom: 2, right: 0)
        func put(_ v: NSView) {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        }
        if !finding.title.isEmpty || finding.id.hasPrefix("manual-") {
            put(wrap(finding.comment, font: RV.sans(UI.Font.base), color: RV.text, indent: Self.indent))
        }
        if !snippet.isEmpty { put(CodeSnippetView(lines: snippet, path: finding.file)) }
        if !finding.nextAction.isEmpty {
            let row = NSStackView(views: [lineLabel("→", font: RV.mono(UI.Font.body, bold: true), color: RV.accent),
                                          wrap(finding.nextAction, font: RV.sans(UI.Font.body), color: RV.secondary, indent: Self.indent + 20)])
            row.orientation = .horizontal; row.alignment = .firstBaseline; row.spacing = 8
            put(row)
        }
        if !finding.rationale.isEmpty, finding.rationale != finding.comment {
            put(wrap("Why: " + finding.rationale, font: RV.sans(UI.Font.caption), color: RV.dim, indent: Self.indent))
        }
        if let evidence = finding.evidence, finding.check == .confirmed {
            put(wrap("Checked against the code: " + evidence, font: RV.sans(UI.Font.caption), color: RV.dim, indent: Self.indent))
        } else if finding.check == .unproven {
            put(wrap("A second look at the code could not prove this, so it counts as less severe. Check it before you act on it.",
                     font: RV.sans(UI.Font.caption), color: RV.dim, indent: Self.indent))
        }
        if finding.history == .stillPresent {
            put(wrap("Still there since the last review.", font: RV.sans(UI.Font.caption), color: RV.orange, indent: Self.indent))
        }
        if readOnly {
            put(wrap("Reviewed on an older revision. Run the review again before posting.", font: RV.sans(UI.Font.caption), color: RV.orange, indent: Self.indent))
        }
        put(actions())
        body = content
        add(content, indent: Self.indent)
    }

    static func statusTag(_ s: FindingStatus) -> TagView? {
        switch s {
        case .pending: return nil
        case .accepted: return TagView("✓ accepted", color: RV.green, font: RV.mono(10))
        case .edited: return TagView("✎ edited", color: RV.green, font: RV.mono(10))
        case .rejected: return TagView("dismissed", color: RV.dim, font: RV.mono(10))
        case .posted: return TagView("↑ posted", color: RV.blue, font: RV.mono(10))
        case .failed: return TagView("post failed", color: RV.red, font: RV.mono(10))
        }
    }

    private func actions() -> NSView {
        let posted = finding.status == .posted
        func button(_ title: String, _ style: FolioAction, _ action: Selector, enabled: Bool) -> RoastButton {
            let b = RoastButton.folio(title, style, compact: true, target: self, action: action)
            b.isEnabled = enabled && !posted
            return b
        }
        let pending = finding.status == .pending || finding.status == .failed
        let accept = button(finding.status == .rejected ? "Restore" : "Accept", pending ? .primary : .secondary, #selector(acceptTapped),
                            enabled: finding.status != .accepted && finding.status != .edited)
        let edit = button("Edit…", .secondary, #selector(editTapped), enabled: true)
        edit.isHidden = !canEdit
        let reject = button("Dismiss", .secondary, #selector(rejectTapped), enabled: finding.status != .rejected)
        var right: [NSView] = []
        if canOpen {
            let open = FolioIconButton(symbol: "arrow.up.forward.square", tip: openTip, target: self, action: #selector(openTapped))
            right.append(open)
        }
        let copy = FolioIconButton(symbol: "doc.on.clipboard", tip: "Copy a Fix Prompt for an Agent", target: self, action: #selector(copyPrompt))
        right.append(copy)
        let spacer = NSView(); spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let decisions: [NSView] = showsDecisions ? [accept, edit, reject] : []
        let row = NSStackView(views: decisions + [spacer] + right)
        row.orientation = .horizontal
        row.spacing = 6
        row.alignment = .centerY
        return row
    }


    /// The prompt "Copy fix prompt" puts on the clipboard: where, what, and the suggested change.
    static func fixPrompt(_ f: ReviewFinding) -> String {
        var lines = ["Fix this review finding in \(f.locationLabel):", "", f.heading]
        if !f.title.isEmpty, f.comment != f.title { lines += ["", f.comment] }
        if !f.nextAction.isEmpty { lines += ["", "Suggested change: \(f.nextAction)"] }
        lines += ["", "Keep the change minimal and add or update a test if the behaviour changes."]
        return lines.joined(separator: "\n")
    }

    @objc private func acceptTapped() { onStatus?(.accepted) }
    @objc private func rejectTapped() { onStatus?(.rejected) }
    @objc private func editTapped() { onEdit?() }
    @objc private func openTapped() { onOpen?() }
    @objc private func copyPrompt() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Self.fixPrompt(finding), forType: .string)
    }

    // MARK: Look

    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        // Expanded: a raised Folio document card (radius 12, hairline) with a 3 pt severity bar on its leading edge.
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: UI.Radius.large, yRadius: UI.Radius.large)
        if isExpanded {
            t.document.setFill(); path.fill()
            t.hairline.setStroke(); path.lineWidth = 1; path.stroke()
            RV.severity(finding.severity).withAlphaComponent(finding.status == .rejected ? 0.3 : 0.9).setFill()
            NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: 3, height: bounds.height), xRadius: 1.5, yRadius: 1.5).fill()
        } else if hovering {
            t.hoverWash.setFill(); path.fill()
        }
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func mouseDown(with event: NSEvent) {
        guard collapsible else { return }
        // Only the header area toggles; clicks in the body (text, code) are left alone.
        let p = convert(event.locationInWindow, from: nil)
        if isExpanded, let body, body.convert(body.bounds, to: self).contains(p) { return }
        onToggle?(!isExpanded)
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

/// The finding cards the app puts under lines in the editor.
@MainActor public enum ReviewCards {
    /// An opened card for `finding`, `width` wide, showing the diff lines it is about when `file` is known.
    public static func inline(finding: ReviewFinding, file: ReviewDiffFile?, stale: Bool, width: CGFloat,
                              onStatus: @escaping (FindingStatus) -> Void, onEdit: @escaping () -> Void) -> NSView {
        let card = FindingBlockView(finding: finding, snippet: [], expanded: true, collapsible: false, readOnly: stale,
                                    showsLocation: false, wrapWidth: width, canOpen: false)
        card.onStatus = onStatus
        card.onEdit = onEdit
        return card
    }
}
