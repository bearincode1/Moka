import AppKit
import IDEmCore

extension ChromeTheme { var isDark: Bool { panel == ChromeTheme.dark.panel } }

/// Rounded card background that follows light/dark.
@MainActor class CardView: NSView {
    var fillColor: (ChromeTheme) -> NSColor = { $0.panel } { didSet { refresh() } }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { fatalError() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); refresh() }
    func refresh() {
        let t = ChromeTheme.current(for: self)
        layer?.backgroundColor = fillColor(t).cgColor
        layer?.borderColor = t.hover.cgColor
    }
}

/// Item views are reused by transcript item id; `configure` is called only when the item's fingerprint changed.
@MainActor protocol TranscriptItemView: NSView {
    func configure(_ item: TranscriptItem, context: TranscriptContext)
}

@MainActor struct TranscriptContext {
    var font: NSFont
    var codeFont: NSFont
    var worktree: String
    var queuedUserIDs: Set<String>
    var onOpenFile: (String, Int) -> Void
    var onAnswer: (UUID, String?) -> Void
}

private func wrappingLabel(_ size: CGFloat = 13) -> NSTextField {
    let l = NSTextField(wrappingLabelWithString: "")
    l.font = .systemFont(ofSize: size)
    l.isSelectable = true
    l.translatesAutoresizingMaskIntoConstraints = false
    l.setContentCompressionResistancePriority(.init(250), for: .horizontal)
    return l
}

@MainActor private func pin(_ inner: NSView, in outer: NSView, insets: NSEdgeInsets) {
    inner.translatesAutoresizingMaskIntoConstraints = false
    outer.addSubview(inner)
    NSLayoutConstraint.activate([
        inner.leadingAnchor.constraint(equalTo: outer.leadingAnchor, constant: insets.left),
        inner.trailingAnchor.constraint(equalTo: outer.trailingAnchor, constant: -insets.right),
        inner.topAnchor.constraint(equalTo: outer.topAnchor, constant: insets.top),
        inner.bottomAnchor.constraint(equalTo: outer.bottomAnchor, constant: -insets.bottom),
    ])
}

// MARK: Items

@MainActor final class UserItemView: NSView, TranscriptItemView {
    private let text = wrappingLabel()
    private let meta = oneLineLabel(size: 11, color: .secondaryLabelColor)
    private let stack = NSStackView()
    override init(frame: NSRect) {
        super.init(frame: frame)
        let bubble = CardView(frame: .zero); bubble.fillColor = { $0.hover }; bubble.translatesAutoresizingMaskIntoConstraints = false; addSubview(bubble)
        NSLayoutConstraint.activate([bubble.topAnchor.constraint(equalTo: topAnchor), bubble.bottomAnchor.constraint(equalTo: bottomAnchor), bubble.trailingAnchor.constraint(equalTo: trailingAnchor), bubble.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.88)])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 4
        stack.addArrangedSubview(text); stack.addArrangedSubview(meta)
        pin(stack, in: bubble, insets: NSEdgeInsets(top: 9, left: 12, bottom: 9, right: 12))
        text.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
    func configure(_ item: TranscriptItem, context: TranscriptContext) {
        guard case .user(_, let t, let atts) = item else { return }
        text.stringValue = t
        var parts: [String] = []
        if context.queuedUserIDs.contains(item.id) { parts.append("Queued") }
        if !atts.isEmpty { parts.append("📎 " + atts.joined(separator: ", ")) }
        meta.stringValue = parts.joined(separator: " · ")
        meta.isHidden = parts.isEmpty
    }
}

@MainActor final class AgentItemView: NSView, TranscriptItemView {
    private let text = wrappingLabel()
    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        pin(text, in: self, insets: NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2))
    }
    required init?(coder: NSCoder) { fatalError() }
    func configure(_ item: TranscriptItem, context: TranscriptContext) {
        guard case .agent(_, let t) = item else { return }
        text.attributedStringValue = MarkdownRenderer.render(t, font: context.font, codeFont: context.codeFont)
    }
}

