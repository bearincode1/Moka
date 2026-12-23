import AppKit
import MokaCore

public enum SessionFormat {
    static func statusText(_ s: SessionStatus) -> String {
        switch s {
        case .starting: return "Starting…"
        case .working: return "Working"
        case .needsApproval: return "Needs approval"
        case .asking, .needsInput: return "Needs input"
        case .idle: return "Idle"
        case .doneUnreviewed: return "Ready for review"
        case .done: return "Done"
        case .failed: return "Failed"
        }
    }

    /// Where the session's pull/merge request stands ("In review", "Merged", "Closed"); nil without one, or while the
    /// agent is working again (its own status says more then).
    static func phaseText(_ r: AgentSessionRecord) -> String? {
        guard !r.status.isActive, let phase = r.reviewPhase else { return nil }
        switch phase {
        case .inReview:
            if r.pr?.specDraft == true { return "Spec in review" }
            if r.pr?.attention != nil { return "Needs you" }
            if r.pr?.round?.phase == .ready { return "Fixes ready" }
            return "In review"
        case .merged: return "Merged"
        case .closed: return "Closed"
        }
    }

    /// The status a row or tab shows: the review phase when there is one, else the session's own status.
    static func displayStatus(_ r: AgentSessionRecord) -> String { waitText(r) ?? phaseText(r) ?? statusText(r.status) }

