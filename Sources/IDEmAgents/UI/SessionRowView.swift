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
        return "\(s / 86400)d"
    }

    static func diffText(_ d: DiffStat) -> String { "+\(d.added) −\(d.removed)" }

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
        layer?.cornerRadius = 8
        label.stringValue = text
        label.font = .systemFont(ofSize: 10, weight: .semibold)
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

/// One session in the list: icon, one-line title, "Agent · Status · 2m" subtitle, trailing spinner / badge, unread dot,
/// and inline Allow / Deny while the agent waits for approval.
@MainActor final class SessionRowView: NSView {
    nonisolated static let baseHeight: CGFloat = 44
    nonisolated static let approvalHeight: CGFloat = 78

    var onAnswer: ((_ permission: UUID, _ option: String) -> Void)?
    private let icon = NSImageView()
    private let title = oneLineLabel(size: 13)
    private let subtitle = oneLineLabel(size: 11, color: .secondaryLabelColor)
    private let spinner = NSProgressIndicator()
    private let badge = BadgeView(text: "Needs you")
    private let dot = DotView()
    private let buttons = NSStackView()
    private var permission: (id: UUID, allow: String?, reject: String?, title: String)?
    private var allowButton: FlatButton?
    private var denyButton: FlatButton?

    init() {
        super.init(frame: .zero)
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.contentTintColor = .secondaryLabelColor
        icon.symbolConfiguration = .init(pointSize: 14, weight: .regular)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        dot.translatesAutoresizingMaskIntoConstraints = false
        buttons.orientation = .horizontal
        buttons.spacing = 6
        buttons.translatesAutoresizingMaskIntoConstraints = false
        for v in [icon, title, subtitle, spinner, badge, dot, buttons] as [NSView] { addSubview(v) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16), icon.widthAnchor.constraint(equalToConstant: 20),
            icon.topAnchor.constraint(equalTo: topAnchor, constant: 7), icon.heightAnchor.constraint(equalToConstant: 20),
            dot.widthAnchor.constraint(equalToConstant: 7), dot.heightAnchor.constraint(equalToConstant: 7),
            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6), dot.centerYAnchor.constraint(equalTo: icon.centerYAnchor),

            spinner.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14), spinner.centerYAnchor.constraint(equalTo: icon.centerYAnchor),
            spinner.widthAnchor.constraint(equalToConstant: 16), spinner.heightAnchor.constraint(equalToConstant: 16),
            badge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12), badge.centerYAnchor.constraint(equalTo: icon.centerYAnchor),

            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            title.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            subtitle.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            subtitle.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 1),
            subtitle.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            buttons.leadingAnchor.constraint(equalTo: title.leadingAnchor), buttons.topAnchor.constraint(equalTo: subtitle.bottomAnchor, constant: 5),
        ])
        // The title yields to whichever trailing accessory is showing.
        titleTrailingSpinner = title.trailingAnchor.constraint(equalTo: spinner.leadingAnchor, constant: -8)
        titleTrailingBadge = title.trailingAnchor.constraint(equalTo: badge.leadingAnchor, constant: -8)
        titleTrailingEdge = title.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14)
    }
    required init?(coder: NSCoder) { fatalError() }

    private var titleTrailingSpinner: NSLayoutConstraint!
    private var titleTrailingBadge: NSLayoutConstraint!
    private var titleTrailingEdge: NSLayoutConstraint!

    func configure(_ r: AgentSessionRecord, agentName: String, iconName: String, permission p: (id: UUID, allow: String?, reject: String?, title: String)?) {
        title.stringValue = r.title
        icon.image = ProviderArtwork.image(profileID: r.profileID, symbol: iconName)
        let working = r.status == .working || r.status == .starting
        let needs = r.status.needsUser
        if working { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        badge.isHidden = !needs
        dot.isHidden = !r.unread
        titleTrailingSpinner.isActive = working
        titleTrailingBadge.isActive = needs
        titleTrailingEdge.isActive = !working && !needs
        permission = r.status == .needsApproval ? p : nil
        subtitle.stringValue = SessionFormat.rowSubtitle(r, agent: agentName, permissionTitle: permission?.title)
        buttons.arrangedSubviews.forEach { buttons.removeArrangedSubview($0); $0.removeFromSuperview() }
        allowButton = nil; denyButton = nil
        if let perm = permission {
            let a = FlatButton(title: "Allow", style: .primary, target: self, action: #selector(allow))
            let d = FlatButton(title: "Deny", style: .secondary, target: self, action: #selector(deny))
            a.isEnabled = perm.allow != nil; d.isEnabled = perm.reject != nil
            allowButton = a; denyButton = d
            buttons.addArrangedSubview(a); buttons.addArrangedSubview(d)
        }
        buttons.isHidden = permission == nil
        toolTip = r.title
        needsLayout = true
    }

    @objc private func allow() { if let p = permission, let o = p.allow { onAnswer?(p.id, o) } }
    @objc private func deny() { if let p = permission, let o = p.reject { onAnswer?(p.id, o) } }
}