@MainActor final class ThoughtItemView: NSView, TranscriptItemView {
    private let toggle = NSButton()
    private let text = wrappingLabel(12)
    private var expanded = false
    private let stack = NSStackView()
    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        toggle.isBordered = false
        toggle.target = self; toggle.action = #selector(flip)
        toggle.alignment = .left
        toggle.contentTintColor = .secondaryLabelColor
        text.textColor = .secondaryLabelColor
        text.isHidden = true
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 2
        stack.addArrangedSubview(toggle); stack.addArrangedSubview(text)
        pin(stack, in: self, insets: NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 2))
        text.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        updateToggle()
    }
    required init?(coder: NSCoder) { fatalError() }
    private func updateToggle() {
        toggle.attributedTitle = NSAttributedString(string: (expanded ? "▾ " : "▸ ") + "Thought", attributes: [
            .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor])
        text.isHidden = !expanded
    }
    @objc private func flip() { expanded.toggle(); updateToggle() }
    func configure(_ item: TranscriptItem, context: TranscriptContext) {
        guard case .thought(_, let t) = item else { return }
        text.stringValue = t
    }
}

@MainActor final class ToolItemView: CardView, TranscriptItemView {
    private let icon = NSImageView()
    private let title = oneLineLabel(size: 12, weight: .medium)
    private let status = oneLineLabel(size: 11, color: .secondaryLabelColor)
    private let links = NSStackView()
    private let body = NSStackView()
    private var onOpen: ((String, Int) -> Void)?
    private var linkTargets: [String: (String, Int)] = [:]

    override init(frame: NSRect) {
        super.init(frame: frame)
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.symbolConfiguration = .init(pointSize: 12, weight: .regular)
        icon.contentTintColor = .secondaryLabelColor
        status.setContentCompressionResistancePriority(.init(900), for: .horizontal)
        status.setContentHuggingPriority(.init(900), for: .horizontal)
        let head = NSStackView(views: [icon, title, status])
        head.orientation = .horizontal; head.spacing = 6; head.alignment = .centerY
        links.orientation = .vertical; links.alignment = .leading; links.spacing = 0
        body.orientation = .vertical; body.alignment = .leading; body.spacing = 4
        let outer = NSStackView(views: [head, links, body])
        outer.orientation = .vertical; outer.alignment = .leading; outer.spacing = 4
        pin(outer, in: self, insets: NSEdgeInsets(top: 7, left: 10, bottom: 7, right: 10))
        for v in [head, links, body] as [NSView] { v.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true }
        icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    static func symbol(_ k: ToolKind) -> String {
        switch k {
        case .read: return "doc.text"
        case .edit: return "pencil"
        case .delete: return "trash"
        case .move: return "arrow.right.doc.on.clipboard"
        case .search: return "magnifyingglass"
        case .execute: return "terminal"
        case .think: return "brain"
        case .fetch: return "network"
        case .switch_mode: return "arrow.triangle.swap"
        case .other: return "wrench.and.screwdriver"
        }
    }

    func configure(_ item: TranscriptItem, context: TranscriptContext) {
        guard case .tool(let t) = item else { return }
        onOpen = context.onOpenFile
        icon.image = SessionFormat.symbol(Self.symbol(t.kind))
        title.stringValue = t.title.isEmpty ? t.kind.rawValue : t.title
        switch t.status {
        case .pending: status.stringValue = "Pending"; status.textColor = .secondaryLabelColor
        case .in_progress: status.stringValue = "Running…"; status.textColor = .secondaryLabelColor
        case .completed: status.stringValue = "✓ Done"; status.textColor = NSColor.systemGreen
        case .failed: status.stringValue = "✕ Failed"; status.textColor = NSColor.systemRed
        }
        links.arrangedSubviews.forEach { links.removeArrangedSubview($0); $0.removeFromSuperview() }
        linkTargets = [:]
        for loc in t.locations {
            let abs = loc.path.hasPrefix("/") ? loc.path : context.worktree + "/" + loc.path
            var shown = loc.path
            if shown.hasPrefix(context.worktree + "/") { shown = String(shown.dropFirst(context.worktree.count + 1)) }
            let label = loc.line.map { "\(shown):\($0)" } ?? shown
            let b = NSButton(title: label, target: self, action: #selector(openLink(_:)))
            b.isBordered = false
            b.alignment = .left
            b.attributedTitle = NSAttributedString(string: label, attributes: [
                .font: context.codeFont, .foregroundColor: NSColor.linkColor, .underlineStyle: NSUnderlineStyle.single.rawValue])
            b.lineBreakMode = .byTruncatingMiddle
            b.setContentCompressionResistancePriority(.init(100), for: .horizontal)
            linkTargets[label] = (abs, loc.line ?? 1)
            links.addArrangedSubview(b)
        }
        links.isHidden = links.arrangedSubviews.isEmpty
        body.arrangedSubviews.forEach { body.removeArrangedSubview($0); $0.removeFromSuperview() }
        for d in t.diffs.prefix(3) {
            let l = wrappingLabel(11)
            l.attributedStringValue = Self.diffText(old: d.oldText, new: d.newText, font: context.codeFont)
            l.maximumNumberOfLines = 0
            body.addArrangedSubview(l)
            l.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
        }
        if t.diffs.isEmpty, !t.text.isEmpty, t.kind == .execute || t.kind == .search || t.kind == .fetch {
            let l = wrappingLabel(11)
            let lines = t.text.split(separator: "\n", omittingEmptySubsequences: false)
            let shown = lines.prefix(8).joined(separator: "\n") + (lines.count > 8 ? "\n…" : "")
            l.attributedStringValue = NSAttributedString(string: shown, attributes: [.font: context.codeFont, .foregroundColor: NSColor.secondaryLabelColor])
            body.addArrangedSubview(l)
            l.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
        }
        body.isHidden = body.arrangedSubviews.isEmpty
    }

    @objc private func openLink(_ b: NSButton) {
        if let t = linkTargets[b.title] { onOpen?(t.0, t.1) }
    }

    /// Inline +/− rendering of a diff (whole removed lines in red, added in green; capped).
    static func diffText(old: String?, new: String, font: NSFont) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let cap = 30
        func add(_ lines: [Substring], _ prefix: String, _ fg: NSColor, _ bg: NSColor) {
            for l in lines {
                out.append(NSAttributedString(string: prefix + l + "\n", attributes: [.font: font, .foregroundColor: fg, .backgroundColor: bg]))
            }
        }
        func split(_ s: String) -> [Substring] {
            var parts = s.split(separator: "\n", omittingEmptySubsequences: false)
            if parts.last == "" { parts.removeLast() }
            return parts
        }
        let oldLines = old.map(split) ?? []
        let newLines = split(new)
        // Trim common prefix/suffix so only the changed region shows.
        var p = 0
        while p < oldLines.count, p < newLines.count, oldLines[p] == newLines[p] { p += 1 }
        var s = 0
        while s < oldLines.count - p, s < newLines.count - p, oldLines[oldLines.count - 1 - s] == newLines[newLines.count - 1 - s] { s += 1 }
        let removed = Array(oldLines[p..<(oldLines.count - s)]), added = Array(newLines[p..<(newLines.count - s)])
        let red = NSColor.systemRed, green = NSColor.systemGreen
        add(Array(removed.prefix(cap)), "− ", red, red.withAlphaComponent(0.12))
        add(Array(added.prefix(cap)), "+ ", green, green.withAlphaComponent(0.12))
        let extra = max(0, removed.count - cap) + max(0, added.count - cap)
        if extra > 0 { out.append(NSAttributedString(string: "… \(extra) more lines\n", attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor])) }
        if out.length > 0 { out.deleteCharacters(in: NSRange(location: out.length - 1, length: 1)) }
        return out
    }
}

