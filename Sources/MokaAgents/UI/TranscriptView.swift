import AppKit
import UniformTypeIdentifiers
import MokaCore

/// Rounded card background that follows light/dark.
@MainActor class CardView: NSView {
    var fillColor: (ChromeTheme) -> NSColor = { $0.panel } { didSet { refresh() } }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = UI.Radius.large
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
    /// Sends the answers to a question form (nil skips it).
    var onAnswerQuestion: (UUID, [FormAnswer]?) -> Void = { _, _ in }
    /// Answers chosen but not sent yet.
    var questionDraft: (UUID) -> [FormAnswer]? = { _ in nil }
    var onQuestionDraft: (UUID, [FormAnswer]) -> Void = { _, _ in }
    /// "All Changes" on a turn card.
    var onReview: () -> Void = {}
    /// The session's worktree is gone: its files open from the kept history instead (when there is one).
    var worktreeRemoved = false
    /// Opens a changed file (path relative to the worktree) from the session's history; nil when none was kept.
    var onOpenHistoryFile: ((String) -> Void)? = nil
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

private func gutterGlyph(_ s: String, color: NSColor = TX.secondary, size: CGFloat = 10) -> NSTextField {
    let l = NSTextField(labelWithString: s)
    l.font = UI.Font.ui(size)
    l.textColor = color
    l.alignment = .center
    l.translatesAutoresizingMaskIntoConstraints = false
    l.setContentHuggingPriority(.required, for: .horizontal)
    l.widthAnchor.constraint(equalToConstant: TX.gutter).isActive = true
    return l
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

@MainActor final class UserItemView: NSView, TranscriptItemView {
    private let text = wrappingLabel()
    private let meta = oneLineLabel(size: 11, color: TX.secondary)
    private let stack = NSStackView()
    private let block = CardView(frame: .zero)
    override init(frame: NSRect) {
        super.init(frame: frame)
        block.fillColor = { $0.hover.withAlphaComponent($0.hover.alphaComponent * ($0.isDark ? 0.55 : 0.7)) }
        block.layer?.borderWidth = 0
        block.layer?.cornerRadius = UI.Radius.medium
        text.textColor = TX.text
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = TX.s2
        stack.addArrangedSubview(text); stack.addArrangedSubview(meta)
        pin(stack, in: block, insets: NSEdgeInsets(top: TX.s3, left: 0, bottom: TX.s3, right: TX.s4))
        text.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        let marker = gutterGlyph("›", color: TX.secondary, size: 15)
        block.addSubview(marker)
        marker.leadingAnchor.constraint(equalTo: block.leadingAnchor, constant: 2).isActive = true
        marker.topAnchor.constraint(equalTo: block.topAnchor, constant: TX.s3 - 2).isActive = true
        stack.leadingAnchor.constraint(equalTo: block.leadingAnchor, constant: TX.gutter + 2).isActive = true
        pin(block, in: self, insets: NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0))
        // Re-pin the stack's leading edge (pin() added its own with inset 0).
        for c in block.constraints where c.firstItem === stack && c.firstAttribute == .leading && c.constant == 0 { c.isActive = false }
    }
    required init?(coder: NSCoder) { fatalError() }
    /// Roast: the message sits on `fill` with the interface font; other themes keep the tinted block.
    private func applyRoast(_ style: TranscriptStyle) {
        guard style.roast != nil else { return }
        block.fillColor = { $0.fill }
        block.layer?.cornerRadius = 12
        block.layer?.cornerCurve = .continuous
        text.font = UI.Font.ui(14)
        text.textColor = style.chrome.text
        meta.font = UI.Font.monoUI(10.5)
    }
    func configure(_ item: TranscriptItem, context: TranscriptContext) {
        guard case .user(_, let t, let atts) = item else { return }
        applyRoast(context.style)
        text.stringValue = t
        var parts: [String] = []
        if context.queuedUserIDs.contains(item.id) { parts.append("Queued") }
        if !atts.isEmpty { parts.append("📎 " + atts.joined(separator: ", ")) }
        meta.stringValue = parts.joined(separator: " · ")
        meta.isHidden = parts.isEmpty
    }
}

@MainActor final class AgentItemView: NSView, TranscriptItemView {
    let text = wrappingLabel(14)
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
        text.attributedStringValue = MarkdownRenderer.render(t, font: context.font, codeFont: context.codeFont)
    }
}

