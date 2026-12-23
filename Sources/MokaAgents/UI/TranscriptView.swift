import AppKit
import UniformTypeIdentifiers
import MokaCore
import MokaGit

/// A Folio card: the document fill, a hairline rim, radius 12.
@MainActor class CardView: NSView {
    var fillColor: (ChromeTheme) -> NSColor = { $0.document } { didSet { refresh() } }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = UI.Radius.large
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { fatalError() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); refresh() }
    func refresh() {
        let t = ChromeTheme.current(for: self)
        layer?.backgroundColor = fillColor(t).cgColor
        layer?.borderColor = t.hairline.cgColor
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
    /// Sends the answers to a question form (nil skips it).
    var onAnswerQuestion: (UUID, [FormAnswer]?) -> Void = { _, _ in }
    /// Answers chosen but not sent yet.
    var questionDraft: (UUID) -> [FormAnswer]? = { _ in nil }
    var onQuestionDraft: (UUID, [FormAnswer]) -> Void = { _, _ in }
    /// "Review changes" on a turn's files.
    var onReview: () -> Void = {}
    /// The session's worktree is gone: its files open from the kept history instead (when there is one).
    var worktreeRemoved = false
    /// Opens a changed file (path relative to the worktree) from the session's history; nil when none was kept.
    var onOpenHistoryFile: ((String) -> Void)? = nil
    /// The agent's name at the head of each of its turns ("Codex"); nil leaves the heads out.
    var agentName: String? = nil
    /// When the session last did something: the latest turn's head says how long ago.
    var lastActivity: Date? = nil
    /// When the session would go on after the usage limit that broke off its last turn, while the user can ask for it.
    var goesOnAt: Date? = nil
    var onGoOnAfterLimit: () -> Void = {}
    /// The turn that can be undone or redone, and how many of the user's messages came after it.
    var undo: (turn: TurnUndo, later: Int)? = nil
    var onUndo: () -> Void = {}
    /// The look in effect for the transcript's appearance; `TranscriptView` fills it in before configuring items.
    var style = TranscriptStyle.resolve(for: nil)
}

@MainActor private func wrappingLabel(_ size: CGFloat = 13) -> TextBlock {
    let l = TextBlock()
    l.font = UI.Font.ui(size)
    l.textColor = TX.text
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

/// A view that reports clicks (used for the collapsible one-line rows).
@MainActor class ClickRow: NSView {
    var onClick: (() -> Void)?
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func resetCursorRects() { if onClick != nil { addCursorRect(bounds, cursor: .pointingHand) } }
}

/// A 14-pt template icon in the gutter of an activity line.
@MainActor private func lineIcon(_ name: String) -> NSImageView {
    let v = NSImageView()
    v.image = FolioAgent.icon(name, size: 14)
    v.imageScaling = .scaleProportionallyUpOrDown
    v.translatesAutoresizingMaskIntoConstraints = false
    v.setAccessibilityElement(false)
    NSLayoutConstraint.activate([v.widthAnchor.constraint(equalToConstant: 14), v.heightAnchor.constraint(equalToConstant: 14)])
    return v
}

/// The disclosure chevron at the end of an activity line: › closed, ⌄ open.
@MainActor private final class DisclosureIcon: NSImageView {
    var open = false { didSet { image = FolioAgent.icon(open ? "down" : "next", size: 13) } }
    init() {
        super.init(frame: .zero)
        image = FolioAgent.icon("next", size: 13)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(false)
        setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: 13), heightAnchor.constraint(equalToConstant: 13)])
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// Lays `content` to the right of a fixed-width gutter column holding `marker`, aligned to the first line.
@MainActor private func installGutter(_ marker: NSView, content: NSView, in outer: NSView, markerTop: CGFloat = 0, spacing: CGFloat = 0) {
    marker.translatesAutoresizingMaskIntoConstraints = false
    content.translatesAutoresizingMaskIntoConstraints = false
    outer.addSubview(marker); outer.addSubview(content)
    NSLayoutConstraint.activate([
        marker.leadingAnchor.constraint(equalTo: outer.leadingAnchor),
        marker.topAnchor.constraint(equalTo: outer.topAnchor, constant: markerTop),
        content.leadingAnchor.constraint(equalTo: outer.leadingAnchor, constant: TX.gutter + spacing),
        content.trailingAnchor.constraint(equalTo: outer.trailingAnchor),
        content.topAnchor.constraint(equalTo: outer.topAnchor),
        content.bottomAnchor.constraint(equalTo: outer.bottomAnchor),
    ])
}

/// Removes ```lang fence lines so tool output never shows raw Markdown fences, and trims blank edges.
func stripCodeFences(_ text: String) -> String {
    var lines = text.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }
    while lines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeFirst() }
    while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
    return lines.joined(separator: "\n")
}

/// The user's prompt: a Inter semibold 17 quote beside a 3-pt accent bar, its attachments and "Queued" under it.
@MainActor final class UserItemView: NSView, TranscriptItemView {
    private let text = wrappingLabel()
    private let meta = oneLineLabel(size: 12)
    private let bar = ThemedView()
    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        bar.fill = { $0.accent }
        let stack = NSStackView(views: [text, meta])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 6
        for v in [bar, stack] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: leadingAnchor), bar.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2), bar.widthAnchor.constraint(equalToConstant: TranscriptStyle.quoteBarWidth),
            stack.leadingAnchor.constraint(equalTo: bar.trailingAnchor, constant: 14), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            text.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    var quoteFont: NSFont? { text.font }
    func configure(_ item: TranscriptItem, context: TranscriptContext) {
        guard case .user(_, let t, let atts) = item else { return }
        let st = context.style
        let para = NSMutableParagraphStyle(); para.lineSpacing = 3
        text.attributedStringValue = NSAttributedString(string: t, attributes: [.font: st.quoteFont, .foregroundColor: st.chrome.text, .paragraphStyle: para])
        var parts: [String] = []
        if context.queuedUserIDs.contains(item.id) { parts.append("Queued") }
        if !atts.isEmpty { parts.append("📎 " + atts.joined(separator: ", ")) }
        meta.font = UI.Font.monoUI(12); meta.textColor = st.chrome.mutedText
        meta.stringValue = parts.joined(separator: " · ")
        meta.isHidden = parts.isEmpty
    }
}

