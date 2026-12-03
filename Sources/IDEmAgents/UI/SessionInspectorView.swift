import AppKit
import IDEmCore

/// The collapsible details sidebar beside a conversation: what the session is doing (status, plan progress), where it
/// runs (agent, model, mode, branch, worktree) and what it changed (files, each opening its review), plus usage.
/// Rebuilt from the manager on `update`; skipped when nothing visible changed, so streaming stays cheap.
@MainActor public final class SessionInspectorView: ThemedView {
    public var onReview: ((UUID) -> Void)?
    public var onReviewFile: ((UUID, PendingReviewFile) -> Void)?
    public var onOpenWorktree: ((String) -> Void)?
    public var onHide: (() -> Void)?
    public private(set) var sessionID: UUID?

    private let manager: SessionManager
    private let scroll = NSScrollView()
    private let stack = NSStackView()
    private var signature = ""
    private var shownFiles: [PendingReviewFile] = []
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

    private func build() {
        let title = oneLineLabel(size: UI.Font.base, weight: .semibold)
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
    var fileNames: [String] { shownFiles.map { ($0.path as NSString).lastPathComponent } }

    public func show(_ id: UUID?) {
        if id != sessionID { signature = "" }
        sessionID = id
        update()
    }

    public func update() {
        guard let id = sessionID, let r = manager.sessions.first(where: { $0.id == id }) else {
            if !signature.isEmpty || stack.arrangedSubviews.isEmpty == false { clear(); signature = "" }
            return
        }
        let files = manager.pendingFiles(id)
        let plan = latestPlan(id)
        let model = manager.currentModel(id)
        let modeID = manager.currentMode(id)
        let mode = manager.modes(id).first { $0.id == modeID }?.name ?? modeID
        let sig = [r.title, r.status.rawValue, r.branch, r.worktreePath, "\(r.worktreeRemoved)", "\(r.diffStat.map { "\($0.added)/\($0.removed)" } ?? "")",
                   "\(r.costUSD ?? -1)", SessionFormat.relative(r.lastActivity), model ?? "", mode ?? "",
                   files.map { "\($0.path)\($0.change.kind)" }.joined(separator: ","), plan.map { $0.content + $0.status }.joined(separator: ",")]
            .joined(separator: "|")
        guard sig != signature else { return }
        signature = sig
        clear()
        let profile = manager.profile(r.profileID) ?? AgentProfile.builtIns.first { $0.id == r.profileID }

        // Status
        add(SectionHeading("Status"))
        add(StatusLine(status: r.status))
        var times = "Started \(SessionFormat.relative(r.createdAt, now: Date()))" + (SessionFormat.relative(r.createdAt) == "now" ? "" : " ago")
        if r.lastActivity > r.createdAt.addingTimeInterval(60) {
            let rel = SessionFormat.relative(r.lastActivity)
            times += " · active " + (rel == "now" ? "now" : rel + " ago")
        }
        add(caption(times))
        if let c = r.costUSD { add(caption("Cost \(SessionFormat.cost(c))")) }

        // Plan
        if !plan.isEmpty {
            let done = plan.filter { $0.status == "completed" }.count
            add(SectionHeading("Plan", trailing: "\(done)/\(plan.count)"))
            add(ProgressBar(fraction: CGFloat(done) / CGFloat(plan.count)))
            for e in plan { add(planRow(e)) }
        }

        // Agent
        add(SectionHeading("Agent"))
        add(fact("sparkles", profile?.name ?? r.profileID))
        if let model { add(fact("cpu", model)) }
        if let mode { add(fact("shield.lefthalf.filled", mode)) }

        // Workspace
        add(SectionHeading("Workspace"))
        add(fact("arrow.triangle.branch", r.branch, tip: "Branch \(r.branch) from \(r.baseBranch)"))
        let inPlace = manager.isInPlace(r)
        add(fact(inPlace ? "folder" : "square.stack.3d.up", inPlace ? "Project folder" : "Worktree · " + (r.worktreePath as NSString).lastPathComponent,
                 tip: r.worktreePath, dim: r.worktreeRemoved))
        if r.worktreeRemoved { add(caption("The worktree was removed.")) }
        else {
            let links = NSStackView(views: [link("Open", #selector(openWorktree)), link("Reveal in Finder", #selector(reveal))])
            links.spacing = UI.Space.m
            add(links, indent: 22)
        }

        // Changes
        let stat = r.diffStat.flatMap { $0.added + $0.removed > 0 ? $0 : nil }
        add(SectionHeading("Changes", trailingAttributed: stat.map { SessionRowView.diffString($0) }))
        shownFiles = Array((files.filter(\.isLastTurn) + files.filter { !$0.isLastTurn }).prefix(Self.maxFiles))
        if files.isEmpty {
            add(caption(stat == nil ? "No changes yet." : "Everything is reviewed."))
        } else {
            for (i, f) in shownFiles.enumerated() { add(fileRow(f, tag: i)) }
            if files.count > shownFiles.count { add(caption("and \(files.count - shownFiles.count) more…")) }
        }
        if !r.worktreeRemoved {
            let b = FlatButton(title: files.isEmpty ? "Open Review" : "Review \(files.count) File\(files.count == 1 ? "" : "s")", style: .secondary, size: .small,
                               target: self, action: #selector(reviewAll))
            add(b, spacingBefore: UI.Space.s)
        }
    }

    private func clear() {
        for v in stack.arrangedSubviews { stack.removeArrangedSubview(v); v.removeFromSuperview() }
        shownFiles = []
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
        if v is SectionHeading || v is ProgressBar || v is NSButton && !(v is FlatButton) || v is NSStackView {
            v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        } else {
            v.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true
        }
    }

    private func caption(_ text: String) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: text)
        l.font = .systemFont(ofSize: UI.Font.caption); l.textColor = TX.secondary
        return l
    }

    private func fact(_ symbol: String, _ text: String, tip: String? = nil, dim: Bool = false) -> NSView {
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 12, weight: .regular)
        icon.contentTintColor = TX.secondary
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        let l = oneLineLabel(size: UI.Font.body, color: dim ? TX.dim : TX.text)
        l.stringValue = text
        l.lineBreakMode = .byTruncatingMiddle
        let row = NSStackView(views: [icon, l]); row.spacing = 6; row.alignment = .centerY
        row.toolTip = tip ?? text
        return row
    }

    private func planRow(_ e: (content: String, status: String)) -> NSView {
        let (symbol, color): (String, NSColor) = switch e.status {
        case "completed": ("checkmark.circle.fill", UI.Status.success)
        case "in_progress": ("circle.lefthalf.filled", TX.accent)
        default: ("circle", TX.dim)
        }
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: e.status) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 11, weight: .regular)
        icon.contentTintColor = color
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        let l = NSTextField(wrappingLabelWithString: e.content)
        l.font = .systemFont(ofSize: UI.Font.body)
        l.textColor = e.status == "completed" ? TX.secondary : TX.text
        l.maximumNumberOfLines = 2
        l.lineBreakMode = .byTruncatingTail
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [icon, l]); row.spacing = 6; row.alignment = .firstBaseline
        return row
    }

    private func fileRow(_ f: PendingReviewFile, tag: Int) -> NSView {
        let b = NSButton(title: "", target: self, action: #selector(openFile(_:)))
        b.tag = tag
        b.isBordered = false
        b.alignment = .left
        b.imagePosition = .imageLeading
        b.imageHugsTitle = true
        b.image = FileIcons.icon(for: f.path, size: 14)
        b.attributedTitle = FileChangeStyle.attributed(path: " " + (f.path as NSString).lastPathComponent, oldPath: nil, kind: f.change.kind, font: .systemFont(ofSize: UI.Font.body))
        b.cell?.lineBreakMode = .byTruncatingMiddle
        b.toolTip = f.warning.map { "\(f.path)\n⚠︎ \($0)" } ?? f.path
        b.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return b
    }

    private func link(_ title: String, _ action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.isBordered = false
        b.attributedTitle = NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: UI.Font.caption), .foregroundColor: TX.accent])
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
    @objc private func openFile(_ sender: NSButton) {
        guard let id = sessionID, shownFiles.indices.contains(sender.tag) else { return }
        onReviewFile?(id, shownFiles[sender.tag])
    }
}

private final class FlippedView: NSView { override var isFlipped: Bool { true } }

/// "CHANGES ……… +12 −3": a dim caption with an optional right-aligned value.
@MainActor private final class SectionHeading: NSView {
    let title: String
    init(_ title: String, trailing: String? = nil, trailingAttributed: NSAttributedString? = nil) {
        self.title = title
        super.init(frame: .zero)
        let l = oneLineLabel(size: UI.Font.caption, weight: .semibold, color: TX.secondary)
        l.stringValue = title.uppercased()
        let r = oneLineLabel(size: UI.Font.caption, color: TX.secondary)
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
@MainActor private final class StatusLine: NSStackView {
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
@MainActor private final class ProgressBar: NSView {
    let fraction: CGFloat
    init(fraction: CGFloat) {
        self.fraction = max(0, min(1, fraction))
        super.init(frame: .zero)
        heightAnchor.constraint(equalToConstant: 4).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        t.selected.setFill(); NSBezierPath(roundedRect: bounds, xRadius: 2, yRadius: 2).fill()
        guard fraction > 0 else { return }
        UI.Status.success.setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: bounds.width * fraction, height: bounds.height), xRadius: 2, yRadius: 2).fill()
    }
}