@MainActor final class PlanItemView: CardView, TranscriptItemView {
    private let stack = NSStackView()
    override init(frame: NSRect) {
        super.init(frame: frame)
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 3
        pin(stack, in: self, insets: NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10))
    }
    required init?(coder: NSCoder) { fatalError() }
    func configure(_ item: TranscriptItem, context: TranscriptContext) {
        guard case .plan(_, let entries) = item else { return }
        stack.arrangedSubviews.forEach { stack.removeArrangedSubview($0); $0.removeFromSuperview() }
        let head = oneLineLabel(size: 11, weight: .semibold, color: .secondaryLabelColor)
        head.stringValue = "PLAN"
        stack.addArrangedSubview(head)
        for e in entries {
            let mark: String, color: NSColor
            switch e.status {
            case "completed": mark = "☑"; color = .secondaryLabelColor
            case "in_progress": mark = "◐"; color = .labelColor
            default: mark = "☐"; color = .labelColor
            }
            let l = wrappingLabel(12)
            l.attributedStringValue = NSAttributedString(string: "\(mark)  \(e.content)", attributes: [
                .font: NSFont.systemFont(ofSize: 12), .foregroundColor: color,
                .strikethroughStyle: e.status == "completed" ? NSUnderlineStyle.single.rawValue : 0])
            stack.addArrangedSubview(l)
            l.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }
}