@MainActor final class ThoughtItemView: NSView, TranscriptItemView {
    private let head = ClickRow()
    private let title = oneLineLabel(size: 12, color: TX.dim)
    private let chevron = oneLineLabel(size: 10, color: TX.dim)
    private let glyph = gutterGlyph("∴", color: TX.dim, size: 14)
    private let text = wrappingLabel(12)
    private var expanded = false
    private let stack = NSStackView()
    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        title.stringValue = "Thinking…"
        title.font = UI.Font.ui(UI.Font.body).italic()
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        chevron.font = UI.Font.ui(UI.Font.caption); chevron.alignment = .center
        chevron.widthAnchor.constraint(equalToConstant: 12).isActive = true
        let row = NSStackView(views: [glyph, title, chevron])
        row.orientation = .horizontal; row.spacing = 0; row.alignment = .firstBaseline
        row.translatesAutoresizingMaskIntoConstraints = false
        head.addSubview(row)
        NSLayoutConstraint.activate([row.leadingAnchor.constraint(equalTo: head.leadingAnchor), row.trailingAnchor.constraint(equalTo: head.trailingAnchor),
                                     row.topAnchor.constraint(equalTo: head.topAnchor), row.bottomAnchor.constraint(equalTo: head.bottomAnchor)])
        head.onClick = { [weak self] in self?.flip() }
        text.textColor = TX.secondary
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = TX.s2
        let textRow = NSView(); textRow.translatesAutoresizingMaskIntoConstraints = false
        installGutter(NSView(), content: text, in: textRow)
        textRow.isHidden = true
        self.textRow = textRow
        stack.addArrangedSubview(head); stack.addArrangedSubview(textRow)
        pin(stack, in: self, insets: NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0))
        head.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        textRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        update()
    }
    required init?(coder: NSCoder) { fatalError() }
    private func update() {
        chevron.stringValue = expanded ? "▾" : "▸"
        textRow?.isHidden = !expanded
    }
    private var textRow: NSView?
    private func flip() { expanded.toggle(); update() }
    func configure(_ item: TranscriptItem, context: TranscriptContext) {
        guard case .thought(_, let t) = item else { return }
        if context.style.roast != nil {
            let st = context.style
            title.font = UI.Font.monoUI(12); title.textColor = st.chrome.secondaryText
            chevron.textColor = st.chrome.secondaryText
            text.font = UI.Font.monoUI(11.5); text.textColor = st.chrome.secondaryText
            glyph.textColor = st.chrome.secondaryText; glyph.font = UI.Font.monoUI(12)
        }
        text.stringValue = t
    }
}

/// The project-instructions block Moka put before the first prompt: one collapsed line, the block in mono when opened.
@MainActor final class InstructionsItemView: NSView, TranscriptItemView {
    private let head = ClickRow()
    private let title = oneLineLabel(size: 12, color: TX.dim)
    private let chevron = oneLineLabel(size: 10, color: TX.dim)
    private let glyph = gutterGlyph("§", color: TX.dim, size: 13)
    private let text = wrappingLabel(12)
    private let textRow = NSView()
    private let stack = NSStackView()
    private var expanded = false
    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        title.font = UI.Font.ui(UI.Font.body)
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        chevron.font = UI.Font.ui(UI.Font.caption); chevron.alignment = .center
        chevron.widthAnchor.constraint(equalToConstant: 12).isActive = true
        let row = NSStackView(views: [glyph, title, chevron])
        row.orientation = .horizontal; row.spacing = 0; row.alignment = .firstBaseline
        row.translatesAutoresizingMaskIntoConstraints = false
        head.addSubview(row)
        NSLayoutConstraint.activate([row.leadingAnchor.constraint(equalTo: head.leadingAnchor), row.trailingAnchor.constraint(equalTo: head.trailingAnchor),
                                     row.topAnchor.constraint(equalTo: head.topAnchor), row.bottomAnchor.constraint(equalTo: head.bottomAnchor)])
        head.onClick = { [weak self] in self?.toggle() }
        text.font = UI.Font.monoUI(11.5)
        text.textColor = TX.secondary
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = TX.s2
        textRow.translatesAutoresizingMaskIntoConstraints = false
        installGutter(NSView(), content: text, in: textRow)
        stack.addArrangedSubview(head); stack.addArrangedSubview(textRow)
        pin(stack, in: self, insets: NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0))
        head.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        textRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        update()
    }
    required init?(coder: NSCoder) { fatalError() }
    private func update() {
        chevron.stringValue = expanded ? "▾" : "▸"
        textRow.isHidden = !expanded
    }
    func toggle() { expanded.toggle(); update() }
    var titleText: String { title.stringValue }
    var isExpanded: Bool { expanded }
    var bodyText: String { text.stringValue }
    func configure(_ item: TranscriptItem, context: TranscriptContext) {
        guard case .instructions(_, let t, let files) = item else { return }
        if context.style.roast != nil {
            let st = context.style
            title.font = UI.Font.monoUI(12); title.textColor = st.chrome.secondaryText
            chevron.textColor = st.chrome.secondaryText
            text.textColor = st.chrome.secondaryText
            glyph.textColor = st.chrome.secondaryText; glyph.font = UI.Font.monoUI(12)
        }
        title.stringValue = "Project instructions · \(files.count) \(files.count == 1 ? "file" : "files")"
        text.stringValue = t
    }
}