/// The head of an agent's turn: its name in Inter semibold 19 and, on the latest turn, how long ago it last acted.
@MainActor final class AgentTurnHeadView: NSView {
    let name = oneLineLabel(size: 19)
    let time = oneLineLabel(size: 12)
    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        // The final fonts before the baseline constraint: it measures the fonts the labels have when it is made.
        name.font = UI.Font.heading(19); time.font = UI.Font.ui(12.5)
        time.alignment = .right
        time.setContentHuggingPriority(.required, for: .horizontal)
        time.setContentCompressionResistancePriority(.required, for: .horizontal)
        for v in [name, time] as [NSView] { addSubview(v) }
        NSLayoutConstraint.activate([
            name.leadingAnchor.constraint(equalTo: leadingAnchor), name.topAnchor.constraint(equalTo: topAnchor), name.bottomAnchor.constraint(equalTo: bottomAnchor),
            time.trailingAnchor.constraint(equalTo: trailingAnchor), time.firstBaselineAnchor.constraint(equalTo: name.firstBaselineAnchor),
            name.trailingAnchor.constraint(lessThanOrEqualTo: time.leadingAnchor, constant: -8),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    func configure(name agent: String, time ago: String?, style: TranscriptStyle) {
        name.font = style.agentNameFont; name.textColor = style.chrome.text
        name.stringValue = agent
        time.font = UI.Font.ui(12.5); time.textColor = style.chrome.mutedText
        time.stringValue = ago ?? ""
        time.isHidden = ago == nil
    }
}

@MainActor final class AgentItemView: NSView, TranscriptItemView {
    let text = wrappingLabel(15)
    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        pin(text, in: self, insets: NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0))
    }
    required init?(coder: NSCoder) { fatalError() }
    func configure(_ item: TranscriptItem, context: TranscriptContext) {
        guard case .agent(_, let t) = item else { return }
        let worktree = context.worktree, open = context.onOpenFile
        text.onLink = { url in
            guard let (path, line) = MarkdownRenderer.fileTarget(from: url) else { NSWorkspace.shared.open(url); return }
            let abs = path.hasPrefix("/") ? path : (path.hasPrefix("~") ? (path as NSString).expandingTildeInPath : worktree + "/" + path)
            open(abs, line)
        }
        text.attributedStringValue = MarkdownRenderer.render(t, font: context.font, codeFont: context.codeFont, blocks: blocks)
    }
    /// A reply grows many times a second: only its last block is new.
    private let blocks = MarkdownRenderer.BlockCache()
}

/// A collapsible activity line (thinking, project instructions): icon, label, chevron; the text under it when open.
@MainActor class DisclosureItemView: NSView {
    fileprivate let head = ClickRow()
    let title = oneLineLabel(size: 13)
    fileprivate let chevron = DisclosureIcon()
    fileprivate let glyph: NSImageView
    let text = wrappingLabel(12)
    fileprivate let textRow = NSView()
    private(set) var expanded = false
    init(icon: String) {
        glyph = lineIcon(icon)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let row = NSStackView(views: [glyph, title, chevron])
        row.orientation = .horizontal; row.spacing = 8; row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        head.addSubview(row)
        NSLayoutConstraint.activate([row.leadingAnchor.constraint(equalTo: head.leadingAnchor), row.trailingAnchor.constraint(lessThanOrEqualTo: head.trailingAnchor),
                                     row.topAnchor.constraint(equalTo: head.topAnchor), row.bottomAnchor.constraint(equalTo: head.bottomAnchor)])
        head.onClick = { [weak self] in self?.toggle() }
        head.setAccessibilityElement(true)
        head.setAccessibilityRole(.disclosureTriangle)
        let stack = NSStackView()
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 6
        textRow.translatesAutoresizingMaskIntoConstraints = false
        installGutter(NSView(), content: text, in: textRow, spacing: 4)
        stack.addArrangedSubview(head); stack.addArrangedSubview(textRow)
        pin(stack, in: self, insets: NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0))
        head.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        textRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        update()
    }
    required init?(coder: NSCoder) { fatalError() }
    fileprivate func update() {
        chevron.open = expanded
        textRow.isHidden = !expanded
        head.setAccessibilityLabel(title.stringValue)
        head.setAccessibilityValue(expanded ? "expanded" : "collapsed")
    }
    func toggle() { expanded.toggle(); update() }
    fileprivate func style(_ st: TranscriptStyle, bodyFont: NSFont) {
        let c = st.chrome
        title.font = UI.Font.ui(13); title.textColor = c.secondaryText
        glyph.contentTintColor = c.secondaryText
        chevron.contentTintColor = c.mutedText
        text.font = bodyFont; text.textColor = c.secondaryText
    }
}

@MainActor final class ThoughtItemView: DisclosureItemView, TranscriptItemView {
    init() { super.init(icon: "pulse"); title.stringValue = "Thinking…" }
    required init?(coder: NSCoder) { fatalError() }
    func configure(_ item: TranscriptItem, context: TranscriptContext) {
        guard case .thought(_, let t) = item else { return }
        style(context.style, bodyFont: UI.Font.ui(13))
        text.stringValue = t
        update()
    }
}

