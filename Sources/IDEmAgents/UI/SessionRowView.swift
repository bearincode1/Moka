import AppKit
import IDEmCore

public enum SessionFormat {
    static func statusText(_ s: SessionStatus) -> String {
        switch s {
        case .starting: return "Starting…"
        case .working: return "Working"
        case .needsApproval: return "Needs approval"
        case .needsInput: return "Needs input"
        case .idle: return "Idle"
        case .doneUnreviewed: return "Ready for review"
        case .done: return "Done"
        case .failed: return "Failed"
        }
    }

    static func relative(_ d: Date, now: Date = Date()) -> String {
        let s = max(0, Int(now.timeIntervalSince(d)))
        if s < 60 { return "now" }
        if s < 3600 { return "\(s / 60)m" }
        if s < 86400 { return "\(s / 3600)h" }
        if s < 86400 * 30 { return "\(s / 86400)d" }
        return "\(s / (86400 * 30))mo"
    }

    static func diffText(_ d: DiffStat) -> String { "+\(d.added) −\(d.removed)" }

    /// 1,076 (thousands separators, locale independent).
    public static func grouped(_ n: Int) -> String {
        let s = String(abs(n))
        var out = ""
        for (i, c) in s.reversed().enumerated() { if i > 0, i % 3 == 0 { out.append(",") }; out.append(c) }
        return (n < 0 ? "-" : "") + String(out.reversed())
    }

    /// `$0.14`; sub-cent amounts keep a third decimal.
    static func cost(_ usd: Double) -> String {
        usd > 0 && usd < 0.01 ? String(format: "$%.3f", usd) : String(format: "$%.2f", usd)
    }

    static func subtitle(_ r: AgentSessionRecord, agent: String) -> String {
        var s = "\(agent) · \(statusText(r.status)) · \(relative(r.lastActivity))"
        if let origin = r.taskOrigin { s += " · \(origin.key)" }
        if let d = r.diffStat, d.added + d.removed > 0 { s += " · " + diffText(d) }
        return s
    }

    /// The tool-call title shown next to Allow/Deny: whitespace collapsed, truncated; nil when there is nothing to show.
    public static func permissionTitle(_ raw: String, limit: Int = 100) -> String? {
        let t = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !t.isEmpty else { return nil }
        return t.count > limit ? String(t.prefix(limit - 1)) + "…" : t
    }

    /// Second line of a row: the pending tool call while a permission waits, otherwise "Agent · Status · 2m".
    static func rowSubtitle(_ r: AgentSessionRecord, agent: String, permissionTitle: String?) -> String {
        if let t = permissionTitle.flatMap({ Self.permissionTitle($0) }) { return "Allow: " + t }
        return subtitle(r, agent: agent)
    }

    static func symbol(_ name: String) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
    }
}

/// A label that always stays on one line and truncates its tail.
@MainActor func oneLineLabel(size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
    let l = NSTextField(labelWithString: "")
    l.font = .systemFont(ofSize: size, weight: weight)
    l.textColor = color
    l.lineBreakMode = .byTruncatingTail
    l.maximumNumberOfLines = 1
    l.usesSingleLineMode = true
    l.cell?.truncatesLastVisibleLine = true
    l.translatesAutoresizingMaskIntoConstraints = false
    l.setContentCompressionResistancePriority(.init(100), for: .horizontal)
    l.setContentHuggingPriority(.init(100), for: .horizontal)
    return l
}

/// Small filled circle (unread marker).
final class DotView: NSView {
    override var isFlipped: Bool { true }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) { ChromeTheme.current(for: self).accent.setFill(); NSBezierPath(ovalIn: bounds).fill() }
}

/// Rounded accent pill ("Needs you").
final class BadgeView: NSView {
    let label = NSTextField(labelWithString: "")
    init(text: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = UI.Radius.large
        label.stringValue = text
        label.font = .systemFont(ofSize: UI.Font.caption, weight: .semibold)
        label.textColor = .white
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7), label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            label.centerYAnchor.constraint(equalTo: centerYAnchor), heightAnchor.constraint(equalToConstant: 16),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); refresh() }
    private func refresh() { layer?.backgroundColor = ChromeTheme.current(for: self).accent.cgColor }
}