@MainActor final class PermissionItemView: CardView, TranscriptItemView {
    private let title = wrappingLabel(12)
    private let buttons = NSStackView()
    private let result = oneLineLabel(size: 11, color: .secondaryLabelColor)
    private var permissionID: UUID?
    private var onAnswer: ((UUID, String?) -> Void)?
    private var optionIDs: [String] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        fillColor = { $0.panel }
        buttons.orientation = .horizontal; buttons.spacing = 6; buttons.alignment = .centerY
        let outer = NSStackView(views: [title, buttons, result])
        outer.orientation = .vertical; outer.alignment = .leading; outer.spacing = 6
        pin(outer, in: self, insets: NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10))
        title.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ item: TranscriptItem, context: TranscriptContext) {
        guard case .permission(let id, let req, let answer) = item else { return }
        permissionID = id
        onAnswer = context.onAnswer
        title.stringValue = "Permission requested: " + (req.toolCall.title.isEmpty ? req.toolCall.kind.rawValue : req.toolCall.title)
        buttons.arrangedSubviews.forEach { buttons.removeArrangedSubview($0); $0.removeFromSuperview() }
        optionIDs = req.options.map(\.id)
        if let answer {
            buttons.isHidden = true
            result.isHidden = false
            let name = req.options.first { $0.id == answer }?.name
            result.stringValue = answer == "cancelled" ? "Cancelled" : (name.map { "Answered: \($0)" } ?? "Answered")
        } else {
            buttons.isHidden = false
            result.isHidden = true
            for (i, o) in req.options.enumerated() {
                let b = FlatButton(title: o.name, style: o.kind.hasPrefix("allow") ? .primary : .secondary, target: self, action: #selector(pick(_:)))
                b.tag = i
                buttons.addArrangedSubview(b)
            }
        }
    }

    @objc private func pick(_ b: NSButton) {
        guard let id = permissionID, optionIDs.indices.contains(b.tag) else { return }
        onAnswer?(id, optionIDs[b.tag])
    }
}

@MainActor final class ErrorItemView: CardView, TranscriptItemView {
    private let text = wrappingLabel(12)
    override init(frame: NSRect) {
        super.init(frame: frame)
        fillColor = { t in NSColor.systemRed.withAlphaComponent(t.isDark ? 0.18 : 0.1) }
        text.textColor = .systemRed
        pin(text, in: self, insets: NSEdgeInsets(top: 7, left: 10, bottom: 7, right: 10))
    }
    required init?(coder: NSCoder) { fatalError() }
    func configure(_ item: TranscriptItem, context: TranscriptContext) {
        guard case .error(_, let t) = item else { return }
        text.stringValue = t
    }
}

// MARK: Transcript

private final class FlippedView: NSView { override var isFlipped: Bool { true } }

/// Vertical list of reusable item views in a scroll view. Only items whose fingerprint changed are reconfigured,
/// and the view sticks to the bottom only if it was at the bottom before the update.
@MainActor final class TranscriptView: NSView {
    static let maxItems = 400
    var context: () -> TranscriptContext
    private let scroll = NSScrollView()
    private let doc = FlippedView()
    private let stack = NSStackView()
    private let notice = oneLineLabel(size: 11, color: .secondaryLabelColor)
    private var views: [String: NSView & TranscriptItemView] = [:]
    private var prints: [String: Int] = [:]
    private var kinds: [String: String] = [:]
    private(set) var itemCount = 0
    var scrollView: NSScrollView { scroll }
    var documentHeight: CGFloat { doc.frame.height }
    /// True while the user has not scrolled away from the bottom; keeps the view stuck there across resizes.
    private var pinned = true

