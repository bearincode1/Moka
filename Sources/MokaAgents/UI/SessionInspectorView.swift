import AppKit
import MokaCore
import MokaGitUI

/// The collapsible details sidebar beside a conversation: what the session is doing (status, plan progress), where it
/// runs (agent, model, mode, branch, worktree) and what it changed (files, each opening its review), plus usage.
/// Rebuilt from the manager on `update`; skipped when nothing visible changed, so streaming stays cheap.
@MainActor public final class SessionInspectorView: ThemedView {
    public var onReview: ((UUID) -> Void)?
    public var onReviewFile: ((UUID, PendingReviewFile) -> Void)?
    public var onOpenWorktree: ((String) -> Void)?
    public var onHide: (() -> Void)?
    /// Refresh in the Pull request block: poll the open requests now.
    public var onRefreshPullRequests: (() -> Void)?
    /// Clean Up in the Pull request block (merged or closed): the host asks, then cleans up.
    public var onCleanUp: ((UUID) -> Void)?
    // Review fixes in the Pull request block.
    public var onSetFixMode: ((UUID, FixMode) -> Void)?
    public var onSendFixes: ((UUID, [String]) -> Void)?
    public var onPushFixes: ((UUID) -> Void)?
    /// Send a drafted reply: session, comment id, text.
    public var onSendReply: ((UUID, String, String) -> Void)?
    public var onEditReply: ((UUID, String) -> Void)?
    public var onSkipReply: ((UUID, String) -> Void)?
    /// A changed file of a session whose worktree is gone, opened from its kept history.
    public var onOpenHistoryFile: ((UUID, HistoryFile) -> Void)?
    public private(set) var sessionID: UUID?

    private let manager: SessionManager
    private let scroll = NSScrollView()
    let stack = NSStackView()
    let titleLabel = oneLineLabel(size: UI.Font.base, weight: .semibold)
    private var themeObserver: NSObjectProtocol?
    private var signature = ""
    private var shownFiles: [PendingReviewFile] = []
    private var shownHistory: [HistoryFile] = []
    private var loadingHistory: Set<UUID> = []
    /// Sessions whose recorded commits could not be read: shown as having no history, not retried.
    private var unreadableHistory: Set<UUID> = []
    var isLoadingHistoryForTesting: Bool { !loadingHistory.isEmpty }
    static let maxFiles = 12
    public static let preferredWidth: CGFloat = 280