/// The project-instructions block Moka put before the first prompt: one collapsed line, the block in mono when opened.
@MainActor final class InstructionsItemView: DisclosureItemView, TranscriptItemView {
    init() { super.init(icon: "doc") }
    required init?(coder: NSCoder) { fatalError() }
    var titleText: String { title.stringValue }
    var isExpanded: Bool { expanded }
    var bodyText: String { text.stringValue }
    func configure(_ item: TranscriptItem, context: TranscriptContext) {
        guard case .instructions(_, let t, let files) = item else { return }
        style(context.style, bodyFont: UI.Font.monoUI(12))
        title.stringValue = "Project instructions · \(files.count) \(files.count == 1 ? "file" : "files")"
        text.stringValue = t
        update()
    }
}

/// One activity line per tool call: a status icon (the cup while it runs), the verb and its subject, a chevron when
/// it opens; open, a `└ summary` line and the call's diff, output or locations.
@MainActor final class ToolItemView: NSView, TranscriptItemView {
    static let previewLines = 15
    private let head = ClickRow()
    private let icon = lineIcon("done")
    private let name = oneLineLabel(size: 13)
    private let title = oneLineLabel(size: 13)
    private let spinner = MokaLoadingView()
    private let chevron = DisclosureIcon()
    private let summary = oneLineLabel(size: 12)
    private let summaryRow = NSView()
    private let body = NSStackView()
    private let outer = NSStackView()
    private var expanded = false
    private var showAll = false
    private var current: ToolCallInfo?
    private var ctx: TranscriptContext?
    private var linkTargets: [String: (String, Int)] = [:]
    private let elbow = oneLineLabel(size: 12)

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.widthAnchor.constraint(equalToConstant: 14).isActive = true
        spinner.heightAnchor.constraint(equalToConstant: 14).isActive = true
        name.setContentCompressionResistancePriority(.init(900), for: .horizontal)
        name.setContentHuggingPriority(.required, for: .horizontal)
        let spacer = NSView(); spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [icon, spinner, name, title, spacer, chevron])
        row.orientation = .horizontal; row.alignment = .centerY; row.spacing = 5
        row.setCustomSpacing(8, after: icon); row.setCustomSpacing(8, after: spinner)
        row.translatesAutoresizingMaskIntoConstraints = false
        head.addSubview(row)
        NSLayoutConstraint.activate([row.leadingAnchor.constraint(equalTo: head.leadingAnchor), row.trailingAnchor.constraint(equalTo: head.trailingAnchor),
                                     row.topAnchor.constraint(equalTo: head.topAnchor), row.bottomAnchor.constraint(equalTo: head.bottomAnchor),
                                     head.heightAnchor.constraint(greaterThanOrEqualToConstant: 18)])
        head.onClick = { [weak self] in self?.toggle() }
        head.setAccessibilityElement(true)
        head.setAccessibilityRole(.button)

        summaryRow.translatesAutoresizingMaskIntoConstraints = false
        summaryRow.addSubview(elbow); summaryRow.addSubview(summary)
        elbow.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            elbow.leadingAnchor.constraint(equalTo: summaryRow.leadingAnchor, constant: 3), elbow.firstBaselineAnchor.constraint(equalTo: summary.firstBaselineAnchor),
            summary.leadingAnchor.constraint(equalTo: summaryRow.leadingAnchor, constant: 22), summary.trailingAnchor.constraint(equalTo: summaryRow.trailingAnchor),
            summary.topAnchor.constraint(equalTo: summaryRow.topAnchor), summary.bottomAnchor.constraint(equalTo: summaryRow.bottomAnchor),
        ])
        body.orientation = .vertical; body.alignment = .leading; body.spacing = 6
        outer.orientation = .vertical; outer.alignment = .leading; outer.spacing = 6
        outer.addArrangedSubview(head); outer.addArrangedSubview(summaryRow); outer.addArrangedSubview(body)
        pin(outer, in: self, insets: NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0))
        for v in [head, summaryRow] as [NSView] { v.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true }
        body.edgeInsets = NSEdgeInsets(top: 0, left: 22, bottom: 0, right: 0)
        body.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    private var expandable: Bool {
        guard let t = current else { return false }
        return !t.diffs.isEmpty || !stripCodeFences(t.text).isEmpty || !t.locations.isEmpty
    }
    private func toggle() {
        guard expandable else { return }
        expanded.toggle(); showAll = false
        rebuildBody()
    }
    /// Test and snapshot hook: opens the line's body when it has one.
    func setExpanded(_ on: Bool) {
        guard expandable || !on else { return }
        expanded = on; showAll = false
        rebuildBody()
    }
    var nameFont: NSFont? { name.font }
    var info: ToolCallInfo? { current }
    var resultMarker: String { elbow.stringValue }
    var iconTint: NSColor? { icon.contentTintColor }

    static func displayName(_ t: ToolCallInfo) -> String {
        switch t.kind {
        case .read: return "Read"
        case .edit: return "Edit"
        case .delete: return "Delete"
        case .move: return "Move"
        case .search: return "Search"
        case .execute: return "Bash"
        case .think: return "Think"
        case .fetch: return "Fetch"
        case .switch_mode: return "Mode"
        case .other: return "Tool"
        }
    }

    /// The verb of a finished call as the line says it ("Edited", "Ran"); a running or failed call keeps the name.
    static func pastTense(_ t: ToolCallInfo) -> String {
        guard t.status == .completed else { return displayName(t) }
        switch t.kind {
        case .read: return "Read"
        case .edit: return t.diffs.count == 1 && t.diffs[0].oldText == nil ? "Created" : "Edited"
        case .delete: return "Deleted"
        case .move: return "Moved"
        case .search: return "Searched"
        case .execute: return "Ran"
        case .think: return "Thought"
        case .fetch: return "Fetched"
        case .switch_mode: return "Mode"
        case .other: return displayName(t)
        }
    }

    /// The changed lines of an edit, found as the review's diff finds them. An edit is a piece of a file, so whether
    /// its text ends with a line break says nothing about the file.
    private static func changes(old: String?, new: String) -> (old: DiffText, new: DiffText, blocks: [LineDiff.Hunk]) {
        let old = DiffText(old ?? ""), new = DiffText(new)
        return (old, new, LineDiff.compare(old: old, new: new, ignoringLastNewline: true))
    }

    static func counts(old: String?, new: String) -> (added: Int, removed: Int) {
        changes(old: old, new: new).blocks.reduce(into: (0, 0)) { $0.0 += $1.new.count; $0.1 += $1.old.count }
    }

    static func summaryText(_ t: ToolCallInfo) -> String {
        if !t.diffs.isEmpty {
            var a = 0, r = 0
            for d in t.diffs { let c = counts(old: d.oldText, new: d.newText); a += c.added; r += c.removed }
            let what = t.diffs.count == 1 ? (t.diffs[0].path as NSString).lastPathComponent : "\(t.diffs.count) files"
            let verb = t.diffs.count == 1 && t.diffs[0].oldText == nil ? "created" : "edited"
            return "\(verb) \(what) +\(a) −\(r)"
        }
        let out = stripCodeFences(t.text)
        if !out.isEmpty {
            let n = out.components(separatedBy: "\n").count
            if n == 1 { return out.count > 90 ? String(out.prefix(90)) + "…" : out }
            return "\(n) lines"
        }
        switch t.status {
        case .pending: return "waiting…"
        case .in_progress: return "running…"
        case .failed: return "failed"
        case .completed: return "no output"
        }
    }

    func configure(_ item: TranscriptItem, context: TranscriptContext) {
        guard case .tool(let t) = item else { return }
        current = t; ctx = context
        let st = context.style, c = st.chrome
        name.stringValue = Self.pastTense(t)
        var shownTitle = Self.oneLine(t.title.isEmpty ? t.kind.rawValue : t.title)
        for prefix in [Self.displayName(t), t.kind.rawValue.capitalized] where shownTitle.hasPrefix(prefix + " ") {
            shownTitle = String(shownTitle.dropFirst(prefix.count + 1)); break
        }
        title.stringValue = shownTitle
        let line = TranscriptStyle.lineKind(t.kind, t.status)
        let attrs = st.attributes(for: line)
        name.font = attrs[.font] as? NSFont; name.textColor = t.status == .failed ? c.poppy : c.text
        title.font = attrs[.font] as? NSFont; title.textColor = c.secondaryText
        spinner.stopAnimation(nil)
        switch t.status {
        case .in_progress:
            icon.isHidden = true; spinner.isHidden = false; spinner.startAnimation(nil)
        case .failed:
            icon.isHidden = false; spinner.isHidden = true; icon.image = FolioAgent.icon("close", size: 14)
        case .pending, .completed:
            icon.isHidden = false; spinner.isHidden = true; icon.image = FolioAgent.icon("done", size: 14)
        }
        icon.contentTintColor = st.bulletColor(for: line, pending: t.status == .pending)
        let result = st.attributes(for: .result)
        summary.stringValue = Self.summaryText(t)
        summary.font = result[.font] as? NSFont
        summary.textColor = t.status == .failed ? c.poppy : c.mutedText
        elbow.stringValue = st.resultMarker
        elbow.font = result[.font] as? NSFont; elbow.textColor = c.mutedText
        chevron.contentTintColor = c.mutedText
        head.setAccessibilityLabel("\(name.stringValue) \(shownTitle), \(summary.stringValue)")
        head.onClick = { [weak self] in self?.toggle() }
        head.window?.invalidateCursorRects(for: head)
        rebuildBody()
    }

    private static func oneLine(_ s: String) -> String {
        s.split(whereSeparator: \.isNewline).first.map(String.init) ?? s
    }

    private func rebuildBody() {
        chevron.isHidden = !expandable
        chevron.open = expanded
        head.setAccessibilityValue(expandable ? (expanded ? "expanded" : "collapsed") : nil)
        summaryRow.isHidden = !expanded && current?.status != .failed
        body.arrangedSubviews.forEach { body.removeArrangedSubview($0); $0.removeFromSuperview() }
        body.isHidden = true
        guard expanded, let t = current, let context = ctx else { return }
        linkTargets = [:]
        func add(_ v: NSView) { body.addArrangedSubview(v); v.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -22).isActive = true }
        for loc in t.locations {
            let abs = loc.path.hasPrefix("/") ? loc.path : context.worktree + "/" + loc.path
            var shown = loc.path
            if shown.hasPrefix(context.worktree + "/") { shown = String(shown.dropFirst(context.worktree.count + 1)) }
            let label = loc.line.map { "\(shown):\($0)" } ?? shown
            let b = NSButton(title: label, target: self, action: #selector(openLink(_:)))
            b.isBordered = false; b.alignment = .left
            b.attributedTitle = NSAttributedString(string: label, attributes: [.font: UI.Font.monoUI(12), .foregroundColor: context.style.chrome.accent])
            b.lineBreakMode = .byTruncatingMiddle
            b.setContentCompressionResistancePriority(.init(100), for: .horizontal)
            linkTargets[label] = (abs, loc.line ?? 1)
            add(b)
        }
        let cap = Self.previewLines
        var total = 0
        var shownText = NSMutableAttributedString()
        if !t.diffs.isEmpty {
            for d in t.diffs.prefix(3) {
                var lines = Self.diffLines(old: d.oldText, new: d.newText, font: context.style.bodyFont, style: context.style)
                total += lines.count
                if !showAll { lines = Array(lines.prefix(cap)) }
                for l in lines { if shownText.length > 0 { shownText.append(NSAttributedString(string: "\n")) }; shownText.append(l) }
            }
        } else {
            let lines = stripCodeFences(t.text).components(separatedBy: "\n")
            total = lines.count
            let used = showAll ? lines : Array(lines.prefix(cap))
            shownText = NSMutableAttributedString(string: used.joined(separator: "\n"), attributes: [
                .font: context.style.bodyFont, .foregroundColor: context.style.chrome.secondaryText])
        }
        if shownText.length > 0 {
            let l = wrappingLabel(12)
            l.attributedStringValue = shownText
            l.maximumNumberOfLines = 0
            add(OutputBlockView(content: l))
        }
        if total > cap, !showAll {
            let b = NSButton(title: "Show All \(total) Lines", target: self, action: #selector(revealAll))
            b.isBordered = false; b.alignment = .left
            b.attributedTitle = NSAttributedString(string: "Show All \(total) Lines", attributes: [.font: UI.Font.ui(12.5), .foregroundColor: context.style.chrome.accent])
            add(b)
        }
        body.isHidden = body.arrangedSubviews.isEmpty
    }

    @objc private func revealAll() { showAll = true; rebuildBody() }
    @objc private func openLink(_ b: NSButton) {
        if let t = linkTargets[b.title] { ctx?.onOpenFile(t.0, t.1) }
    }

    /// −/+ lines of an edit's changes, whole removed lines in poppy and added in meadow, with a mark between changes
    /// that have unchanged lines between them.
    static func diffLines(old: String?, new: String, font: NSFont, style: TranscriptStyle? = nil) -> [NSAttributedString] {
        let colours = style?.diffColours ?? (added: TX.added, deleted: TX.deleted)
        func line(_ prefix: String, _ l: Substring, _ c: NSColor) -> NSAttributedString {
            NSAttributedString(string: prefix + l, attributes: [.font: font, .foregroundColor: c, .backgroundColor: c.withAlphaComponent(0.12)])
        }
        let (old, new, blocks) = changes(old: old, new: new)
        var out: [NSAttributedString] = []
        for block in blocks {
            if !out.isEmpty { out.append(NSAttributedString(string: "⋯", attributes: [.font: font, .foregroundColor: style?.chrome.mutedText ?? TX.dim])) }
            out += block.old.map { line("− ", old.lines[$0], colours.deleted) } + block.new.map { line("+ ", new.lines[$0], colours.added) }
        }
        return out
    }
}