/// One compact line per tool call: `● Name  title … ✓ ▸`, a dim `⎿ summary` line, and an optional inline body.
@MainActor final class ToolItemView: NSView, TranscriptItemView {
    static let previewLines = 15
    private let head = ClickRow()
    private let bullet = gutterGlyph("●", size: 8)
    private let name = oneLineLabel(size: 12, weight: .semibold, color: TX.text)
    private let title = oneLineLabel(size: 12, color: TX.secondary)
    private let state = oneLineLabel(size: 12, color: TX.secondary)
    private let spinner = MokaLoadingView()
    private let chevron = oneLineLabel(size: 10, color: TX.dim)
    private let summary = oneLineLabel(size: 11, color: TX.dim)
    private let summaryRow = NSView()
    private let body = NSStackView()
    private let outer = NSStackView()
    private var expanded = false
    private var showAll = false
    private var current: ToolCallInfo?
    private var ctx: TranscriptContext?
    private var linkTargets: [String: (String, Int)] = [:]
    private let elbow = gutterGlyph("⎿", color: TX.dim, size: 11)

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.widthAnchor.constraint(equalToConstant: 12).isActive = true
        spinner.heightAnchor.constraint(equalToConstant: 12).isActive = true
        chevron.alignment = .center
        chevron.font = UI.Font.ui(UI.Font.caption)
        chevron.widthAnchor.constraint(equalToConstant: 12).isActive = true
        for l in [state, chevron] { l.setContentHuggingPriority(.required, for: .horizontal); l.setContentCompressionResistancePriority(.required, for: .horizontal) }
        name.setContentCompressionResistancePriority(.init(900), for: .horizontal)
        name.setContentHuggingPriority(.required, for: .horizontal)
        let row = NSStackView(views: [bullet, name, title, spinner, state, chevron])
        row.orientation = .horizontal; row.alignment = .firstBaseline; row.spacing = 6
        row.setCustomSpacing(0, after: bullet)
        row.translatesAutoresizingMaskIntoConstraints = false
        head.addSubview(row)
        NSLayoutConstraint.activate([row.leadingAnchor.constraint(equalTo: head.leadingAnchor), row.trailingAnchor.constraint(equalTo: head.trailingAnchor),
                                     row.topAnchor.constraint(equalTo: head.topAnchor), row.bottomAnchor.constraint(equalTo: head.bottomAnchor)])
        head.onClick = { [weak self] in self?.toggle() }