/// One session in the sidebar: a coloured provider tile, the title with its branch dimmed on the line under it, then
/// right-aligned diff stat (`+1,076 −330` in green / red), cost (when known) and relative age. A spinner / "Needs you" pill
/// replace the diff while the agent works or waits, and inline Allow / Deny appear on a third line while it waits for
/// approval. A chevron before the tile expands the session's changed files.
@MainActor final class SessionRowView: NSView {
    nonisolated static let baseHeight: CGFloat = 44
    nonisolated static let approvalHeight: CGFloat = 92

    var onAnswer: ((_ permission: UUID, _ option: String) -> Void)?
    var onToggle: (() -> Void)?
    private let chevron = NSButton()
    private let icon = ProviderBadge(size: 22)
    private let title = oneLineLabel(size: 13)
    private let branch = oneLineLabel(size: UI.Font.caption, color: TX.dim)
    private let diff = oneLineLabel(size: 11)
    private let cost = oneLineLabel(size: 11, color: TX.dim)
    private let age = oneLineLabel(size: 11, color: TX.dim)
    private let subtitle = oneLineLabel(size: 11, color: .secondaryLabelColor)
    private let spinner = NSProgressIndicator()
    private let badge = BadgeView(text: "Needs you")
    private let dot = DotView()
    private let buttons = NSStackView()
    private let trailing = NSStackView()
    private var permission: (id: UUID, allow: String?, reject: String?, title: String)?
    private var allowButton: FlatButton?
    private var denyButton: FlatButton?

