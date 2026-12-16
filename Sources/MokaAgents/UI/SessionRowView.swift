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
    static func displayStatus(_ r: AgentSessionRecord) -> String { phaseText(r) ?? statusText(r.status) }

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
@MainActor func oneLineLabel(size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
    let l = NSTextField(labelWithString: "")
    l.font = UI.Font.ui(size, weight)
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
        label.font = UI.Font.ui(UI.Font.caption, .semibold)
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
    private func refresh() {
        layer?.backgroundColor = ChromeTheme.current(for: self).accent.cgColor
        // Half the 16-pt height under a roast (radiusLarge is 16 there and would deform the pill); today's value otherwise.
        layer?.cornerRadius = IconCatalog.isRoast(for: self) ? 8 : UI.Radius.large
    }
}

/// One session in the sidebar: a coloured provider tile, the title with its branch dimmed on the line under it, then
/// right-aligned diff stat (`+1,076 −330` in green / red), cost (when known) and relative age. A spinner / "Needs you" pill
/// replace the diff while the agent works or waits, and inline Allow / Deny appear on a third line while it waits for
/// approval. A chevron before the tile expands the session's changed files.
@MainActor final class SessionRowView: NSView {
    nonisolated static let baseHeight: CGFloat = 44
    nonisolated static let approvalHeight: CGFloat = 92
    /// Roast cards: a 72-pt card inside 4 pt of air above and below. The approval row adds the Allow / Deny line.
    nonisolated static let roastBaseHeight: CGFloat = 80
    nonisolated static let roastApprovalHeight: CGFloat = 114
    nonisolated static func height(roast: Bool, approval: Bool) -> CGFloat {
        roast ? (approval ? roastApprovalHeight : roastBaseHeight) : (approval ? approvalHeight : baseHeight)
    }