        summaryRow.translatesAutoresizingMaskIntoConstraints = false
        summaryRow.addSubview(elbow); summaryRow.addSubview(summary)
        NSLayoutConstraint.activate([
            elbow.leadingAnchor.constraint(equalTo: summaryRow.leadingAnchor), elbow.firstBaselineAnchor.constraint(equalTo: summary.firstBaselineAnchor),
            summary.leadingAnchor.constraint(equalTo: elbow.trailingAnchor), summary.trailingAnchor.constraint(equalTo: summaryRow.trailingAnchor),
            summary.topAnchor.constraint(equalTo: summaryRow.topAnchor), summary.bottomAnchor.constraint(equalTo: summaryRow.bottomAnchor),
        ])
        body.orientation = .vertical; body.alignment = .leading; body.spacing = TX.s2
        outer.orientation = .vertical; outer.alignment = .leading; outer.spacing = TX.s1
        outer.addArrangedSubview(head); outer.addArrangedSubview(summaryRow); outer.addArrangedSubview(body)
        pin(outer, in: self, insets: NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0))
        for v in [head, summaryRow] as [NSView] { v.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true }
        body.edgeInsets = NSEdgeInsets(top: 0, left: TX.gutter, bottom: 0, right: 0)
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

    static func counts(old: String?, new: String) -> (added: Int, removed: Int) {
        func lines(_ s: String) -> [Substring] {
            var p = s.split(separator: "\n", omittingEmptySubsequences: false)
            if p.last == "" { p.removeLast() }
            return p
        }
        let o = old.map(lines) ?? [], n = lines(new)
        var p = 0
        while p < o.count, p < n.count, o[p] == n[p] { p += 1 }
        var s = 0
        while s < o.count - p, s < n.count - p, o[o.count - 1 - s] == n[n.count - 1 - s] { s += 1 }
        return (n.count - p - s, o.count - p - s)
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
        name.stringValue = Self.displayName(t)
        var shownTitle = Self.oneLine(t.title.isEmpty ? t.kind.rawValue : t.title)
        for prefix in [name.stringValue, t.kind.rawValue.capitalized] where shownTitle.hasPrefix(prefix + " ") {
            shownTitle = String(shownTitle.dropFirst(prefix.count + 1)); break
        }
        title.stringValue = shownTitle
        spinner.stopAnimation(nil)
        state.isHidden = false
        let st = context.style
        var line = TranscriptStyle.lineKind(t.kind, t.status)
        if st.roast == nil, line == .thinking { line = .toolUse }  // today a think call's bullet is a plain tool bullet
        let (okColour, badColour) = (st.diffColours.added, st.diffColours.deleted)
        switch t.status {
        case .pending: state.stringValue = "…"; state.textColor = TX.dim
        case .in_progress: state.isHidden = true; spinner.startAnimation(nil)
        case .completed: state.stringValue = "✓"; state.textColor = okColour
        case .failed: state.stringValue = "✗"; state.textColor = badColour
        }
        bullet.textColor = st.bulletColor(for: line, pending: t.status == .pending)
        summary.stringValue = Self.summaryText(t)
        summary.textColor = t.status == .failed ? badColour : TX.dim
        elbow.stringValue = st.resultMarker
        if st.roast != nil { applyRoast(st, line: line, failed: t.status == .failed) }
        head.onClick = { [weak self] in self?.toggle() }
        head.window?.invalidateCursorRects(for: head)
        chevron.stringValue = expandable ? (expanded ? "▾" : "▸") : ""
        rebuildBody()
    }

    /// Roast look of the line: mono text, the kind's bullet, `└` and secondary-text results.
    private func applyRoast(_ st: TranscriptStyle, line: TranscriptStyle.LineKind, failed: Bool) {
        let c = st.chrome
        name.font = UI.Font.monoUI(12, .semibold); name.textColor = c.text
        title.font = UI.Font.monoUI(12); title.textColor = c.secondaryText
        state.font = UI.Font.monoUI(12)
        chevron.textColor = c.secondaryText
        bullet.font = st.bulletFont
        let result = st.attributes(for: .result)
        summary.font = result[.font] as? NSFont
        summary.textColor = failed ? c.enamel(.poppy) : c.secondaryText
        elbow.font = result[.font] as? NSFont
        elbow.textColor = c.secondaryText
    }

    private static func oneLine(_ s: String) -> String {
        s.split(whereSeparator: \.isNewline).first.map(String.init) ?? s
    }

    private func rebuildBody() {
        chevron.stringValue = expandable ? (expanded ? "▾" : "▸") : ""
        body.arrangedSubviews.forEach { body.removeArrangedSubview($0); $0.removeFromSuperview() }
        body.isHidden = true
        guard expanded, let t = current, let context = ctx else { return }
        linkTargets = [:]
        func add(_ v: NSView) { body.addArrangedSubview(v); v.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -TX.gutter).isActive = true }
        for loc in t.locations {
            let abs = loc.path.hasPrefix("/") ? loc.path : context.worktree + "/" + loc.path
            var shown = loc.path
            if shown.hasPrefix(context.worktree + "/") { shown = String(shown.dropFirst(context.worktree.count + 1)) }
            let label = loc.line.map { "\(shown):\($0)" } ?? shown
            let b = NSButton(title: label, target: self, action: #selector(openLink(_:)))
            b.isBordered = false; b.alignment = .left
            b.attributedTitle = NSAttributedString(string: label, attributes: [.font: UI.Font.ui(UI.Font.caption), .foregroundColor: TX.accent])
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
                var lines = Self.diffLines(old: d.oldText, new: d.newText, font: context.style.bodyFont ?? context.codeFont, style: context.style)
                total += lines.count
                if !showAll { lines = Array(lines.prefix(cap)) }
                for l in lines { if shownText.length > 0 { shownText.append(NSAttributedString(string: "\n")) }; shownText.append(l) }
            }
        } else {
            let lines = stripCodeFences(t.text).components(separatedBy: "\n")
            total = lines.count
            let used = showAll ? lines : Array(lines.prefix(cap))
            shownText = NSMutableAttributedString(string: used.joined(separator: "\n"), attributes: [
                .font: context.style.bodyFont ?? context.codeFont,
                .foregroundColor: context.style.roast != nil ? context.style.chrome.secondaryText : TX.secondary])
        }
        if shownText.length > 0 {
            let l = wrappingLabel(11)
            l.attributedStringValue = shownText
            l.maximumNumberOfLines = 0
            if context.style.roast != nil { add(RoastBlockView(content: l)) } else { add(l) }
        }
        if total > cap, !showAll {
            let b = NSButton(title: "Show all \(total) lines", target: self, action: #selector(revealAll))
            b.isBordered = false; b.alignment = .left
            b.attributedTitle = NSAttributedString(string: "Show all \(total) lines", attributes: [.font: UI.Font.ui(UI.Font.caption), .foregroundColor: TX.accent])
            add(b)
        }
        body.isHidden = body.arrangedSubviews.isEmpty
    }

    @objc private func revealAll() { showAll = true; rebuildBody() }
    @objc private func openLink(_ b: NSButton) {
        if let t = linkTargets[b.title] { ctx?.onOpenFile(t.0, t.1) }
    }

    /// −/+ lines of a diff (changed region only), whole removed lines in red and added in green.
    static func diffLines(old: String?, new: String, font: NSFont, style: TranscriptStyle? = nil) -> [NSAttributedString] {
        let colours = style?.diffColours ?? (added: TX.added, deleted: TX.deleted)
        func split(_ s: String) -> [Substring] {
            var parts = s.split(separator: "\n", omittingEmptySubsequences: false)
            if parts.last == "" { parts.removeLast() }
            return parts
        }
        let oldLines = old.map(split) ?? [], newLines = split(new)
        var p = 0
        while p < oldLines.count, p < newLines.count, oldLines[p] == newLines[p] { p += 1 }
        var s = 0
        while s < oldLines.count - p, s < newLines.count - p, oldLines[oldLines.count - 1 - s] == newLines[newLines.count - 1 - s] { s += 1 }
        let removed = oldLines[p..<(oldLines.count - s)], added = newLines[p..<(newLines.count - s)]
        func line(_ prefix: String, _ l: Substring, _ c: NSColor) -> NSAttributedString {
            NSAttributedString(string: prefix + l, attributes: [.font: font, .foregroundColor: c, .backgroundColor: c.withAlphaComponent(0.12)])
        }
        return removed.map { line("− ", $0, colours.deleted) } + added.map { line("+ ", $0, colours.added) }
    }
}