@MainActor final class PlanItemView: NSView, TranscriptItemView {
    private let stack = NSStackView()
    override init(frame: NSRect) {
        super.init(frame: frame)
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 6
        pin(stack, in: self, insets: NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0))
    }
    required init?(coder: NSCoder) { fatalError() }
    func configure(_ item: TranscriptItem, context: TranscriptContext) {
        guard case .plan(_, let entries) = item else { return }
        let c = context.style.chrome
        stack.arrangedSubviews.forEach { stack.removeArrangedSubview($0); $0.removeFromSuperview() }
        let done = entries.filter { $0.status == "completed" }.count
        let head = oneLineLabel(size: 13, weight: .semibold, color: c.text)
        head.stringValue = "Plan  \(done)/\(entries.count)"
        let headIcon = lineIcon("steps"); headIcon.contentTintColor = c.secondaryText
        let headRow = NSStackView(views: [headIcon, head]); headRow.spacing = 8; headRow.alignment = .centerY
        stack.addArrangedSubview(headRow)
        for e in entries {
            let iconName: String, color: NSColor, tint: NSColor
            switch e.status {
            case "completed": iconName = "done"; color = c.mutedText; tint = c.meadow
            case "in_progress": iconName = "pulse"; color = c.text; tint = c.accent
            default: iconName = "done"; color = c.text; tint = c.hairline
            }
            let l = wrappingLabel(13)
            l.attributedStringValue = NSAttributedString(string: e.content, attributes: [
                .font: UI.Font.ui(13), .foregroundColor: color,
                .strikethroughStyle: e.status == "completed" ? NSUnderlineStyle.single.rawValue : 0])
            let mark = lineIcon(iconName); mark.contentTintColor = tint
            mark.setAccessibilityElement(true); mark.setAccessibilityLabel(e.status.replacingOccurrences(of: "_", with: " "))
            let row = NSView(); row.translatesAutoresizingMaskIntoConstraints = false
            installGutter(mark, content: l, in: row, markerTop: 2, spacing: 4)
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }
}