    public init(manager: SessionManager) {
        self.manager = manager
        super.init(frame: NSRect(x: 0, y: 0, width: 260, height: 400))
        fill = { $0.editor }
        build()
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true
        widthAnchor.constraint(lessThanOrEqualToConstant: 420).isActive = true
        let preferred = widthAnchor.constraint(equalToConstant: Self.preferredWidth)
        preferred.priority = .init(260)   // below divider dragging, so the user can still resize it
        preferred.isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) } }

    private func build() {
        let title = titleLabel
        themeObserver = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
        title.stringValue = "Details"
        let hide = ToolbarIconButton(symbol: "sidebar.right", tip: "Hide Session Details (⌥⌘I)", target: self, action: #selector(hideTapped))
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = UI.Space.xs
        stack.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        scroll.documentView = doc
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        for v in [title, hide, scroll] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16), title.centerYAnchor.constraint(equalTo: hide.centerYAnchor),
            hide.topAnchor.constraint(equalTo: topAnchor, constant: 14), hide.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            title.trailingAnchor.constraint(lessThanOrEqualTo: hide.leadingAnchor, constant: -8),
            scroll.topAnchor.constraint(equalTo: hide.bottomAnchor, constant: 6), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor), doc.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 16), stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: doc.topAnchor, constant: 4), stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -16),
        ])
    }

    // MARK: Content

    /// Section titles currently shown (tests).
    var sectionTitles: [String] { stack.arrangedSubviews.compactMap { ($0 as? SectionHeading)?.title } }
    /// Changed file names listed (tests).
    var fileNames: [String] { (shownFiles.map(\.path) + shownHistory.map(\.path)).map { ($0 as NSString).lastPathComponent } }

    public func show(_ id: UUID?) {
        if id != sessionID { signature = "" }
        sessionID = id
        update()
    }

    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); update() }

    public func update() {
        let style = TranscriptStyle.resolve(for: self)
        let roast = style.roast != nil
        applyRoastTitle(style)
        guard let id = sessionID, let r = manager.sessions.first(where: { $0.id == id }) else {
            if !signature.isEmpty || stack.arrangedSubviews.isEmpty == false { clear(); signature = "" }
            return
        }
        // Once the worktree is gone its pending files cannot be opened: list what the session's history kept instead.
        let files = r.worktreeRemoved ? [] : manager.pendingFiles(id)
        let hasHistory = r.worktreeRemoved && manager.hasHistory(id) && !unreadableHistory.contains(id)
        if hasHistory, r.historyFiles == nil, !loadingHistory.contains(id) {
            loadingHistory.insert(id)
            Task { [weak self, manager] in
                let files = await manager.historyFiles(id)
                guard let self else { return }
                self.loadingHistory.remove(id)
                if files == nil { self.unreadableHistory.insert(id) }
                self.update()
            }
        }
        let plan = latestPlan(id)
        let model = manager.currentModel(id)
        let modeID = manager.currentMode(id)
        let mode = manager.modes(id).first { $0.id == modeID }?.name ?? modeID
        let sig = [r.title, r.status.rawValue, r.branch, r.worktreePath, "\(r.worktreeRemoved)", "\(r.diffStat.map { "\($0.added)/\($0.removed)" } ?? "")",
                   "\(r.costUSD ?? -1)", style.renderKey, r.startedFrom?.rawValue ?? "", SessionFormat.relative(r.lastActivity), model ?? "", mode ?? "",
                   files.map { "\($0.path)\($0.change.kind)" }.joined(separator: ","), plan.map { $0.content + $0.status }.joined(separator: ","),
                   r.pr.map { "\($0)" } ?? "", r.pr?.lastPolled.map { SessionFormat.relative($0) } ?? "",
                   "\(hasHistory)", r.historyFiles.map { $0.map { $0.status + $0.path }.joined(separator: ",") } ?? "-"]
            .joined(separator: "|")
        guard sig != signature else { return }
        signature = sig
        clear()
        let profile = manager.profile(r.profileID) ?? AgentProfile.builtIns.first { $0.id == r.profileID }

        // Status
        add(SectionHeading("Status", style: style))
        add(roast ? RoastStatusLine(status: r.status, style: style) : StatusLine(status: r.status))
        var times = "Started \(SessionFormat.relative(r.createdAt, now: Date()))" + (SessionFormat.relative(r.createdAt) == "now" ? "" : " ago")
        if r.lastActivity > r.createdAt.addingTimeInterval(60) {
            let rel = SessionFormat.relative(r.lastActivity)
            times += " · active " + (rel == "now" ? "now" : rel + " ago")
        }
        add(caption(times, style))
        if let c = r.costUSD { add(roast ? roastCostLine(c, style) : caption("Cost \(SessionFormat.cost(c))", style)) }

        // Pull request
        if r.pr != nil {
            add(SectionHeading("Pull request", trailing: SessionFormat.phaseText(r) ?? "", style: style))
            let section = PullRequestSection(record: r, style: style)
            section.onRefresh = { [weak self] in self?.onRefreshPullRequests?() }
            section.onOpen = { NSWorkspace.shared.open($0) }
            section.onCleanUp = { [weak self] in self?.onCleanUp?(id) }
            section.onSetFixMode = { [weak self] in self?.onSetFixMode?(id, $0) }
            section.onSendFixes = { [weak self] in self?.onSendFixes?(id, $0) }
            section.onPushFixes = { [weak self] in self?.onPushFixes?(id) }
            section.onSendReply = { [weak self] in self?.onSendReply?(id, $0, $1) }
            section.onEditReply = { [weak self] in self?.onEditReply?(id, $0) }
            section.onSkipReply = { [weak self] in self?.onSkipReply?(id, $0) }
            add(section)
        }

        // Plan
        if !plan.isEmpty {
            let done = plan.filter { $0.status == "completed" }.count
            // A flow session's checklist is its steps: the agent reports no per-step progress, so the bar is done/total steps.
            add(SectionHeading(roast && r.origin == .flow ? "Flow steps" : "Plan", trailing: "\(done)/\(plan.count)", style: style))
            add(ProgressBar(fraction: Self.progress(done: done, total: plan.count), style: style))
            for e in plan { add(planRow(e, style)) }
        }

        // Agent
        add(SectionHeading("Agent", style: style))
        add(fact("sparkles", profile?.name ?? r.profileID, style: style))
        if let model { add(fact("cpu", model, style: style, mono: true)) }
        if let mode { add(fact("shield.lefthalf.filled", mode, style: style)) }

        // Workspace
        add(SectionHeading("Workspace", style: style))
        add(fact("arrow.triangle.branch", r.branch, tip: "Branch \(r.branch) from \(r.baseBranch)", style: style, mono: true))
        let inPlace = manager.isInPlace(r)
        add(fact(inPlace ? "folder" : "square.stack.3d.up", inPlace ? "Project folder" : "Worktree · " + (r.worktreePath as NSString).lastPathComponent,
                 tip: r.worktreePath, dim: r.worktreeRemoved, style: style, mono: true))
        if r.worktreeRemoved { add(caption("The worktree was removed.", style)) }
        else {
            let links = NSStackView(views: [link("Open", #selector(openWorktree), style), link("Reveal in Finder", #selector(reveal), style)])
            links.spacing = UI.Space.m
            add(links, indent: 22)
        }

        // Changes
        let stat = r.diffStat.flatMap { $0.added + $0.removed > 0 ? $0 : nil }
        add(SectionHeading("Changes", trailingAttributed: stat.map { roast ? Self.roastDiffString($0, style) : SessionRowView.diffString($0) }, style: style))
        if roast, let stat { add(SplitBar(added: stat.added, removed: stat.removed, style: style)) }
        shownFiles = Array((files.filter(\.isLastTurn) + files.filter { !$0.isLastTurn }).prefix(Self.maxFiles))
        if r.worktreeRemoved {
            addHistory(r, hasHistory: hasHistory, style)
        } else if files.isEmpty {
            add(caption(stat == nil ? "No changes yet." : "Everything is reviewed.", style))
        } else {
            for (i, f) in shownFiles.enumerated() { add(fileRow(f, tag: i, style)) }
            if files.count > shownFiles.count { add(caption("and \(files.count - shownFiles.count) more…", style)) }
        }
        if !r.worktreeRemoved {
            let title = files.isEmpty ? "Open Review" : "Review \(files.count) File\(files.count == 1 ? "" : "s")"
            let b: NSView = roast ? RoastButton(kind: .text(quiet: true), title: title, target: self, action: #selector(reviewAll))
                                  : FlatButton(title: title, style: .secondary, size: .small, target: self, action: #selector(reviewAll))
            add(b, spacingBefore: UI.Space.s)
        }
    }

    private func clear() {
        for v in stack.arrangedSubviews { stack.removeArrangedSubview(v); v.removeFromSuperview() }
        shownFiles = []
        shownHistory = []
    }

    /// The Changes list of a session whose worktree is gone: the files its history kept, each opening a read-only diff;
    /// or, without history, why nothing can be shown and a link to the pull/merge request when there is one.
    private func addHistory(_ r: AgentSessionRecord, hasHistory: Bool, _ style: TranscriptStyle) {
        guard hasHistory else {
            add(caption("No record of this session's changes was kept.", style))
            if Self.requestURL(r) != nil { add(link("Open PR", #selector(openRequest), style)) }
            return
        }
        guard let all = r.historyFiles else { add(caption("Loading…", style)); return }
        if all.isEmpty { add(caption("No changes.", style)); return }
        // Every file: with the worktree gone there is no review to open the rest from (the list scrolls).
        shownHistory = all
        for (i, f) in shownHistory.enumerated() { add(historyRow(f, tag: i, style)) }
    }

    static func requestURL(_ r: AgentSessionRecord) -> URL? {
        if let pr = r.pr { return URL(string: pr.url) }
        if case .mrOpened(let u) = r.finish { return URL(string: u) }
        return nil
    }

    private func historyRow(_ f: HistoryFile, tag: Int, _ style: TranscriptStyle) -> NSView {
        let b = NSButton(title: "", target: self, action: #selector(openHistoryFile(_:)))
        b.tag = tag
        b.isBordered = false
        b.alignment = .left
        b.imagePosition = .imageLeading
        b.imageHugsTitle = true
        b.image = FileIcons.icon(for: f.path, size: 14)
        let kind: ChangedFile.Kind = switch f.status.first {
        case "A": .added
        case "D": .deleted
        case "R": .renamed
        case "C": .copied
        case "M": .modified
        default: .other
        }
        b.attributedTitle = FileChangeStyle.attributed(path: " " + (f.path as NSString).lastPathComponent, oldPath: nil, kind: kind,
                                                        font: style.roast != nil ? UI.Font.ui(13) : UI.Font.ui(UI.Font.body))
        b.cell?.lineBreakMode = .byTruncatingMiddle
        b.toolTip = f.oldPath.map { "\($0) → \(f.path)" } ?? f.path
        b.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return b
    }

    private func add(_ v: NSView, indent: CGFloat = 0, spacingBefore: CGFloat? = nil) {
        if let last = stack.arrangedSubviews.last {
            if v is SectionHeading { stack.setCustomSpacing(UI.Space.l, after: last) }
            else if let s = spacingBefore { stack.setCustomSpacing(s, after: last) }
        }
        v.translatesAutoresizingMaskIntoConstraints = false
        if indent > 0 {
            let wrap = NSView(); wrap.translatesAutoresizingMaskIntoConstraints = false
            wrap.addSubview(v)
            NSLayoutConstraint.activate([v.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: indent), v.topAnchor.constraint(equalTo: wrap.topAnchor),
                                         v.bottomAnchor.constraint(equalTo: wrap.bottomAnchor), v.trailingAnchor.constraint(lessThanOrEqualTo: wrap.trailingAnchor)])
            stack.addArrangedSubview(wrap)
            wrap.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            return
        }
        stack.addArrangedSubview(v)
        if v is SectionHeading || v is ProgressBar || v is NSButton && !(v is FlatButton) && !(v is RoastButton) || v is NSStackView || v is SplitBar {
            v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        } else {
            v.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true
        }
    }

    private func caption(_ text: String, _ style: TranscriptStyle) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: text)
        if style.roast != nil { l.font = UI.Font.ui(12); l.textColor = style.chrome.secondaryText }
        else { l.font = UI.Font.ui(UI.Font.caption); l.textColor = TX.secondary }
        return l
    }

    private func fact(_ symbol: String, _ text: String, tip: String? = nil, dim: Bool = false, style: TranscriptStyle, mono: Bool = false) -> NSView {
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 12, weight: .regular)
        icon.contentTintColor = style.roast != nil ? style.chrome.secondaryText : TX.secondary
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        let l = oneLineLabel(size: UI.Font.body, color: dim ? TX.dim : TX.text)
        if style.roast != nil { l.font = mono ? UI.Font.monoUI(12) : UI.Font.ui(13); l.textColor = dim ? style.chrome.secondaryText : style.chrome.text }
        l.stringValue = text
        l.lineBreakMode = .byTruncatingMiddle
        let row = NSStackView(views: [icon, l]); row.spacing = 6; row.alignment = .centerY
        row.toolTip = tip ?? text
        return row
    }

    private func planRow(_ e: (content: String, status: String), _ style: TranscriptStyle) -> NSView {
        let c = style.chrome
        let (symbol, color): (String, NSColor) = switch e.status {
        case "completed": ("checkmark.circle.fill", style.roast != nil ? c.enamel(.meadow) : UI.Status.success)
        case "in_progress": ("circle.lefthalf.filled", style.roast != nil ? c.enamel(.tangerine) : TX.accent)
        default: ("circle", style.roast != nil ? c.secondaryText : TX.dim)
        }
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: e.status) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 11, weight: .regular)
        icon.contentTintColor = color
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        let l = NSTextField(wrappingLabelWithString: e.content)
        l.font = style.roast != nil ? UI.Font.ui(13) : UI.Font.ui(UI.Font.body)
        l.textColor = style.roast != nil ? (e.status == "completed" ? c.secondaryText : c.text) : (e.status == "completed" ? TX.secondary : TX.text)
        l.maximumNumberOfLines = 2
        l.lineBreakMode = .byTruncatingTail
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [icon, l]); row.spacing = 6; row.alignment = .firstBaseline
        return row
    }

    private func fileRow(_ f: PendingReviewFile, tag: Int, _ style: TranscriptStyle) -> NSView {
        let b = NSButton(title: "", target: self, action: #selector(openFile(_:)))
        b.tag = tag
        b.isBordered = false
        b.alignment = .left
        b.imagePosition = .imageLeading
        b.imageHugsTitle = true
        b.image = FileIcons.icon(for: f.path, size: 14)
        b.attributedTitle = FileChangeStyle.attributed(path: " " + (f.path as NSString).lastPathComponent, oldPath: nil, kind: f.change.kind,
                                                        font: style.roast != nil ? UI.Font.ui(13) : UI.Font.ui(UI.Font.body))
        b.cell?.lineBreakMode = .byTruncatingMiddle
        b.toolTip = f.warning.map { "\(f.path)\n⚠︎ \($0)" } ?? f.path
        b.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return b
    }

    private func link(_ title: String, _ action: Selector, _ style: TranscriptStyle) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.isBordered = false
        let attrs: [NSAttributedString.Key: Any] = style.roast != nil ? [.font: UI.Font.ui(12, .medium), .foregroundColor: style.chrome.text]
                                                                      : [.font: UI.Font.ui(UI.Font.caption), .foregroundColor: TX.accent]
        b.attributedTitle = NSAttributedString(string: title, attributes: attrs)
        return b
    }

    private func latestPlan(_ id: UUID) -> [(content: String, status: String)] {
        for item in manager.transcript(id).items.reversed() { if case .plan(_, let entries) = item { return entries } }
        return []
    }

    // MARK: Actions

    private var record: AgentSessionRecord? { sessionID.flatMap { id in manager.sessions.first { $0.id == id } } }
    @objc private func hideTapped() { onHide?() }
    @objc private func reviewAll() { if let id = sessionID { onReview?(id) } }
    @objc private func openWorktree() { if let r = record { onOpenWorktree?(r.worktreePath) } }
    @objc private func reveal() { if let r = record { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: r.worktreePath)]) } }
    @objc private func openRequest() { if let r = record, let url = Self.requestURL(r) { NSWorkspace.shared.open(url) } }
    @objc private func openHistoryFile(_ sender: NSButton) {
        guard let id = sessionID, shownHistory.indices.contains(sender.tag) else { return }
        onOpenHistoryFile?(id, shownHistory[sender.tag])
    }
    @objc private func openFile(_ sender: NSButton) {
        guard let id = sessionID, shownFiles.indices.contains(sender.tag) else { return }
        onReviewFile?(id, shownFiles[sender.tag])
    }
}