    /// "Waits until 9:31": the session goes on by itself once the usage limit resets.
    static func waitText(_ r: AgentSessionRecord) -> String? {
        guard r.status == .starting, let until = r.waitsUntil else { return nil }
        return "Waits until " + until.formatted(date: .omitted, time: .shortened)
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
    /// "950", "12k", "1.2M"
    static func compact(_ n: Int) -> String {
        switch n {
        case ..<1000: return "\(n)"
        case ..<999_500: return "\(Int((Double(n) / 1000).rounded()))k"
        default: return String(format: "%.1fM", Double(n) / 1_000_000)
        }
    }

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
        var s = "\(agent) · \(displayStatus(r)) · \(relative(r.lastActivity))"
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
@MainActor func oneLineLabel(size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = UI.text) -> NSTextField {
    let l = NSTextField(labelWithString: "")
    l.font = UI.Font.ui(size, weight)
    l.textColor = color
    l.lineBreakMode = .byTruncatingTail
    l.maximumNumberOfLines = 1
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

/// One session in the sidebar, Folio style: the agent's badge, then three lines — the title (UI 14 medium) with its mono
/// age on the right, "Agent · where" with the diff, and the activity: the steaming cup while the agent works, a still state
/// icon otherwise, and the "Needs you" stamp when it waits. Inline Allow / Deny add a fourth line while it waits for
/// approval. A chevron before the badge expands the session's changed files.
@MainActor final class SessionRowView: NSView {
    /// A 72-pt row inside 4 pt of air above and below. The approval row adds the Allow / Deny line.
    nonisolated static let baseHeight: CGFloat = 80
    nonisolated static let approvalHeight: CGFloat = 114
    nonisolated static func height(approval: Bool) -> CGFloat { approval ? approvalHeight : baseHeight }

    /// The look of a row: radius 7, padding 10 (vertical) × 12 (horizontal); only the selected row has a fill, the
    /// selection wash, marked by a 3-pt accent bar on its leading edge.
    struct CardStyle: Equatable {
        let radius: CGFloat, paddingV: CGFloat, paddingH: CGFloat, fillsBackground: Bool, barWidth: CGFloat
    }
    static func cardStyle(selected: Bool) -> CardStyle {
        CardStyle(radius: UI.Radius.medium, paddingV: 10, paddingH: 12, fillsBackground: selected, barWidth: selected ? 3 : 0)
    }
    /// Idle sessions beyond the 3rd most recent of their group fade to .62, beyond the 6th to .40. Only idle, unselected rows fade.
    static func fadeAlpha(status: SessionStatus, idleIndex: Int?, selected: Bool) -> CGFloat {
        guard status == .idle, !selected, let i = idleIndex else { return 1 }
        return i >= 6 ? 0.40 : (i >= 3 ? 0.62 : 1)
    }

    var onAnswer: ((_ permission: UUID, _ option: String) -> Void)?
    var onToggle: (() -> Void)?
    private let chevron = NSButton()
    private let title = oneLineLabel(size: 14)
    private let diff = oneLineLabel(size: 12)
    private let cost = oneLineLabel(size: 12)
    private let time = oneLineLabel(size: 12)
    private let agentLine = oneLineLabel(size: 12.5)
    private let activityLine = oneLineLabel(size: 12.5)
    /// The tool that started the session (Flows, Workflows), shown only for sessions not started here.
    private let sourceIcon = NSImageView()
    private var whereText: String?
    /// The steaming cup (14 pt) while the agent works.
    private let spinner = MokaLoadingView()
    private let stateIcon = NSImageView()
    private let badge = StatusStamp(text: "Needs you")
    private let dot = DotView()
    private let buttons = NSStackView()
    private let meta2 = NSStackView()
    private let meta3 = NSStackView()
    private var sessionBadge: SessionBadgeView?
    private var badgeConstraints: [NSLayoutConstraint] = []
    private var badgeLeading: NSLayoutConstraint?
    private var badgeInset: CGFloat = 20
    private var permission: (id: UUID, allow: String?, reject: String?, title: String)?
    private var allowButton: FolioButton?
    private var denyButton: FolioButton?
    private var status: SessionStatus = .idle
    private var idleIndex: Int?
    private var lastConfigure: (() -> Void)?
    private var themeObserver: NSObjectProtocol?
    /// Set by the row view that hosts this cell; a selected row never fades.
    var selected = false { didSet { if selected != oldValue { applyFade() } } }

    init() {
        super.init(frame: .zero)
        chevron.isBordered = false
        chevron.imagePosition = .imageOnly
        chevron.target = self; chevron.action = #selector(toggleTapped)
        chevron.translatesAutoresizingMaskIntoConstraints = false
        chevron.toolTip = "Show changed files"
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        dot.translatesAutoresizingMaskIntoConstraints = false
        buttons.orientation = .horizontal
        buttons.spacing = 6
        buttons.translatesAutoresizingMaskIntoConstraints = false
        for l in [diff, cost, time] {
            l.alignment = .right
            l.setContentHuggingPriority(.required, for: .horizontal)
            l.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        for m in [meta2, meta3] {
            m.orientation = .horizontal; m.spacing = 6; m.alignment = .centerY
            m.translatesAutoresizingMaskIntoConstraints = false
            m.setContentCompressionResistancePriority(.required, for: .horizontal)
            m.setContentHuggingPriority(.required, for: .horizontal)
        }
        meta2.addArrangedSubview(diff)
        for v in [badge, cost] as [NSView] { meta3.addArrangedSubview(v) }
        sourceIcon.translatesAutoresizingMaskIntoConstraints = false
        sourceIcon.isHidden = true
        stateIcon.translatesAutoresizingMaskIntoConstraints = false
        stateIcon.imageScaling = .scaleProportionallyUpOrDown
        stateIcon.setAccessibilityElement(false)   // the label beside it says the same
        for v in [chevron, title, time, agentLine, activityLine, meta2, meta3, dot, buttons, sourceIcon, spinner, stateIcon] as [NSView] { addSubview(v) }
        let right = -(8 + Self.cardStyle(selected: false).paddingH)
        let top = 4 + Self.cardStyle(selected: false).paddingV
        NSLayoutConstraint.activate([
            chevron.widthAnchor.constraint(equalToConstant: 12), chevron.heightAnchor.constraint(equalToConstant: 18),
            dot.widthAnchor.constraint(equalToConstant: 7), dot.heightAnchor.constraint(equalToConstant: 7),
            spinner.widthAnchor.constraint(equalToConstant: 14), spinner.heightAnchor.constraint(equalToConstant: 14),
            sourceIcon.widthAnchor.constraint(equalToConstant: 12), sourceIcon.heightAnchor.constraint(equalToConstant: 12),
            chevron.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10), chevron.centerYAnchor.constraint(equalTo: topAnchor, constant: 38),
            time.trailingAnchor.constraint(equalTo: trailingAnchor, constant: right), time.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor),
            title.topAnchor.constraint(equalTo: topAnchor, constant: top),
            title.trailingAnchor.constraint(lessThanOrEqualTo: time.leadingAnchor, constant: -8),
            agentLine.leadingAnchor.constraint(equalTo: title.leadingAnchor), agentLine.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2),
            sourceIcon.leadingAnchor.constraint(equalTo: agentLine.trailingAnchor, constant: 5), sourceIcon.centerYAnchor.constraint(equalTo: agentLine.centerYAnchor),
            agentLine.trailingAnchor.constraint(lessThanOrEqualTo: meta2.leadingAnchor, constant: -8),
            meta2.trailingAnchor.constraint(equalTo: time.trailingAnchor), meta2.centerYAnchor.constraint(equalTo: agentLine.centerYAnchor),
            activityLine.topAnchor.constraint(equalTo: agentLine.bottomAnchor, constant: 2),
            activityLine.trailingAnchor.constraint(lessThanOrEqualTo: meta3.leadingAnchor, constant: -8),
            meta3.trailingAnchor.constraint(equalTo: time.trailingAnchor), meta3.centerYAnchor.constraint(equalTo: activityLine.centerYAnchor),
            buttons.leadingAnchor.constraint(equalTo: title.leadingAnchor), buttons.topAnchor.constraint(equalTo: activityLine.bottomAnchor, constant: 6),
            // The third line opens with a 14 pt slot: the cup while the session works, a still state icon otherwise (or
            // nothing); the text always follows the slot so the labels line up across rows.
            spinner.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            spinner.centerYAnchor.constraint(equalTo: activityLine.centerYAnchor),
            activityLine.leadingAnchor.constraint(equalTo: spinner.trailingAnchor, constant: 5),
            stateIcon.leadingAnchor.constraint(equalTo: spinner.leadingAnchor), stateIcon.centerYAnchor.constraint(equalTo: spinner.centerYAnchor),
            stateIcon.widthAnchor.constraint(equalToConstant: SessionStateIcon.side), stateIcon.heightAnchor.constraint(equalToConstant: SessionStateIcon.side),
        ])
        themeObserver = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.lastConfigure?() }
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) } }

    func configure(_ r: AgentSessionRecord, agentName: String, iconName: String, permission p: (id: UUID, allow: String?, reject: String?, title: String)?,
                   expandable: Bool = false, expanded: Bool = false, showsCost: Bool = false,
                   flowStep: String? = nil, activity: String? = nil, idleIndex: Int? = nil,
                   whereText: String? = nil, source: SessionOrigin = .agents) {
        lastConfigure = { [weak self] in
            self?.configure(r, agentName: agentName, iconName: iconName, permission: p, expandable: expandable, expanded: expanded,
                            showsCost: showsCost, flowStep: flowStep, activity: activity, idleIndex: idleIndex,
                            whereText: whereText, source: source)
        }
        let chrome = ChromeTheme.current(for: self)
        self.whereText = whereText
        // Where it works: "here" (the current checkout) or "wt" (its own worktree); the full branch is in the tooltip.
        branchText = whereText ?? Self.shortBranch(r.branch)
        sourceIcon.image = source == .agents ? nil : SessionFormat.symbol(source.sectionSymbol)
        sourceIcon.toolTip = source == .agents ? nil : source.sectionHint
        sourceIcon.isHidden = source == .agents
        sourceIcon.contentTintColor = chrome.mutedText
        status = r.status
        self.idleIndex = idleIndex
        let working = r.status == .working
        let needs = r.status.needsUser
        // Only a working session steams: one that is still starting shows nothing in the slot.
        if working { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        spinner.isHidden = !working
        badge.isHidden = !needs
        dot.isHidden = !r.unread
        chevron.isHidden = !expandable
        chevron.image = FolioAgent.icon(expanded ? "down" : "next", size: 10)
        chevron.contentTintColor = chrome.mutedText
        // Diff: hidden while the session waits for the user (the stamp says more) and when there is no change.
        if let d = r.diffStat, d.added + d.removed > 0 {
            diff.attributedStringValue = Self.diffString(d, chrome)
        } else {
            diff.stringValue = ""
        }
        diff.isHidden = needs || diff.stringValue.isEmpty
        cost.isHidden = !showsCost || r.costUSD == nil
        cost.stringValue = r.costUSD.map { SessionFormat.cost($0) } ?? ""
        cost.font = UI.Font.monoUI(12); cost.textColor = chrome.mutedText
        permission = r.status == .needsApproval ? p : nil
        buttons.arrangedSubviews.forEach { buttons.removeArrangedSubview($0); $0.removeFromSuperview() }
        allowButton = nil; denyButton = nil
        if let perm = permission {
            let a = FolioButton(.primary, title: "Allow", compact: true, target: self, action: #selector(allow))
            let d = FolioButton(.secondary, title: "Deny", compact: true, target: self, action: #selector(deny))
            a.isEnabled = perm.allow != nil; d.isEnabled = perm.reject != nil
            allowButton = a; denyButton = d
            buttons.addArrangedSubview(a); buttons.addArrangedSubview(d)
        }
        buttons.isHidden = permission == nil
        toolTip = "\(r.title)\n\(SessionFormat.subtitle(r, agent: agentName))" + (r.branch.isEmpty ? "" : "\n\(r.branch)")

        let para = NSMutableParagraphStyle(); para.lineBreakMode = .byTruncatingTail
        title.attributedStringValue = NSAttributedString(string: r.title, attributes: [
            .font: UI.Font.ui(14, r.unread ? .semibold : .medium), .paragraphStyle: para,
            .foregroundColor: r.status == .done ? chrome.secondaryText : chrome.text])
        time.font = UI.Font.monoUI(12); time.textColor = chrome.mutedText
        time.stringValue = SessionFormat.relative(r.lastActivity)
        agentLine.font = UI.Font.ui(12.5); agentLine.textColor = chrome.secondaryText
        // An empty `whereText` is a conversation, which works nowhere in particular.
        agentLine.stringValue = ([agentName, whereText ?? flowStep ?? "direct"] + (whereText != nil ? [flowStep].compactMap { $0 } : []))
            .filter { !$0.isEmpty }.joined(separator: " · ")
        let label = SessionFormat.waitText(r) ?? SessionFormat.phaseText(r) ?? RoastWording.label(for: r.status, today: SessionFormat.statusText(r.status))
        activityLine.font = UI.Font.ui(12.5)
        if permission != nil {
            activityLine.stringValue = SessionFormat.rowSubtitle(r, agent: agentName, permissionTitle: permission?.title)
            activityLine.textColor = chrome.secondaryText
        } else if working {
            activityLine.stringValue = SessionFormat.waitText(r) ?? activity.flatMap { $0.isEmpty ? nil : $0 } ?? label
            activityLine.textColor = chrome.accent
        } else {
            activityLine.stringValue = label
            activityLine.textColor = chrome.secondaryText
        }
        stateIcon.image = SessionStateIcon.image(for: r)
        stateIcon.isHidden = stateIcon.image == nil
        stateIcon.contentTintColor = chrome.secondaryText
        installBadge(provider: r.profileID, symbol: iconName)
        sessionBadge?.status = r.status
        badgeInset = expandable ? 26 : 20
        badgeLeading?.constant = badgeInset
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("\(r.title), \(agentName), \(label)")
        applyFade()
        needsLayout = true
    }

    private func installBadge(provider: String, symbol: String) {
        if let b = sessionBadge, b.provider == provider, b.symbol == symbol { return }
        NSLayoutConstraint.deactivate(badgeConstraints)
        sessionBadge?.removeFromSuperview()
        let b = SessionBadgeView(provider: provider, status: status, diameter: 28, symbol: symbol)
        addSubview(b)
        sessionBadge = b
        let lead = b.leadingAnchor.constraint(equalTo: leadingAnchor, constant: badgeInset)
        badgeLeading = lead
        badgeConstraints = [
            lead, b.centerYAnchor.constraint(equalTo: topAnchor, constant: 38),
            title.leadingAnchor.constraint(equalTo: b.trailingAnchor, constant: 10),
            dot.trailingAnchor.constraint(equalTo: b.trailingAnchor, constant: 2), dot.topAnchor.constraint(equalTo: b.topAnchor, constant: -2),
        ]
        NSLayoutConstraint.activate(badgeConstraints)
    }

    private func applyFade() {
        alphaValue = Self.fadeAlpha(status: status, idleIndex: idleIndex, selected: selected)
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); lastConfigure?() }
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if let row = superview as? PillRowView { selected = row.isSelected }
    }

    /// The visible text lines of the row, top to bottom.
    var lineTexts: [String] { [title, agentLine, activityLine].filter { !$0.isHidden }.map(\.stringValue) }
    var timeText: String { time.stringValue }
    var titleFrame: NSRect { title.frame }
    var timeFrame: NSRect { time.frame }
    /// Alignment rects (what layout anchors use; a label's frame is 2 pt wider on each side).
    var activityFrame: NSRect { activityLine.alignmentRect(forFrame: activityLine.frame) }
    var titleAlignmentFrame: NSRect { title.alignmentRect(forFrame: title.frame) }
    /// The loading indicator's frame in the row's own coordinates.
    var spinnerFrame: NSRect { spinner.superview.map { convert(spinner.frame, from: $0) } ?? .zero }
    var activityTextColor: NSColor? { activityLine.textColor }
    var stateIconShown: Bool { stateIcon.superview != nil && !stateIcon.isHidden && stateIcon.image != nil }
    var stateIconFrame: NSRect { stateIcon.frame }
    var stateIconTint: NSColor? { stateIcon.contentTintColor }
    var loadingIndicatorRunning: Bool { spinner.isAnimating }
    var stampShownForTesting: Bool { !badge.isHidden }

    /// `agent/fix-login-form` → `fix-login-form`: the agent prefix is the same on every row.
    static func shortBranch(_ b: String) -> String { b.hasPrefix("agent/") ? String(b.dropFirst(6)) : b }

    /// `+1,076 −330`, mono, the added count in meadow and the removed count in poppy.
    static func diffString(_ d: DiffStat, _ chrome: ChromeTheme? = nil) -> NSAttributedString {
        let f = UI.Font.monoUI(12)
        let added = chrome?.meadow ?? TX.added, removed = chrome?.poppy ?? TX.deleted
        let s = NSMutableAttributedString(string: "+" + SessionFormat.grouped(d.added), attributes: [.font: f, .foregroundColor: added])
        s.append(NSAttributedString(string: " ", attributes: [.font: f]))
        s.append(NSAttributedString(string: "−" + SessionFormat.grouped(d.removed), attributes: [.font: f, .foregroundColor: removed]))
        return s
    }

    var diffText: String { diff.stringValue }
    var costText: String { cost.stringValue }
    var titleText: String { title.stringValue }
    var whereTextForTesting: String? { whereText }
    /// Where the session works, as the agent line names it ("here", "wt", or the short branch).
    private(set) var branchText = ""
    var sourceBadgeVisibleForTesting: Bool { !sourceIcon.isHidden }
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