/// A permission the agent waits for: a card with the call and its options (the allowing one primary), the answer
/// once given. The rim is the accent while it waits.
@MainActor final class PermissionItemView: CardView, TranscriptItemView {
    private let title = wrappingLabel(13)
    private let buttons = NSStackView()
    private let result = oneLineLabel(size: 12)
    private var permissionID: UUID?
    private var onAnswer: ((UUID, String?) -> Void)?
    private var optionIDs: [String] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        buttons.orientation = .horizontal; buttons.spacing = 8; buttons.alignment = .centerY
        buttons.setContentHuggingPriority(.required, for: .horizontal)
        title.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        let col = NSStackView(views: [title, buttons, result])
        col.orientation = .vertical; col.spacing = 10; col.alignment = .leading
        pin(col, in: self, insets: NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16))
        title.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func refresh() {
        super.refresh()
        let t = ChromeTheme.current(for: self)
        layer?.borderColor = (answered ? t.hairline : t.accent).cgColor
    }
    private var answered = false

    func configure(_ item: TranscriptItem, context: TranscriptContext) {
        guard case .permission(let id, let req, let answer) = item else { return }
        let c = context.style.chrome
        permissionID = id
        onAnswer = context.onAnswer
        answered = answer != nil
        let what = req.toolCall.title.isEmpty ? req.toolCall.kind.rawValue : req.toolCall.title
        title.attributedStringValue = {
            let s = NSMutableAttributedString(string: "Allow ", attributes: [.font: UI.Font.ui(13, .semibold), .foregroundColor: c.text])
            s.append(NSAttributedString(string: what + "?", attributes: [.font: UI.Font.monoUI(12.5), .foregroundColor: c.text]))
            return s
        }()
        buttons.arrangedSubviews.forEach { buttons.removeArrangedSubview($0); $0.removeFromSuperview() }
        optionIDs = req.options.map(\.id)
        result.font = UI.Font.ui(12.5); result.textColor = c.mutedText
        if let answer {
            buttons.isHidden = true
            result.isHidden = false
            let name = req.options.first { $0.id == answer }?.name
            result.stringValue = answer == "cancelled" ? "Canceled" : (name.map { "Answered: \($0)" } ?? "Answered")
        } else {
            buttons.isHidden = false
            result.isHidden = true
            for (i, o) in req.options.enumerated() {
                let b = FolioButton(o.kind.hasPrefix("allow") ? .primary : .secondary, title: o.name, compact: true, target: self, action: #selector(pick(_:)))
                b.tag = i
                buttons.addArrangedSubview(b)
            }
        }
        refresh()
    }

    @objc private func pick(_ b: NSButton) {
        guard let id = permissionID, optionIDs.indices.contains(b.tag) else { return }
        onAnswer?(id, optionIDs[b.tag])
    }
}