    /// The look of a roast card: radius 16, padding 10 (vertical) × 12 (horizontal); only the selected card has a fill and a 1-px rim.
    struct CardStyle: Equatable {
        let radius: CGFloat, paddingV: CGFloat, paddingH: CGFloat, fillsBackground: Bool, rimWidth: CGFloat
    }
    static func cardStyle(selected: Bool) -> CardStyle {
        CardStyle(radius: 16, paddingV: 10, paddingH: 12, fillsBackground: selected, rimWidth: selected ? 1 : 0)
    }
    /// Idle sessions beyond the 3rd most recent of their group fade to .62, beyond the 6th to .40. Only idle, unselected rows fade.
    static func fadeAlpha(status: SessionStatus, idleIndex: Int?, selected: Bool) -> CGFloat {
        guard status == .idle, !selected, let i = idleIndex else { return 1 }
        return i >= 6 ? 0.40 : (i >= 3 ? 0.62 : 1)
    }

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
    /// The tool that started the session (Flows, Workflows), shown only for sessions not started here.
    private let sourceIcon = NSImageView()
    private var whereText: String?
    private let spinner = MokaLoadingView()
    private let badge = BadgeView(text: "Needs you")
    private let dot = DotView()
    private let buttons = NSStackView()
    private let trailing = NSStackView()
    private var permission: (id: UUID, allow: String?, reject: String?, title: String)?
    private var allowButton: FlatButton?
    private var denyButton: FlatButton?
    // Roast card (built once, shown only under a roast theme; see `setRoast`).
    private let time = oneLineLabel(size: 11)
    private let agentLine = oneLineLabel(size: 12)
    private let activityLine = oneLineLabel(size: 12)
    private let stateIcon = NSImageView()
    private let meta2 = NSStackView()
    private let meta3 = NSStackView()
    private var roastBadge: SessionBadgeView?
    private var legacyConstraints: [NSLayoutConstraint] = []
    private var roastConstraints: [NSLayoutConstraint] = []
    /// On the card the third line opens with a 14 pt slot: the loading indicator while the session works, a still
    /// state icon otherwise (or nothing), and the text always follows the slot so the labels line up across cards.
    private var roastSpinnerConstraints: [NSLayoutConstraint] = []
    private var roastBadgeConstraints: [NSLayoutConstraint] = []
    private var badgeLeading: NSLayoutConstraint?
    private var badgeInset: CGFloat = 20
    private(set) var isRoast = false
    private var status: SessionStatus = .idle
    private var idleIndex: Int?
    private var lastConfigure: (() -> Void)?
    private var themeObserver: NSObjectProtocol?
    /// Set by the row view that hosts this cell; a selected card never fades.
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
        sourceIcon.translatesAutoresizingMaskIntoConstraints = false
        sourceIcon.contentTintColor = .secondaryLabelColor
        sourceIcon.isHidden = true
        for v in [chevron, icon, title, branch, subtitle, dot, trailing, buttons, sourceIcon] as [NSView] { addSubview(v) }
        let mid = Self.baseHeight / 2
        NSLayoutConstraint.activate([
            chevron.widthAnchor.constraint(equalToConstant: 12), chevron.heightAnchor.constraint(equalToConstant: 18),
            dot.widthAnchor.constraint(equalToConstant: 7), dot.heightAnchor.constraint(equalToConstant: 7),
            spinner.widthAnchor.constraint(equalToConstant: 14), spinner.heightAnchor.constraint(equalToConstant: 14),
            badge.heightAnchor.constraint(equalToConstant: 16),
            sourceIcon.widthAnchor.constraint(equalToConstant: 12), sourceIcon.heightAnchor.constraint(equalToConstant: 12),
        ])
        legacyConstraints = [
            chevron.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12), chevron.centerYAnchor.constraint(equalTo: topAnchor, constant: mid),
            icon.leadingAnchor.constraint(equalTo: chevron.trailingAnchor, constant: 4), icon.centerYAnchor.constraint(equalTo: chevron.centerYAnchor),
            dot.trailingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 2), dot.topAnchor.constraint(equalTo: icon.topAnchor, constant: -2),
            trailing.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16), trailing.centerYAnchor.constraint(equalTo: chevron.centerYAnchor),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10), title.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            title.trailingAnchor.constraint(lessThanOrEqualTo: trailing.leadingAnchor, constant: -8),
            branch.leadingAnchor.constraint(equalTo: title.leadingAnchor), branch.trailingAnchor.constraint(lessThanOrEqualTo: trailing.leadingAnchor, constant: -8),
            branch.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 1),
            sourceIcon.leadingAnchor.constraint(equalTo: branch.trailingAnchor, constant: 5), sourceIcon.centerYAnchor.constraint(equalTo: branch.centerYAnchor),
            subtitle.leadingAnchor.constraint(equalTo: title.leadingAnchor), subtitle.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            subtitle.topAnchor.constraint(equalTo: branch.bottomAnchor, constant: 4),
            buttons.leadingAnchor.constraint(equalTo: title.leadingAnchor), buttons.topAnchor.constraint(equalTo: subtitle.bottomAnchor, constant: 6),
        ]
        NSLayoutConstraint.activate(legacyConstraints)
        buildRoastCard()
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
        self.whereText = whereText
        sourceIcon.image = source == .agents ? nil : SessionFormat.symbol(source.sectionSymbol)
        sourceIcon.toolTip = source == .agents ? nil : source.sectionHint
        sourceIcon.isHidden = source == .agents
        status = r.status
        self.idleIndex = idleIndex
        setRoast(IconCatalog.isRoast(for: self))
        title.attributedStringValue = NSAttributedString(string: r.title, attributes: [
            .font: UI.Font.ui(UI.Font.base, r.unread ? .semibold : .regular),
            .foregroundColor: r.status == .done ? TX.secondary : TX.text])
        // Where it works: "here" (the current checkout) or "wt" (its own worktree); the branch is in the tooltip.
        branch.stringValue = whereText ?? Self.shortBranch(r.branch)
        branch.toolTip = whereText == nil ? nil : r.branch
        branch.isHidden = branch.stringValue.isEmpty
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
        toolTip = "\(r.title)\n\(SessionFormat.subtitle(r, agent: agentName))" + (r.branch.isEmpty ? "" : "\n\(r.branch)")
        cost.font = UI.Font.ui(11); cost.textColor = TX.dim
        if isRoast { configureRoast(r, agentName: agentName, iconName: iconName, expandable: expandable, flowStep: flowStep, activity: activity) }
        else { setAccessibilityElement(false); setAccessibilityLabel(nil); icon.isHidden = false }
        applyFade()
        needsLayout = true
    }

    // MARK: Roast card

    private func buildRoastCard() {
        for l in [time, agentLine, activityLine] { addSubview(l) }
        time.alignment = .right
        time.setContentHuggingPriority(.required, for: .horizontal)
        time.setContentCompressionResistancePriority(.required, for: .horizontal)
        for m in [meta2, meta3] {
            m.orientation = .horizontal; m.spacing = 6; m.alignment = .centerY
            m.translatesAutoresizingMaskIntoConstraints = false
            m.setContentCompressionResistancePriority(.required, for: .horizontal)
            m.setContentHuggingPriority(.required, for: .horizontal)
            addSubview(m)
        }
        for v in [time, agentLine, activityLine, meta2, meta3] as [NSView] { v.isHidden = true }
        let right = -(8 + Self.cardStyle(selected: false).paddingH)
        let top = 4 + Self.cardStyle(selected: false).paddingV
        roastConstraints = [
            chevron.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10), chevron.centerYAnchor.constraint(equalTo: topAnchor, constant: 38),
            time.trailingAnchor.constraint(equalTo: trailingAnchor, constant: right), time.centerYAnchor.constraint(equalTo: title.centerYAnchor),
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
        ]
        stateIcon.translatesAutoresizingMaskIntoConstraints = false
        stateIcon.imageScaling = .scaleProportionallyUpOrDown
        stateIcon.setAccessibilityElement(false)   // the label beside it says the same
        themeObserver = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.lastConfigure?() }
        }
    }

    /// Switches between today's layout and the card. Safe to call repeatedly.
    private func setRoast(_ roast: Bool) {
        guard roast != isRoast else { return }
        isRoast = roast
        let moved: [NSStackView] = [trailing, meta2, meta3]
        moved.forEach { s in s.arrangedSubviews.forEach { s.removeArrangedSubview($0); $0.removeFromSuperview() } }
        if roast {
            NSLayoutConstraint.deactivate(legacyConstraints)
            NSLayoutConstraint.activate(roastConstraints)
            meta2.addArrangedSubview(diff)
            for v in [badge, cost] as [NSView] { meta3.addArrangedSubview(v) }
            addSubview(spinner); addSubview(stateIcon)
            roastSpinnerConstraints = [
                spinner.leadingAnchor.constraint(equalTo: title.leadingAnchor),
                spinner.centerYAnchor.constraint(equalTo: activityLine.centerYAnchor),
                activityLine.leadingAnchor.constraint(equalTo: spinner.trailingAnchor, constant: 5),
                stateIcon.leadingAnchor.constraint(equalTo: spinner.leadingAnchor), stateIcon.centerYAnchor.constraint(equalTo: spinner.centerYAnchor),
                stateIcon.widthAnchor.constraint(equalToConstant: SessionStateIcon.side), stateIcon.heightAnchor.constraint(equalToConstant: SessionStateIcon.side),
            ]
            NSLayoutConstraint.activate(roastSpinnerConstraints)
        } else {
            NSLayoutConstraint.deactivate(roastBadgeConstraints + roastConstraints + roastSpinnerConstraints)
            roastSpinnerConstraints = []
            stateIcon.removeFromSuperview()
            NSLayoutConstraint.activate(legacyConstraints)
            for v in [spinner, badge, diff, cost, age] as [NSView] { trailing.addArrangedSubview(v) }
            roastBadge?.removeFromSuperview(); roastBadge = nil; roastBadgeConstraints = []
            for v in [time, agentLine, activityLine, meta2, meta3] as [NSView] { v.isHidden = true }
            trailing.isHidden = false
            alphaValue = 1
        }
        needsLayout = true
    }

    private func configureRoast(_ r: AgentSessionRecord, agentName: String, iconName: String, expandable: Bool, flowStep: String?, activity: String?) {
        let chrome = ChromeTheme.current(for: self)
        let working = r.status == .working || r.status == .starting
        let para = NSMutableParagraphStyle(); para.lineBreakMode = .byTruncatingTail
        title.attributedStringValue = NSAttributedString(string: r.title, attributes: [
            .font: UI.Font.ui(13, r.unread ? .semibold : .medium), .paragraphStyle: para,
            .foregroundColor: r.status == .done ? chrome.secondaryText : chrome.text])
        time.font = UI.Font.monoUI(11); time.textColor = chrome.secondaryText
        time.stringValue = SessionFormat.relative(r.lastActivity)
        agentLine.font = UI.Font.ui(12); agentLine.textColor = chrome.secondaryText
        // An empty `whereText` is a conversation, which works nowhere in particular.
        agentLine.stringValue = ([agentName, whereText ?? flowStep ?? "direct"] + (whereText != nil ? [flowStep].compactMap { $0 } : []))
            .filter { !$0.isEmpty }.joined(separator: " · ")
        let label = SessionFormat.phaseText(r) ?? RoastWording.label(for: r.status, roast: true, today: SessionFormat.statusText(r.status))
        activityLine.font = UI.Font.ui(12)
        if permission != nil {
            activityLine.stringValue = SessionFormat.rowSubtitle(r, agent: agentName, permissionTitle: permission?.title)
            activityLine.textColor = chrome.secondaryText
        } else if working {
            activityLine.stringValue = activity.flatMap { $0.isEmpty ? nil : $0 } ?? label
            activityLine.textColor = chrome.enamel(.tangerine)
        } else {
            activityLine.stringValue = label
            activityLine.textColor = chrome.secondaryText
        }
        // Only a working session animates: one that is still starting shows the bean.
        if r.status == .starting { spinner.stopAnimation(nil); spinner.isHidden = true }
        stateIcon.image = SessionStateIcon.image(for: r)
        stateIcon.isHidden = stateIcon.image == nil
        stateIcon.contentTintColor = chrome.secondaryText
        cost.font = UI.Font.monoUI(11); cost.textColor = chrome.secondaryText
        icon.isHidden = true; branch.isHidden = true; subtitle.isHidden = true; age.isHidden = true; trailing.isHidden = true
        for v in [time, agentLine, activityLine, meta2, meta3] as [NSView] { v.isHidden = false }
        installBadge(provider: r.profileID, symbol: iconName)
        roastBadge?.status = r.status
        badgeInset = expandable ? 26 : 20
        badgeLeading?.constant = badgeInset
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("\(r.title), \(agentName), \(label)")
    }

    private func installBadge(provider: String, symbol: String) {
        if let b = roastBadge, b.provider == provider, b.symbol == symbol { return }
        NSLayoutConstraint.deactivate(roastBadgeConstraints)
        roastBadge?.removeFromSuperview()
        let b = SessionBadgeView(provider: provider, status: status, diameter: 28, symbol: symbol)
        addSubview(b)
        roastBadge = b
        let lead = b.leadingAnchor.constraint(equalTo: leadingAnchor, constant: badgeInset)
        badgeLeading = lead
        roastBadgeConstraints = [
            lead, b.centerYAnchor.constraint(equalTo: topAnchor, constant: 38),
            title.leadingAnchor.constraint(equalTo: b.trailingAnchor, constant: 10),
            dot.trailingAnchor.constraint(equalTo: b.trailingAnchor, constant: 2), dot.topAnchor.constraint(equalTo: b.topAnchor, constant: -2),
        ]
        NSLayoutConstraint.activate(roastBadgeConstraints)
    }

    private func applyFade() {
        alphaValue = isRoast ? Self.fadeAlpha(status: status, idleIndex: idleIndex, selected: selected) : 1
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); lastConfigure?() }
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if let row = superview as? PillRowView { selected = row.isSelected }
    }

    /// The visible text lines of the row, top to bottom (the card has three, today's row one to three).
    var lineTexts: [String] {
        (isRoast ? [title, agentLine, activityLine] : [title, branch, subtitle]).filter { !$0.isHidden }.map(\.stringValue)
    }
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

    /// `agent/fix-login-form` → `fix-login-form`: the agent prefix is the same on every row.
    static func shortBranch(_ b: String) -> String { b.hasPrefix("agent/") ? String(b.dropFirst(6)) : b }

    /// `+1,076 −330` with the added count green and the removed count red.
    static func diffString(_ d: DiffStat) -> NSAttributedString {
        let f = UI.Font.monoUI(12)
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
    var whereTextForTesting: String? { whereText }
    var branchToolTipForTesting: String? { branch.toolTip }
    var sourceBadgeVisibleForTesting: Bool { !sourceIcon.isHidden }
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