    init(context: @escaping () -> TranscriptContext) {
        self.context = context
        super.init(frame: .zero)
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 18
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        scroll.documentView = doc
        addSubview(scroll)
        let clip = scroll.contentView
        let readingWidth = stack.widthAnchor.constraint(equalTo: doc.widthAnchor); readingWidth.priority = .defaultHigh; readingWidth.isActive = true
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            doc.leadingAnchor.constraint(equalTo: clip.leadingAnchor), doc.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            doc.topAnchor.constraint(equalTo: clip.topAnchor),
            stack.centerXAnchor.constraint(equalTo: doc.centerXAnchor), stack.widthAnchor.constraint(lessThanOrEqualTo: doc.widthAnchor), stack.widthAnchor.constraint(lessThanOrEqualToConstant: 790),
            stack.topAnchor.constraint(equalTo: doc.topAnchor), stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
        ])
        stack.setHuggingPriority(.init(100), for: .horizontal)
        clip.postsBoundsChangedNotifications = true
        lastClipSize = clip.bounds.size
        clipObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let size = self.scroll.contentView.bounds.size
                defer { self.lastClipSize = size }
                // Resizes and our own scrolling must not unpin; only the user scrolling does.
                if self.programmatic || size != self.lastClipSize { return }
                self.pinned = self.isAtBottom
            }
        }
    }
    deinit { if let o = clipObserver { NotificationCenter.default.removeObserver(o) } }
    private var clipObserver: NSObjectProtocol?
    private var lastClipSize = NSSize.zero
    private var programmatic = false

    override func layout() {
        super.layout()
        if pinned { scrollToBottom() }
    }

    required init?(coder: NSCoder) { fatalError() }

    func reset() {
        for v in stack.arrangedSubviews { stack.removeArrangedSubview(v); v.removeFromSuperview() }
        views = [:]; prints = [:]; kinds = [:]; itemCount = 0
    }

    private var isAtBottom: Bool {
        let clip = scroll.contentView
        return clip.bounds.maxY >= doc.frame.height - 24 || doc.frame.height <= clip.bounds.height
    }

    func scrollToBottom() {
        layoutSubtreeIfNeeded()
        let clip = scroll.contentView
        let y = max(0, doc.frame.height - clip.bounds.height)
        programmatic = true
        defer { programmatic = false }
        clip.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(clip)
    }

    /// Reconciles the stack with `items`; `forceBottom` is used when a different session was just shown.
    func update(_ all: [TranscriptItem], forceBottom: Bool = false) {
        let wasAtBottom = forceBottom || pinned
        pinned = wasAtBottom
        let hidden = max(0, all.count - Self.maxItems)
        let items = Array(all.suffix(Self.maxItems))
        let ctx = context()
        var desired: [NSView] = []
        var seen: Set<String> = []
        if hidden > 0 {
            notice.stringValue = "\(hidden) earlier items not shown"
            desired.append(notice)
        }
        for item in items {
            let id = item.id
            seen.insert(id)
            let kind = Self.kind(item)
            var view = views[id]
            if view == nil || kinds[id] != kind {
                view = Self.makeView(item)
                views[id] = view; kinds[id] = kind; prints[id] = nil
            }
            let fp = Self.fingerprint(item, queued: ctx.queuedUserIDs.contains(id))
            if prints[id] != fp {
                view!.configure(item, context: ctx)
                prints[id] = fp
            }
            desired.append(view!)
        }
        for id in views.keys where !seen.contains(id) { views[id] = nil; prints[id] = nil; kinds[id] = nil }
        itemCount = items.count
        if stack.arrangedSubviews != desired {
            for v in stack.arrangedSubviews where !desired.contains(where: { $0 === v }) { stack.removeArrangedSubview(v); v.removeFromSuperview() }
            for (i, v) in desired.enumerated() {
                if i < stack.arrangedSubviews.count, stack.arrangedSubviews[i] === v { continue }
                if v.superview === stack { stack.removeArrangedSubview(v) }
                stack.insertArrangedSubview(v, at: i)
                if !(v === notice) { v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -(stack.edgeInsets.left + stack.edgeInsets.right)).isActive = true }
            }
        }
        if wasAtBottom {
            // Layout settles over a pass or two; scroll after it.
            scrollToBottom()
            DispatchQueue.main.async { [weak self] in if self?.pinned == true { self?.scrollToBottom() } }
        }
    }

    private static func kind(_ i: TranscriptItem) -> String {
        switch i {
        case .user: return "user"
        case .agent: return "agent"
        case .thought: return "thought"
        case .tool: return "tool"
        case .plan: return "plan"
        case .permission: return "permission"
        case .error: return "error"
        }
    }

    private static func makeView(_ i: TranscriptItem) -> NSView & TranscriptItemView {
        switch i {
        case .user: return UserItemView()
        case .agent: return AgentItemView()
        case .thought: return ThoughtItemView()
        case .tool: return ToolItemView()
        case .plan: return PlanItemView()
        case .permission: return PermissionItemView()
        case .error: return ErrorItemView()
        }
    }

    private static func fingerprint(_ i: TranscriptItem, queued: Bool) -> Int {
        var h = Hasher()
        switch i {
        case .user(_, let t, let a): h.combine(t.count); h.combine(a); h.combine(queued)
        case .agent(_, let t), .thought(_, let t), .error(_, let t): h.combine(t.count)
        case .tool(let t):
            h.combine(t.title); h.combine(t.status.rawValue); h.combine(t.kind.rawValue); h.combine(t.text.count)
            for l in t.locations { h.combine(l.path); h.combine(l.line) }
            for d in t.diffs { h.combine(d.path); h.combine(d.newText.count); h.combine(d.oldText?.count) }
        case .plan(_, let e): for x in e { h.combine(x.content); h.combine(x.status) }
        case .permission(_, let r, let a): h.combine(r.toolCall.title); h.combine(r.options.map(\.id)); h.combine(a)
        }
        return h.finalize()
    }
}