@MainActor final class ErrorItemView: NSView, TranscriptItemView {
    private let text = wrappingLabel(13)
    private let mark = lineIcon("close")
    override init(frame: NSRect) {
        super.init(frame: frame)
        mark.setAccessibilityElement(true); mark.setAccessibilityLabel("Error")
        installGutter(mark, content: text, in: self, markerTop: 1, spacing: 4)
    }
    required init?(coder: NSCoder) { fatalError() }
    func configure(_ item: TranscriptItem, context: TranscriptContext) {
        guard case .error(_, let t) = item else { return }
        let poppy = context.style.chrome.poppy
        text.font = UI.Font.ui(13); text.textColor = poppy
        mark.contentTintColor = poppy
        text.stringValue = t
    }
}

/// A quiet line about the session itself: what Moka did when a turn broke off.
@MainActor final class NoteItemView: NSView, TranscriptItemView {
    private let text = wrappingLabel(13)
    private let mark = lineIcon("info.circle")
    override init(frame: NSRect) {
        super.init(frame: frame)
        mark.setAccessibilityElement(true); mark.setAccessibilityLabel("Note")
        installGutter(mark, content: text, in: self, markerTop: 1, spacing: 4)
    }
    required init?(coder: NSCoder) { fatalError() }
    func configure(_ item: TranscriptItem, context: TranscriptContext) {
        guard case .note(_, let t) = item else { return }
        text.font = UI.Font.ui(13); text.textColor = context.style.chrome.secondaryText
        mark.contentTintColor = context.style.chrome.mutedText
        text.stringValue = t
    }
}

/// Under a turn that a usage limit broke off: has the session go on by itself once the limit resets.
@MainActor final class LimitResetView: NSView {
    private let button = FolioButton(.secondary, title: "", compact: true, target: nil, action: nil)
    private var onGoOn: () -> Void = {}
    var title: String { button.title }
    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        button.target = self; button.action = #selector(tap)
        button.toolTip = "Moka tells the agent to go on when the usage limit resets"
        button.translatesAutoresizingMaskIntoConstraints = false
        addSubview(button)
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: leadingAnchor, constant: TX.gutter + 4),
            button.topAnchor.constraint(equalTo: topAnchor), button.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    func configure(at time: Date, context: TranscriptContext) {
        button.title = time > Date() ? "Go On at " + time.formatted(date: .omitted, time: .shortened) : "Go On"
        onGoOn = context.onGoOnAfterLimit
    }
    @objc func tap() { onGoOn() }
}