@MainActor final class PlanItemView: NSView, TranscriptItemView {
    private let stack = NSStackView()
    override init(frame: NSRect) {
        super.init(frame: frame)
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = TX.s1
        pin(stack, in: self, insets: NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0))
    }
    required init?(coder: NSCoder) { fatalError() }
    func configure(_ item: TranscriptItem, context: TranscriptContext) {
        guard case .plan(_, let entries) = item else { return }
        stack.arrangedSubviews.forEach { stack.removeArrangedSubview($0); $0.removeFromSuperview() }
        let done = entries.filter { $0.status == "completed" }.count
        let head = oneLineLabel(size: 12, weight: .semibold, color: TX.secondary)
        head.stringValue = "Plan  \(done)/\(entries.count)"
        let headRow = NSView(); headRow.translatesAutoresizingMaskIntoConstraints = false
        let hm = gutterGlyph("☰", color: TX.secondary, size: 11)
        installGutter(hm, content: head, in: headRow, markerTop: 0)
        stack.addArrangedSubview(headRow)
        headRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        for e in entries {
            let mark: String, color: NSColor, markColor: NSColor
            switch e.status {
            case "completed": mark = "☑"; color = TX.dim; markColor = TX.added
            case "in_progress": mark = "◐"; color = TX.text; markColor = TX.accent
            default: mark = "☐"; color = TX.text; markColor = TX.secondary
            }
            let l = wrappingLabel(12)
            l.attributedStringValue = NSAttributedString(string: e.content, attributes: [
                .font: UI.Font.ui(UI.Font.body), .foregroundColor: color,
                .strikethroughStyle: e.status == "completed" ? NSUnderlineStyle.single.rawValue : 0])
            let row = NSView(); row.translatesAutoresizingMaskIntoConstraints = false
            installGutter(gutterGlyph(mark, color: markColor, size: 12), content: l, in: row, markerTop: 0)
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }
}