    init() {
        super.init(frame: .zero)
        chevron.isBordered = false
        chevron.imagePosition = .imageOnly
        chevron.target = self; chevron.action = #selector(toggleTapped)
        chevron.translatesAutoresizingMaskIntoConstraints = false
        chevron.toolTip = "Show changed files"
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        dot.translatesAutoresizingMaskIntoConstraints = false
        buttons.orientation = .horizontal
        buttons.spacing = 6
        buttons.translatesAutoresizingMaskIntoConstraints = false
        for l in [diff, cost, age] {
            l.alignment = .right
            l.setContentHuggingPriority(.required, for: .horizontal)
            l.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        trailing.orientation = .horizontal; trailing.spacing = 8; trailing.alignment = .centerY
        trailing.translatesAutoresizingMaskIntoConstraints = false
        trailing.setContentCompressionResistancePriority(.required, for: .horizontal)
        trailing.setContentHuggingPriority(.required, for: .horizontal)
        for v in [spinner, badge, diff, cost, age] as [NSView] { trailing.addArrangedSubview(v) }
        for v in [chevron, icon, title, branch, subtitle, dot, trailing, buttons] as [NSView] { addSubview(v) }
        let mid = Self.baseHeight / 2
        NSLayoutConstraint.activate([
            chevron.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12), chevron.widthAnchor.constraint(equalToConstant: 12),
            chevron.heightAnchor.constraint(equalToConstant: 18), chevron.centerYAnchor.constraint(equalTo: topAnchor, constant: mid),
            icon.leadingAnchor.constraint(equalTo: chevron.trailingAnchor, constant: 4), icon.centerYAnchor.constraint(equalTo: chevron.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 7), dot.heightAnchor.constraint(equalToConstant: 7),
            dot.trailingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 2), dot.topAnchor.constraint(equalTo: icon.topAnchor, constant: -2),
            spinner.widthAnchor.constraint(equalToConstant: 14), spinner.heightAnchor.constraint(equalToConstant: 14),
            badge.heightAnchor.constraint(equalToConstant: 16),
            trailing.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16), trailing.centerYAnchor.constraint(equalTo: chevron.centerYAnchor),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10), title.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            title.trailingAnchor.constraint(lessThanOrEqualTo: trailing.leadingAnchor, constant: -8),
            branch.leadingAnchor.constraint(equalTo: title.leadingAnchor), branch.trailingAnchor.constraint(lessThanOrEqualTo: trailing.leadingAnchor, constant: -8),
            branch.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 1),
            subtitle.leadingAnchor.constraint(equalTo: title.leadingAnchor), subtitle.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            subtitle.topAnchor.constraint(equalTo: branch.bottomAnchor, constant: 4),
            buttons.leadingAnchor.constraint(equalTo: title.leadingAnchor), buttons.topAnchor.constraint(equalTo: subtitle.bottomAnchor, constant: 6),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ r: AgentSessionRecord, agentName: String, iconName: String, permission p: (id: UUID, allow: String?, reject: String?, title: String)?,
                   expandable: Bool = false, expanded: Bool = false, showsCost: Bool = false) {
        title.attributedStringValue = NSAttributedString(string: r.title, attributes: [
            .font: NSFont.systemFont(ofSize: UI.Font.base, weight: r.unread ? .semibold : .regular),
            .foregroundColor: r.status == .done ? TX.secondary : TX.text])
        branch.stringValue = Self.shortBranch(r.branch)
        branch.isHidden = r.branch.isEmpty
        icon.profileID = r.profileID
        icon.symbol = iconName
        icon.muted = r.status == .done
        let working = r.status == .working || r.status == .starting
        let needs = r.status.needsUser
        if working { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        spinner.isHidden = !working
        badge.isHidden = !needs
        dot.isHidden = !r.unread
        chevron.isHidden = !expandable
        chevron.image = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold))
        chevron.contentTintColor = .secondaryLabelColor
        // Diff: replaced by the pill while waiting, hidden when there is no change.
        if let d = r.diffStat, d.added + d.removed > 0 {
            diff.attributedStringValue = Self.diffString(d)
        } else {
            diff.stringValue = ""
        }
        diff.isHidden = needs || diff.stringValue.isEmpty
        cost.isHidden = !showsCost || r.costUSD == nil
        cost.stringValue = r.costUSD.map { SessionFormat.cost($0) } ?? ""
        let rel = SessionFormat.relative(r.lastActivity)
        age.stringValue = rel == "now" ? rel : rel + " ago"
        age.isHidden = working
        permission = r.status == .needsApproval ? p : nil
        subtitle.stringValue = permission == nil ? "" : SessionFormat.rowSubtitle(r, agent: agentName, permissionTitle: permission?.title)
        subtitle.isHidden = permission == nil
        buttons.arrangedSubviews.forEach { buttons.removeArrangedSubview($0); $0.removeFromSuperview() }
        allowButton = nil; denyButton = nil
        if let perm = permission {
            let a = FlatButton(title: "Allow", style: .primary, size: .small, target: self, action: #selector(allow))
            let d = FlatButton(title: "Deny", style: .secondary, size: .small, target: self, action: #selector(deny))
            a.isEnabled = perm.allow != nil; d.isEnabled = perm.reject != nil
            allowButton = a; denyButton = d
            buttons.addArrangedSubview(a); buttons.addArrangedSubview(d)
        }
        buttons.isHidden = permission == nil
        toolTip = "\(r.title)\n\(SessionFormat.subtitle(r, agent: agentName))\n\(r.branch)"
        needsLayout = true
    }

    /// `agent/fix-login-form` → `fix-login-form`: the agent prefix is the same on every row.
    static func shortBranch(_ b: String) -> String { b.hasPrefix("agent/") ? String(b.dropFirst(6)) : b }

    /// `+1,076 −330` with the added count green and the removed count red.
    static func diffString(_ d: DiffStat) -> NSAttributedString {
        let f = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        let s = NSMutableAttributedString(string: "+" + SessionFormat.grouped(d.added), attributes: [.font: f, .foregroundColor: TX.added])
        s.append(NSAttributedString(string: " ", attributes: [.font: f]))
        s.append(NSAttributedString(string: "−" + SessionFormat.grouped(d.removed), attributes: [.font: f, .foregroundColor: TX.deleted]))
        return s
    }

    var diffText: String { diff.stringValue }
    var ageText: String { age.stringValue }
    var costText: String { cost.stringValue }
    var titleText: String { title.stringValue }
    var branchText: String { branch.stringValue }
    /// The view is not flipped, so a smaller y is lower on screen.
    var branchIsUnderTitle: Bool { branch.frame.midY < title.frame.midY }
    /// The row heights are fixed, so every visible line has to fit inside them.
    var contentFitsHeight: Bool {
        let shown = subviews.filter { !$0.isHidden }
        return !shown.isEmpty && shown.allSatisfy { $0.frame.minY >= -0.5 && $0.frame.maxY <= bounds.maxY + 0.5 }
    }

    @objc private func toggleTapped() { onToggle?() }
    @objc private func allow() { if let p = permission, let o = p.allow { onAnswer?(p.id, o) } }
    @objc private func deny() { if let p = permission, let o = p.reject { onAnswer?(p.id, o) } }
}

/// Rounded accent square behind a project's initials.
final class AccentChip: NSView {
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        ChromeTheme.current(for: self).accent.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: UI.Radius.medium, yRadius: UI.Radius.medium).fill()
    }
}