/// A rounded block on the faint fill that holds a diff or a tool's output.
@MainActor final class OutputBlockView: NSView {
    init(content: NSView) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = UI.Radius.medium
        layer?.cornerCurve = .continuous
        pin(content, in: self, insets: NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12))
    }
    required init?(coder: NSCoder) { fatalError() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); refresh() }
    func refresh() { layer?.backgroundColor = ChromeTheme.current(for: self).fill.cgColor }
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
    private let notice = oneLineLabel(size: 11, color: UI.secondaryText)
    private var views: [String: NSView] = [:]
    private var prints: [String: Int] = [:]
    private var kinds: [String: String] = [:]
    private(set) var itemCount = 0
    /// Keep the visible items for appearance changes without sharing the session's full transcript buffer.
    private var lastItems: [TranscriptItem] = []
    private var lastHidden = 0
    private var lastRunning = false
    private var countedDiffs: [String: (revision: UUID, files: [TurnFile])] = [:]
    private(set) var diffLineCountComputations = 0
    private(set) var configuredItemCount = 0
    var retainedItemCount: Int { lastItems.count }
    private var renderedKey: String?
    private var themeObserver: NSObjectProtocol?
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
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: UI.Space.s, left: 0, bottom: 0, right: 0)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = TX.gap
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 24, right: 20)
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        scroll.documentView = doc
        addSubview(scroll)
        let clip = scroll.contentView
        let readingWidth = stack.widthAnchor.constraint(equalTo: doc.widthAnchor); readingWidth.priority = .init(490); readingWidth.isActive = true   // under the window's stay-put 500
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            doc.leadingAnchor.constraint(equalTo: clip.leadingAnchor), doc.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            doc.topAnchor.constraint(equalTo: clip.topAnchor),
            stack.centerXAnchor.constraint(equalTo: doc.centerXAnchor), stack.widthAnchor.constraint(lessThanOrEqualTo: doc.widthAnchor), stack.widthAnchor.constraint(lessThanOrEqualToConstant: TX.column + 40),
            stack.topAnchor.constraint(equalTo: doc.topAnchor), stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
        ])
        stack.setHuggingPriority(.init(100), for: .horizontal)
        themeObserver = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restyleIfNeeded() }
        }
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
    deinit {
        if let o = clipObserver { NotificationCenter.default.removeObserver(o) }
        if let o = themeObserver { NotificationCenter.default.removeObserver(o) }
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); restyleIfNeeded() }

    /// Re-renders the items when the look in effect changed (another theme, light or dark).
    private func restyleIfNeeded() {
        guard renderedKey != nil, renderedKey != TranscriptStyle.resolve(for: self).renderKey else { return }
        render(lastItems, hidden: lastHidden, forceBottom: false, running: lastRunning)
    }
    private var clipObserver: NSObjectProtocol?
    private var lastClipSize = NSSize.zero
    private var programmatic = false

    override func layout() {
        super.layout()
        guard pinned else { return }
        // This view is being laid out, so it must not lay itself out again (AppKit's layout recursion, which can leave
        // the views around a hosted transcript, such as a workflow step's Transcript tab, with wrong frames). The
        // scroll view is not laid out yet: laying it out here gives the document its height before scrolling.
        scroll.layoutSubtreeIfNeeded()
        scrollToBottom(layoutFirst: false)
    }

    required init?(coder: NSCoder) { fatalError() }

    func reset() {
        for v in stack.arrangedSubviews { stack.removeArrangedSubview(v); v.removeFromSuperview() }
        views = [:]; prints = [:]; kinds = [:]; itemCount = 0
        lastItems = []; lastHidden = 0; renderedKey = nil
        countedDiffs.removeAll()
    }

    private var isAtBottom: Bool {
        let clip = scroll.contentView
        return clip.bounds.maxY >= doc.frame.height - 24 || doc.frame.height <= clip.bounds.height
    }

    func scrollToBottom(layoutFirst: Bool = true) {
        if layoutFirst { layoutSubtreeIfNeeded() }
        let clip = scroll.contentView
        let y = max(0, doc.frame.height - clip.bounds.height)
        programmatic = true
        defer { programmatic = false }
        clip.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(clip)
    }

    /// One element of the stack: a transcript item or the files-changed card closing a turn.
    private struct Entry {
        var id: String
        var kind: String
        var fingerprint: Int
        var make: () -> NSView
        var apply: (NSView) -> Void
    }

    /// Files an agent edited during each turn (keyed by the index of the turn's last item): path (as reported) and added lines.
    private func turnFiles(_ items: [TranscriptItem], running: Bool) -> [Int: [TurnFile]] {
        var out: [Int: [TurnFile]] = [:]
        var current: [String: Int] = [:]
        var removedBy: [String: Int] = [:]
        var order: [String] = []
        var visibleDiffs: [String: (revision: UUID, files: [TurnFile])] = [:]
        func flush(_ at: Int) {
            if !order.isEmpty { out[at] = order.map { TurnFile(path: $0, added: current[$0] ?? 0, removed: removedBy[$0] ?? 0) } }
            current = [:]; removedBy = [:]; order = []
        }
        for (i, item) in items.enumerated() {
            switch item {
            case .user: if i > 0 { flush(i - 1) }
            case .tool(let t) where !t.diffs.isEmpty:
                let files: [TurnFile]
                if let cached = countedDiffs[t.id], cached.revision == t.diffRevision {
                    files = cached.files
                } else {
                    diffLineCountComputations += 1
                    files = t.diffs.map { diff in
                        let n = ToolItemView.counts(old: diff.oldText, new: diff.newText)
                        return TurnFile(path: diff.path, added: n.added, removed: n.removed)
                    }
                }
                visibleDiffs[t.id] = (t.diffRevision, files)
                for file in files {
                    if current[file.path] == nil { order.append(file.path) }
                    current[file.path, default: 0] += file.added
                    removedBy[file.path, default: 0] += file.removed
                }
            default: break
            }
        }
        countedDiffs = visibleDiffs
        if !running, !items.isEmpty { flush(items.count - 1) }
        return out
    }

    /// Reconciles the stack with `items`; `forceBottom` is used when a different session was just shown.
    func update(_ all: [TranscriptItem], forceBottom: Bool = false, running: Bool = false) {
        lastItems = Array(all.suffix(Self.maxItems))
        lastHidden = all.count - lastItems.count
        lastRunning = running
        render(lastItems, hidden: lastHidden, forceBottom: forceBottom, running: running)
    }

    private func render(_ items: [TranscriptItem], hidden: Int, forceBottom: Bool, running: Bool) {
        let wasAtBottom = forceBottom || pinned
        pinned = wasAtBottom
        let style = TranscriptStyle.resolve(for: self)
        if let key = renderedKey, key != style.renderKey { views = [:]; prints = [:]; kinds = [:] }  // rebuilt in the new look
        renderedKey = style.renderKey
        var ctx = context()
        ctx.style = style
        if let f = style.attributes(for: .prose)[.font] as? NSFont { ctx.font = f }
        var entries: [Entry] = []
        var turns = turnFiles(items, running: running)
        let undoAt = ctx.undo.flatMap { Self.turnEnd(items, later: $0.later) }
        if let undoAt, let undo = ctx.undo, turns[undoAt] == nil { turns[undoAt] = undo.turn.files }
        let heads = Self.turnHeads(items)
        let lastHead = heads.max()
        for (index, item) in items.enumerated() {
            let id = item.id
            if let agent = ctx.agentName, heads.contains(index) {
                // The agent's name opens each of its turns; the latest says how long ago it acted.
                let ago = index == lastHead ? ctx.lastActivity.map { Self.ago($0) } : nil
                var h = Hasher(); h.combine(agent); h.combine(ago)
                entries.append(Entry(id: "head-" + id, kind: "head", fingerprint: h.finalize(), make: { AgentTurnHeadView() },
                                     apply: { ($0 as? AgentTurnHeadView)?.configure(name: agent, time: ago, style: ctx.style) }))
            }
            entries.append(Entry(id: id, kind: Self.kind(item), fingerprint: Self.fingerprint(item, queued: ctx.queuedUserIDs.contains(id)),
                                 make: { Self.makeView(item) }, apply: { ($0 as? TranscriptItemView)?.configure(item, context: ctx) }))
            if let files = turns[index] {
                let undo = index == undoAt ? ctx.undo?.turn : nil
                var h = Hasher(); for f in files { h.combine(f.path); h.combine(f.added); h.combine(f.removed) }
                h.combine(undo?.undone); h.combine(undo?.files.count)
                entries.append(Entry(id: "turn-" + id, kind: "turn", fingerprint: h.finalize(), make: { TurnSummaryView() },
                                     apply: { ($0 as? TurnSummaryView)?.configure(files: files, undo: undo, context: ctx) }))
            }
        }
        if let time = ctx.goesOnAt {
            entries.append(Entry(id: "limit", kind: "limit", fingerprint: time.hashValue, make: { LimitResetView() },
                                 apply: { ($0 as? LimitResetView)?.configure(at: time, context: ctx) }))
        }
        var desired: [NSView] = []
        var seen: Set<String> = []
        if hidden > 0 {
            notice.stringValue = "\(hidden) earlier items not shown"
            desired.append(notice)
        }
        for e in entries {
            seen.insert(e.id)
            var view = views[e.id]
            if view == nil || kinds[e.id] != e.kind {
                view = e.make()
                views[e.id] = view; kinds[e.id] = e.kind; prints[e.id] = nil
            }
            if prints[e.id] != e.fingerprint {
                e.apply(view!)
                configuredItemCount += 1
                prints[e.id] = e.fingerprint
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
        // Activity lines read as one compact run under the agent's name; prose and cards get the full gap.
        for (i, v) in desired.enumerated() where i + 1 < desired.count {
            let a = entries.indices.contains(i - (hidden > 0 ? 1 : 0)) ? entries[i - (hidden > 0 ? 1 : 0)].kind : ""
            let b = entries.indices.contains(i + 1 - (hidden > 0 ? 1 : 0)) ? entries[i + 1 - (hidden > 0 ? 1 : 0)].kind : ""
            let gap = Self.spacing(after: a, before: b)
            if stack.customSpacing(after: v) != gap { stack.setCustomSpacing(gap, after: v) }
        }
        if wasAtBottom {
            // Layout settles over a pass or two; scroll after it.
            scrollToBottom()
            DispatchQueue.main.async { [weak self] in if self?.pinned == true { self?.scrollToBottom() } }
        }
    }

    static let activityKinds: Set<String> = ["tool", "thought", "instructions"]
    /// The gap between two entries: tight between activity lines and under a turn's head, 14 before its prose.
    /// The last item of the turn that `later` of the user's messages follow; nil when it is not shown.
    static func turnEnd(_ items: [TranscriptItem], later: Int) -> Int? {
        guard later > 0 else { return items.indices.last }
        let messages = items.indices.filter { if case .user = items[$0] { return true } else { return false } }
        guard messages.count >= later, messages[messages.count - later] > 0 else { return nil }
        return messages[messages.count - later] - 1
    }

    static func spacing(after a: String, before b: String) -> CGFloat {
        if a == "head" { return activityKinds.contains(b) ? 10 : 8 }
        if activityKinds.contains(a) && activityKinds.contains(b) { return 12 }
        if activityKinds.contains(a) && b == "agent" { return 14 }
        if b == "turn" { return 16 }
        return TX.gap
    }

    /// Indices of the items that open an agent's turn: the first item after each prompt (and the first item when the
    /// transcript does not start with one) that is not the user's.
    static func turnHeads(_ items: [TranscriptItem]) -> Set<Int> {
        var out: Set<Int> = []
        var open = true
        for (i, item) in items.enumerated() {
            switch item {
            case .user: open = true
            case .instructions: continue
            default: if open { out.insert(i); open = false }
            }
        }
        return out
    }

    /// "2m ago", "now".
    static func ago(_ d: Date, now: Date = Date()) -> String {
        let r = SessionFormat.relative(d, now: now)
        return r == "now" ? "just now" : r + " ago"
    }

    private static func kind(_ i: TranscriptItem) -> String {
        switch i {
        case .user: return "user"
        case .agent: return "agent"
        case .thought: return "thought"
        case .tool: return "tool"
        case .plan: return "plan"
        case .permission: return "permission"
        case .question: return "question"
        case .error: return "error"
        case .note: return "note"
        case .instructions: return "instructions"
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
        case .question: return QuestionItemView()
        case .error: return ErrorItemView()
        case .note: return NoteItemView()
        case .instructions: return InstructionsItemView()
        }
    }

    private static func fingerprint(_ i: TranscriptItem, queued: Bool) -> Int {
        var h = Hasher()
        switch i {
        case .user(_, let t, let a): h.combine(t.utf8.count); h.combine(a); h.combine(queued)
        case .agent(_, let t), .thought(_, let t), .error(_, let t), .note(_, let t): h.combine(t.utf8.count)
        case .tool(let t):
            h.combine(t.title); h.combine(t.status.rawValue); h.combine(t.kind.rawValue)
            h.combine(t.textRevision); h.combine(t.diffRevision)
            for l in t.locations { h.combine(l.path); h.combine(l.line) }
        case .plan(_, let e): for x in e { h.combine(x.content); h.combine(x.status) }
        case .permission(_, let r, let a): h.combine(r.toolCall.title); h.combine(r.options.map(\.id)); h.combine(a)
        case .question(_, let f, let o): h.combine(f.questions.count); h.combine(o.map { "\($0)" })
        case .instructions(_, let t, let f): h.combine(t.count); h.combine(f)
        }
        return h.finalize()
    }
}

extension TranscriptView {
    private var toolViews: [ToolItemView] { stack.arrangedSubviews.compactMap { $0 as? ToolItemView } }
    /// Test hooks.
    var isRendered: Bool { renderedKey != nil }
    var toolNameFontsForTesting: [NSFont] { toolViews.compactMap(\.nameFont) }
    var resultMarkersForTesting: [String] { toolViews.map(\.resultMarker) }
    /// Opens the tool lines `which` accepts (snapshots).
    func expandForTesting(_ which: (ToolCallInfo) -> Bool) { toolViews.forEach { if let t = $0.info, which(t) { $0.setExpanded(true) } } }
}