@MainActor final class PermissionItemView: CardView, TranscriptItemView {
    private let title = wrappingLabel(12)
    private let buttons = NSStackView()
    private let result = oneLineLabel(size: 11, color: TX.secondary)
    private var permissionID: UUID?
    private var onAnswer: ((UUID, String?) -> Void)?
    private var optionIDs: [String] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        fillColor = { $0.panel }
        layer?.cornerRadius = UI.Radius.medium
        buttons.orientation = .horizontal; buttons.spacing = TX.s3; buttons.alignment = .centerY
        buttons.setContentHuggingPriority(.required, for: .horizontal)
        buttons.setContentCompressionResistancePriority(.required, for: .horizontal)
        title.textColor = TX.text
        title.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        let row = NSStackView(views: [title, buttons, result])
        row.orientation = .horizontal; row.spacing = TX.s4; row.alignment = .centerY
        pin(row, in: self, insets: NSEdgeInsets(top: TX.s3, left: TX.s4, bottom: TX.s3, right: TX.s3))
    }
    required init?(coder: NSCoder) { fatalError() }

    override func refresh() {
        super.refresh()
        let t = ChromeTheme.current(for: self)
        layer?.borderColor = (answered ? t.hover : t.accent).cgColor
    }
    private var answered = false

    func configure(_ item: TranscriptItem, context: TranscriptContext) {
        guard case .permission(let id, let req, let answer) = item else { return }
        permissionID = id
        onAnswer = context.onAnswer
        answered = answer != nil
        let what = req.toolCall.title.isEmpty ? req.toolCall.kind.rawValue : req.toolCall.title
        title.attributedStringValue = {
            let s = NSMutableAttributedString(string: "Allow ", attributes: [.font: UI.Font.ui(UI.Font.body, .semibold), .foregroundColor: TX.text])
            s.append(NSAttributedString(string: what + "?", attributes: [.font: UI.Font.ui(UI.Font.body), .foregroundColor: TX.text]))
            return s
        }()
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
        refresh()
    }

    @objc private func pick(_ b: NSButton) {
        guard let id = permissionID, optionIDs.indices.contains(b.tag) else { return }
        onAnswer?(id, optionIDs[b.tag])
    }
}

@MainActor final class ErrorItemView: NSView, TranscriptItemView {
    private let text = wrappingLabel(12)
    private let mark = gutterGlyph("✗", color: TX.deleted, size: 12)
    override init(frame: NSRect) {
        super.init(frame: frame)
        text.textColor = TX.deleted
        installGutter(mark, content: text, in: self)
    }
    required init?(coder: NSCoder) { fatalError() }
    func configure(_ item: TranscriptItem, context: TranscriptContext) {
        guard case .error(_, let t) = item else { return }
        if context.style.roast != nil {
            let poppy = context.style.chrome.enamel(.poppy)
            text.font = UI.Font.monoUI(12); text.textColor = poppy
            mark.font = context.style.bulletFont; mark.textColor = poppy; mark.stringValue = "●"
        }
        text.stringValue = t
    }
}