private final class FlippedView: NSView { override var isFlipped: Bool { true } }

/// "CHANGES ……… +12 −3": a dim caption with an optional right-aligned value.
@MainActor final class SectionHeading: NSView {
    let title: String
    let label: NSTextField
    init(_ title: String, trailing: String? = nil, trailingAttributed: NSAttributedString? = nil, style: TranscriptStyle) {
        self.title = title
        let roast = style.roast != nil
        let l = oneLineLabel(size: UI.Font.caption, weight: .semibold, color: TX.secondary)
        label = l
        super.init(frame: .zero)
        l.stringValue = roast ? title : title.uppercased()
        let r = oneLineLabel(size: UI.Font.caption, color: TX.secondary)
        if roast {
            l.font = UI.Font.ui(12, .medium); l.textColor = style.chrome.secondaryText
            r.font = UI.Font.monoUI(11); r.textColor = style.chrome.secondaryText
        }
        if let a = trailingAttributed { r.attributedStringValue = a } else { r.stringValue = trailing ?? "" }
        r.alignment = .right
        r.setContentCompressionResistancePriority(.required, for: .horizontal)
        for v in [l, r] { addSubview(v) }
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: leadingAnchor), l.topAnchor.constraint(equalTo: topAnchor), l.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            r.trailingAnchor.constraint(equalTo: trailingAnchor), r.firstBaselineAnchor.constraint(equalTo: l.firstBaselineAnchor),
            l.trailingAnchor.constraint(lessThanOrEqualTo: r.leadingAnchor, constant: -8),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// A coloured dot and the status text ("● Working").
@MainActor final class StatusLine: NSStackView {
    init(status: SessionStatus) {
        super.init(frame: .zero)
        let color: NSColor = switch status {
        case .working, .starting: TX.accent
        case .needsApproval, .needsInput: UI.Status.warning
        case .doneUnreviewed, .done: UI.Status.success
        case .failed: UI.Status.danger
        case .idle: TX.dim
        }
        let dot = NSImageView(image: NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil) ?? NSImage())
        dot.symbolConfiguration = .init(pointSize: 8, weight: .regular)
        dot.contentTintColor = color
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.widthAnchor.constraint(equalToConstant: 16).isActive = true
        let l = oneLineLabel(size: UI.Font.base, weight: .medium)
        l.stringValue = SessionFormat.statusText(status)
        addArrangedSubview(dot); addArrangedSubview(l)
        spacing = 6; alignment = .centerY
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// Thin rounded progress track for the plan.
@MainActor final class ProgressBar: NSView {
    let fraction: CGFloat
    let roast: Bool
    var barHeight: CGFloat { roast ? 3 : 4 }
    init(fraction: CGFloat, style: TranscriptStyle) {
        self.fraction = max(0, min(1, fraction))
        roast = style.roast != nil
        super.init(frame: .zero)
        heightAnchor.constraint(equalToConstant: barHeight).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let r = barHeight / 2
        (roast ? t.fill : t.selected).setFill(); NSBezierPath(roundedRect: bounds, xRadius: r, yRadius: r).fill()
        guard fraction > 0 else { return }
        (roast ? t.enamel(.tangerine) : UI.Status.success).setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: bounds.width * fraction, height: bounds.height), xRadius: r, yRadius: r).fill()
    }
}