/// A rounded block on `fill` that holds a diff or a tool's output under a Roast theme.
@MainActor final class RoastBlockView: NSView {
    init(content: NSView) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 10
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
    private let notice = oneLineLabel(size: 11, color: .secondaryLabelColor)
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
        stack.edgeInsets = NSEdgeInsets(top: 28, left: 28, bottom: 28, right: 28)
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
            stack.centerXAnchor.constraint(equalTo: doc.centerXAnchor), stack.widthAnchor.constraint(lessThanOrEqualTo: doc.widthAnchor), stack.widthAnchor.constraint(lessThanOrEqualToConstant: TX.column + 56),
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

    /// Re-renders the items when the roast look in effect changed (roast or not, dark or light roast).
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
        var order: [String] = []
        var visibleDiffs: [String: (revision: UUID, files: [TurnFile])] = [:]
        func flush(_ at: Int) {
            if !order.isEmpty { out[at] = order.map { TurnFile(path: $0, added: current[$0] ?? 0) } }
            current = [:]; order = []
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
                        TurnFile(path: diff.path, added: ToolItemView.counts(old: diff.oldText, new: diff.newText).added)
                    }
                }
                visibleDiffs[t.id] = (t.diffRevision, files)
                for file in files {
                    if current[file.path] == nil { order.append(file.path) }
                    current[file.path, default: 0] += file.added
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
        if style.roast != nil, let f = style.attributes(for: .prose)[.font] as? NSFont { ctx.font = f }
        var entries: [Entry] = []
        let turns = turnFiles(items, running: running)
        for (index, item) in items.enumerated() {
            let id = item.id
            entries.append(Entry(id: id, kind: Self.kind(item), fingerprint: Self.fingerprint(item, queued: ctx.queuedUserIDs.contains(id)),
                                 make: { Self.makeView(item) }, apply: { ($0 as? TranscriptItemView)?.configure(item, context: ctx) }))
            if let files = turns[index] {
                var h = Hasher(); for f in files { h.combine(f.path); h.combine(f.added) }
                entries.append(Entry(id: "turn-" + id, kind: "turn", fingerprint: h.finalize(), make: { TurnSummaryView(roast: ctx.style.roast != nil) },
                                     apply: { ($0 as? TurnSummaryView)?.configure(files: files, context: ctx) }))
            }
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
        // Tool calls read as one compact run; prose and cards get the full gap.
        let toolKinds = Set(["tool", "thought"])
        for (i, v) in desired.enumerated() where i + 1 < desired.count {
            let a = entries.indices.contains(i - (hidden > 0 ? 1 : 0)) ? entries[i - (hidden > 0 ? 1 : 0)].kind : ""
            let b = entries.indices.contains(i + 1 - (hidden > 0 ? 1 : 0)) ? entries[i + 1 - (hidden > 0 ? 1 : 0)].kind : ""
            stack.setCustomSpacing(toolKinds.contains(a) && toolKinds.contains(b) ? 8 : TX.gap, after: v)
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
        case .question: return "question"
        case .error: return "error"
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
        case .instructions: return InstructionsItemView()
        }
    }

    private static func fingerprint(_ i: TranscriptItem, queued: Bool) -> Int {
        var h = Hasher()
        switch i {
        case .user(_, let t, let a): h.combine(t.utf8.count); h.combine(a); h.combine(queued)
        case .agent(_, let t), .thought(_, let t), .error(_, let t): h.combine(t.utf8.count)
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
    var isRoastRendered: Bool { renderedKey.map { $0 != "plain" } ?? false }
    var toolNameFontsForTesting: [NSFont] { toolViews.compactMap(\.nameFont) }
    var resultMarkersForTesting: [String] { toolViews.map(\.resultMarker) }
    /// Opens the tool lines `which` accepts (snapshots).
    func expandForTesting(_ which: (ToolCallInfo) -> Bool) { toolViews.forEach { if let t = $0.info, which(t) { $0.setExpanded(true) } } }
}
