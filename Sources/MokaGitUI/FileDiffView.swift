import AppKit
import MokaSyntax
import MokaEditor
import MokaCore

/// The diff viewer shared by standalone Git comparisons and the agent review: side by side (synchronised scrolling) or
/// unified, syntax highlighted, with line-number gutters, word-level change highlights and change navigation.
@MainActor public final class FileDiffView: NSView {
    public enum Mode: Int { case sideBySide, unified }

    /// The viewer last chosen anywhere; new viewers open in it.
    public static var preferredMode: Mode {
        get { Mode(rawValue: UserDefaults.standard.integer(forKey: "Moka.diffViewerMode")) ?? .sideBySide }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "Moka.diffViewerMode") }
    }

    public var mode: Mode {
        didSet {
            guard mode != oldValue else { return }
            Self.preferredMode = mode
            applyMode()
            let keep = current
            fill()
            if keep >= 0 { goTo(min(keep, model.hunks.count - 1)) }
            modeButton?.image = Self.modeImage(mode)
        }
    }
    /// "Change 2 of 5", "3 changes", "No differences": for a host that draws its own toolbar.
    public private(set) var status = "" { didSet { countLabel.stringValue = status; onStatusChange?(status) } }
    public var onStatusChange: ((String) -> Void)?
    /// Next past the last change (true) or previous before the first (false): a host with several files moves on.
    /// Without it navigation wraps around within the file.
    public var onNavigatePastEnd: ((Bool) -> Void)?
    public var changeCount: Int { model.hunks.count }
    /// The head-side line (one-based) the selection or caret is on, when one can take a comment, else nil. Fires on
    /// every change, so a host can enable its comment action only on eligible lines.
    public var onHeadLineSelected: ((Int?) -> Void)?
    /// True once the selection was last placed in the head-side pane (not the base side, not by a re-fill).
    private var headSelectionActive = false

    let leftView = DiffTextView(), rightView = DiffTextView()
    let leftScroll = NSScrollView(), rightScroll = NSScrollView()
    private lazy var leftGutter = DiffGutterView(text: leftView, scroll: leftScroll)
    private lazy var rightGutter = DiffGutterView(text: rightView, scroll: rightScroll)
    private let leftPane = ThemedView(), rightPane = ThemedView(), separator = ThemedView()
    private let leftHeader = ThemedLabel("", size: 11, weight: .medium, role: .secondary)
    private let rightHeader = ThemedLabel("", size: 11, weight: .medium, role: .secondary)
    private var sideConstraints: [NSLayoutConstraint] = [], unifiedConstraints: [NSLayoutConstraint] = []
    private let countLabel = ThemedLabel("", size: 11, role: .secondary)
    private let fileTitle = ThemedLabel("", size: 12, weight: .medium, role: .secondary)
    private var modeButton: ToolbarIconButton?
    private var model = DiffLayout()
    private var current = -1
    private var pendingGoTo: Int?
    private var syncing = false
    private var oldLines: [String] = [], newLines: [String] = []
    private var leftTitle = "", rightTitle = ""
    private var language: Language = .plain
    private let settings: AppSettings
    private var observers: [NSObjectProtocol] = []
    private var filledKey: [Int] = []

    public init(title: String, leftTitle: String, left: String, rightTitle: String, right: String,
                language: Language, settings: AppSettings, showsToolbar: Bool = true, trailingItems: [NSView] = []) {
        self.settings = settings
        self.mode = Self.preferredMode
        super.init(frame: NSRect(x: 0, y: 0, width: 1100, height: 700))
        build(showsToolbar: showsToolbar, trailingItems: trailingItems)
        show(title: title, leftTitle: leftTitle, left: left, rightTitle: rightTitle, right: right, language: language)
    }
    public required init?(coder: NSCoder) { fatalError() }
    deinit { MainActor.assumeIsolated { observers.forEach(NotificationCenter.default.removeObserver) } }

    /// Replaces what is compared and moves to the first change (or the last, for a host stepping backwards).
    public func show(title: String, leftTitle: String, left: String, rightTitle: String, right: String, language: Language,
                     atLastChange: Bool = false) {
        fileTitle.stringValue = title
        self.leftTitle = leftTitle; self.rightTitle = rightTitle; self.language = language
        oldLines = DiffAligner.splitLines(left); newLines = DiffAligner.splitLines(right)
        applyMode()
        fill()
        for s in [leftScroll, rightScroll] { s.contentView.scroll(to: .zero); s.reflectScrolledClipView(s.contentView) }
        if !model.hunks.isEmpty { goTo(atLastChange ? model.hunks.count - 1 : 0) }
    }

    // MARK: Building

    private func configure(_ tv: NSTextView, scroll: NSScrollView) {
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = false
        tv.isHorizontallyResizable = true
        tv.isVerticallyResizable = true
        tv.autoresizingMask = [.width]
        tv.minSize = .zero
        tv.maxSize = NSSize(width: 1e7, height: 1e7)
        tv.textContainer?.widthTracksTextView = false
        tv.textContainer?.containerSize = NSSize(width: 1e7, height: 1e7)
        tv.textContainer?.lineFragmentPadding = 6
        tv.textContainerInset = NSSize(width: 0, height: 4)
        tv.drawsBackground = true
        tv.usesFindBar = true
        scroll.documentView = tv
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.borderType = .noBorder
        scroll.contentView.postsBoundsChangedNotifications = true
    }

    private func pane(_ v: ThemedView, header: ThemedLabel, gutter: DiffGutterView, scroll: NSScrollView) {
        let bar = ThemedView()
        bar.bottomBorder = true
        header.lineBreakMode = .byTruncatingMiddle
        for c in [bar, gutter, scroll] as [NSView] { c.translatesAutoresizingMaskIntoConstraints = false; v.addSubview(c) }
        header.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(header)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: v.topAnchor), bar.leadingAnchor.constraint(equalTo: v.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: v.trailingAnchor), bar.heightAnchor.constraint(equalToConstant: 24),
            header.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 10),
            header.trailingAnchor.constraint(lessThanOrEqualTo: bar.trailingAnchor, constant: -10),
            header.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            gutter.topAnchor.constraint(equalTo: bar.bottomAnchor), gutter.bottomAnchor.constraint(equalTo: v.bottomAnchor),
            gutter.leadingAnchor.constraint(equalTo: v.leadingAnchor),
            scroll.topAnchor.constraint(equalTo: bar.bottomAnchor), scroll.bottomAnchor.constraint(equalTo: v.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: gutter.trailingAnchor), scroll.trailingAnchor.constraint(equalTo: v.trailingAnchor),
        ])
    }

    /// `trailingItems` follow the mode button in the toolbar (a host's own actions, such as Close).
    private func build(showsToolbar: Bool, trailingItems: [NSView]) {
        configure(leftView, scroll: leftScroll)
        configure(rightView, scroll: rightScroll)
        pane(leftPane, header: leftHeader, gutter: leftGutter, scroll: leftScroll)
        pane(rightPane, header: rightHeader, gutter: rightGutter, scroll: rightScroll)
        separator.fill = { $0.border }
        let body = NSView()
        for v in [leftPane, separator, rightPane] { v.translatesAutoresizingMaskIntoConstraints = false; body.addSubview(v) }
        NSLayoutConstraint.activate([
            leftPane.topAnchor.constraint(equalTo: body.topAnchor), leftPane.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            leftPane.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            separator.topAnchor.constraint(equalTo: body.topAnchor), separator.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            rightPane.topAnchor.constraint(equalTo: body.topAnchor), rightPane.bottomAnchor.constraint(equalTo: body.bottomAnchor),
        ])
        sideConstraints = [
            separator.leadingAnchor.constraint(equalTo: leftPane.trailingAnchor), separator.widthAnchor.constraint(equalToConstant: 1),
            rightPane.leadingAnchor.constraint(equalTo: separator.trailingAnchor), rightPane.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            leftPane.widthAnchor.constraint(equalTo: rightPane.widthAnchor),
        ]
        unifiedConstraints = [leftPane.trailingAnchor.constraint(equalTo: body.trailingAnchor)]

        var top = topAnchor
        if showsToolbar {
            let prev = ToolbarIconButton(symbol: "chevron.up", tip: "Previous Difference (⇧F7)", target: self, action: #selector(previousChange))
            prev.keyEquivalent = String(UnicodeScalar(NSF7FunctionKey)!)
            prev.keyEquivalentModifierMask = [.shift]
            let next = ToolbarIconButton(symbol: "chevron.down", tip: "Next Difference (F7)", target: self, action: #selector(nextChange))
            next.keyEquivalent = String(UnicodeScalar(NSF7FunctionKey)!)
            next.keyEquivalentModifierMask = []
            let modeButton = ToolbarIconButton(symbol: "rectangle.split.2x1", tip: "Side-by-side / Unified Viewer", target: self, action: #selector(toggleMode))
            modeButton.image = Self.modeImage(mode)
            self.modeButton = modeButton
            fileTitle.lineBreakMode = .byTruncatingMiddle
            let bar = ToolbarRow(left: [prev, next, countLabel], right: [fileTitle, modeButton] + trailingItems, border: true)
            bar.translatesAutoresizingMaskIntoConstraints = false
            addSubview(bar)
            NSLayoutConstraint.activate([bar.topAnchor.constraint(equalTo: topAnchor), bar.leadingAnchor.constraint(equalTo: leadingAnchor),
                                         bar.trailingAnchor.constraint(equalTo: trailingAnchor)])
            top = bar.bottomAnchor
        }
        body.translatesAutoresizingMaskIntoConstraints = false
        addSubview(body)
        NSLayoutConstraint.activate([
            body.topAnchor.constraint(equalTo: top), body.bottomAnchor.constraint(equalTo: bottomAnchor),
            body.leadingAnchor.constraint(equalTo: leadingAnchor), body.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])

        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.themeDidChange() }
        })
        for tv in [leftView, rightView] {
            observers.append(nc.addObserver(forName: NSTextView.didChangeSelectionNotification, object: tv, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, let tv = note.object as? NSTextView else { return }
                    self.headSelectionActive = tv === self.headView
                    self.onHeadLineSelected?(self.selectedHeadLine)
                }
            })
        }
        observers.append(nc.addObserver(forName: NSView.boundsDidChangeNotification, object: leftScroll.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { guard let self else { return }; self.leftGutter.needsDisplay = true; self.sync(from: self.leftScroll, to: self.rightScroll) }
        })
        observers.append(nc.addObserver(forName: NSView.boundsDidChangeNotification, object: rightScroll.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { guard let self else { return }; self.rightGutter.needsDisplay = true; self.sync(from: self.rightScroll, to: self.leftScroll) }
        })
    }

    static func modeImage(_ mode: Mode) -> NSImage? {
        let name = mode == .sideBySide ? "rectangle.split.2x1" : "rectangle.grid.1x2"
        let tip = mode == .sideBySide ? "Side-by-side viewer" : "Unified viewer"
        return NSImage(systemSymbolName: name, accessibilityDescription: tip)?.withSymbolConfiguration(.init(pointSize: UI.Icon.small, weight: .regular))
    }

    @objc public func toggleMode() { mode = mode == .sideBySide ? .unified : .sideBySide }

    private func applyMode() {
        let unified = mode == .unified
        NSLayoutConstraint.deactivate(unified ? sideConstraints : unifiedConstraints)
        NSLayoutConstraint.activate(unified ? unifiedConstraints : sideConstraints)
        rightPane.isHidden = unified; separator.isHidden = unified
        leftHeader.stringValue = unified ? "\(leftTitle)  →  \(rightTitle)" : leftTitle
        rightHeader.stringValue = rightTitle
        leftGutter.columns = unified ? [.old, .new] : [.old]
        rightGutter.columns = [.new]
    }

    // MARK: Content

    /// Redraws with the new theme colours, keeping the scroll position; skipped when this theme is already shown.
    func themeDidChange() {
        let key = [ThemeRegistry.shared.generation, isDark ? 1 : 0]
        guard key != filledKey else { return }
        let origin = leftScroll.contentView.bounds.origin
        fill()
        for s in [leftScroll, rightScroll] { s.contentView.scroll(to: origin); s.reflectScrolledClipView(s.contentView) }
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        themeDidChange()
    }

    private var isDark: Bool { effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }

    private func sync(from: NSScrollView, to: NSScrollView) {
        guard !syncing, mode == .sideBySide else { return }
        syncing = true
        to.contentView.scroll(to: from.contentView.bounds.origin)
        to.reflectScrolledClipView(to.contentView)
        syncing = false
    }

    /// Line tints in the New UI diff palette (added green, changed blue, removed red), and a stronger one for the words
    /// that differ inside a changed line.
    static func color(_ k: DiffRowKind, dark: Bool, strong: Bool = false) -> NSColor? {
        switch (k, strong) {
        case (.same, _): return nil
        case (.added, false): return ChromeTheme.hex(dark ? 0x294436 : 0xE9F5E6)
        case (.added, true): return ChromeTheme.hex(dark ? 0x3B6B4C : 0xBEE6B8)
        case (.modified, false): return ChromeTheme.hex(dark ? 0x2B3C55 : 0xE5EEFF)
        case (.modified, true): return ChromeTheme.hex(dark ? 0x3F5A82 : 0xC4D8FF)
        case (.removed, false): return ChromeTheme.hex(dark ? 0x45302F : 0xFBEAEA)
        case (.removed, true): return ChromeTheme.hex(dark ? 0x6E3D3B : 0xF5C2C2)
        case (.filler, _): return ChromeTheme.hex(dark ? 0x2B2D30 : 0xF3F4F6)
        }
    }

    private func fill() {
        let dark = isDark
        filledKey = [ThemeRegistry.shared.generation, dark ? 1 : 0]
        model = mode == .unified ? DiffAligner.unified(old: oldLines, new: newLines) : DiffAligner.sideBySide(old: oldLines, new: newLines)
        let theme = EditorTheme.current(for: effectiveAppearance)
        let font = NSFont(name: settings.fontName, size: settings.fontSize) ?? UI.Font.monoUI(settings.fontSize)
        func render(_ lines: [DiffLine], into tv: DiffTextView, gutter: DiffGutterView) {
            var text = ""
            var starts: [Int] = []
            var offset = 0
            for l in lines {
                starts.append(offset)
                text += l.text + "\n"
                offset += l.text.utf16.count + 1
            }
            let ns = text as NSString
            let attr = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: theme.foreground])
            if language != .plain && ns.length < 3_000_000 {
                let hl = SyntaxHighlighter(language: language)
                hl.reset(text: ns)
                for t in hl.tokens(in: NSRange(location: 0, length: ns.length)) {
                    if let c = theme.colors[t.kind] { attr.addAttribute(.foregroundColor, value: c, range: t.range) }
                }
            }
            var tints: [NSColor?] = []
            for (i, l) in lines.enumerated() {
                let tint = Self.color(l.kind, dark: dark)
                tints.append(tint)
                if let inline = l.inline, let strong = Self.color(l.kind, dark: dark, strong: true) {
                    attr.addAttribute(.backgroundColor, value: strong, range: NSRange(location: starts[i] + inline.lowerBound, length: inline.count))
                }
            }
            tv.backgroundColor = theme.background
            tv.enclosingScrollView?.backgroundColor = theme.background
            tv.insertionPointColor = theme.foreground
            tv.selectedTextAttributes = [.backgroundColor: theme.selection]
            tv.lineTints = tints
            tv.lineStarts = starts
            tv.textStorage?.setAttributedString(attr)
            tv.needsDisplay = true
            gutter.lines = lines
            gutter.lineStarts = starts
            gutter.tints = tints
            gutter.font = UI.Font.monoUI(max(9, font.pointSize - 2))
            gutter.textColor = theme.gutterText
            gutter.background = theme.gutterBackground
            gutter.update()
        }
        render(model.left, into: leftView, gutter: leftGutter)
        render(mode == .unified ? [] : model.right, into: rightView, gutter: rightGutter)
        current = -1
        pendingGoTo = nil
        if headSelectionActive { headSelectionActive = false; onHeadLineSelected?(nil) }
        status = model.hunks.isEmpty ? "No differences" : "\(model.hunks.count) change\(model.hunks.count == 1 ? "" : "s")"
    }

    // MARK: Commenting

    /// The text view showing the head (new) version: the only pane when unified, the right pane side by side.
    private var headView: DiffTextView { mode == .unified ? leftView : rightView }

    /// The one-based head line shown on a row of the head pane, or nil for rows that are not on the head side
    /// (deleted lines and fillers) or out of range.
    public func headLine(atRow row: Int) -> Int? {
        let rows = mode == .unified ? model.left : model.right
        guard row >= 0, row < rows.count, let new = rows[row].new else { return nil }
        return new + 1
    }

    /// The head line under the selection, when the selection was made on the head side.
    public var selectedHeadLine: Int? {
        let tv = headView
        guard headSelectionActive, !tv.lineStarts.isEmpty else { return nil }
        let row = DiffGutterView.line(containing: tv.selectedRange().location, starts: tv.lineStarts)
        return headLine(atRow: row)
    }

    // MARK: Navigation

    private func goTo(_ idx: Int) {
        guard !model.hunks.isEmpty, idx >= 0 else { return }
        current = (idx + model.hunks.count) % model.hunks.count
        status = "Change \(current + 1) of \(model.hunks.count)"
        // Not laid out yet: place it once the pane has its height.
        guard leftScroll.contentView.bounds.height > 0 else { pendingGoTo = current; needsLayout = true; return }
        pendingGoTo = nil
        let line = model.hunks[current].lowerBound
        guard line < leftView.lineStarts.count, let lm = leftView.layoutManager, let tc = leftView.textContainer else { return }
        lm.ensureLayout(for: tc)
        let glyph = lm.glyphIndexForCharacter(at: leftView.lineStarts[line])
        let rect = lm.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let visible = leftScroll.contentView.bounds.height
        let y = max(0, min(rect.minY - max(40, visible / 4), leftView.frame.height - visible))
        leftScroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, y)))
        leftScroll.reflectScrolledClipView(leftScroll.contentView)
    }

    public override func layout() {
        super.layout()
        if let p = pendingGoTo, leftScroll.contentView.bounds.height > 0 { goTo(p) }
    }

    /// Scrolls to a line of the new version (1-based) and selects it, e.g. the line a review finding is about.
    /// Returns false when the line is not in the diff.
    @discardableResult
    public func reveal(newLine: Int) -> Bool {
        let rows = mode == .unified ? model.left : model.right
        guard let row = rows.firstIndex(where: { $0.new == newLine - 1 }) else { return false }   // rows count from 0
        let view = mode == .unified ? leftView : rightView
        guard row < view.lineStarts.count, let lm = view.layoutManager, let tc = view.textContainer,
              let scroll = view.enclosingScrollView else { return false }
        pendingGoTo = nil
        lm.ensureLayout(for: tc)
        let start = view.lineStarts[row]
        let rect = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: start), effectiveRange: nil)
        let visible = scroll.contentView.bounds.height
        let y = max(0, min(rect.minY - max(40, visible / 3), view.frame.height - visible))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
        view.setSelectedRange(NSRange(location: start, length: (rows[row].text as NSString).length))
        return true
    }

    @objc public func nextChange() {
        if let past = onNavigatePastEnd, current >= model.hunks.count - 1 { past(true); return }
        goTo(current + 1)
    }

    @objc public func previousChange() {
        if let past = onNavigatePastEnd, current <= 0 { past(false); return }
        goTo(current < 0 ? model.hunks.count - 1 : current - 1)
    }
}

/// Text view that paints each line's diff tint across the full width (not just behind the glyphs).
final class DiffTextView: NSTextView {
    var lineTints: [NSColor?] = []
    var lineStarts: [Int] = []

    /// Never narrower than the visible area, so tints reach the right edge of short files.
    override func setFrameSize(_ newSize: NSSize) {
        var size = newSize
        if let clip = enclosingScrollView?.contentView { size.width = max(size.width, clip.bounds.width) }
        super.setFrameSize(size)
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let lm = layoutManager, let tc = textContainer, !lineStarts.isEmpty else { return }
        let origin = textContainerOrigin
        let glyphs = lm.glyphRange(forBoundingRect: rect.offsetBy(dx: -origin.x, dy: -origin.y), in: tc)
        lm.enumerateLineFragments(forGlyphRange: glyphs) { frag, _, _, range, _ in
            let char = lm.characterIndexForGlyph(at: range.location)
            let line = DiffGutterView.line(containing: char, starts: self.lineStarts)
            guard line < self.lineTints.count, let tint = self.lineTints[line] else { return }
            tint.setFill()
            NSRect(x: rect.minX, y: frag.minY + origin.y, width: rect.width, height: frag.height).fill()
        }
    }
}

/// Line numbers beside a diff pane: the old number, the new one, or both (unified). A plain view next to the scroll
/// view (an NSRulerView paints over the document on recent macOS), redrawn as the pane scrolls.
final class DiffGutterView: NSView {
    enum Column { case old, new }
    var columns: [Column] = [.old] { didSet { update() } }
    var lines: [DiffLine] = []
    var lineStarts: [Int] = []
    var tints: [NSColor?] = []
    var font = UI.Font.monoUI(11)
    var textColor = NSColor.secondaryLabelColor
    var background = NSColor.textBackgroundColor
    private weak var text: NSTextView?
    private weak var scroll: NSScrollView?
    private var width: NSLayoutConstraint!

    init(text: NSTextView, scroll: NSScrollView) {
        self.text = text; self.scroll = scroll
        super.init(frame: NSRect(x: 0, y: 0, width: 40, height: 100))
        width = widthAnchor.constraint(equalToConstant: 40)
        width.isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    private var columnWidth: CGFloat {
        let most = lines.reduce(0) { max($0, ($1.old ?? 0) + 1, ($1.new ?? 0) + 1) }
        let digits = max(2, String(most).count)
        return ceil(CGFloat(digits) * ("0" as NSString).size(withAttributes: [.font: font]).width)
    }

    func update() {
        width.constant = CGFloat(columns.count) * (columnWidth + 10) + 8
        needsDisplay = true
    }

    /// Index of the line whose start is the greatest one not after `char`.
    static func line(containing char: Int, starts: [Int]) -> Int {
        var lo = 0, hi = starts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if starts[mid] <= char { lo = mid } else { hi = mid - 1 }
        }
        return max(0, lo)
    }

    override func draw(_ dirtyRect: NSRect) {
        background.setFill(); bounds.fill()
        guard let text, let scroll, let lm = text.layoutManager, let tc = text.textContainer, !lineStarts.isEmpty else { return }
        let clip = scroll.contentView.bounds
        let origin = text.textContainerOrigin
        let glyphs = lm.glyphRange(forBoundingRect: clip.offsetBy(dx: -origin.x, dy: -origin.y), in: tc)
        let colWidth = columnWidth
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: textColor]
        lm.enumerateLineFragments(forGlyphRange: glyphs) { frag, _, _, range, _ in
            let char = lm.characterIndexForGlyph(at: range.location)
            let i = Self.line(containing: char, starts: self.lineStarts)
            guard i < self.lines.count else { return }
            let y = frag.minY + origin.y - clip.minY
            if i < self.tints.count, let tint = self.tints[i] { tint.setFill(); NSRect(x: 0, y: y, width: self.bounds.width, height: frag.height).fill() }
            for (c, column) in self.columns.enumerated() {
                guard let n = column == .old ? self.lines[i].old : self.lines[i].new else { continue }
                let s = String(n + 1) as NSString
                let size = s.size(withAttributes: attrs)
                let right = 6 + CGFloat(c + 1) * (colWidth + 10) - 6
                s.draw(at: NSPoint(x: right - size.width, y: y + (frag.height - size.height) / 2), withAttributes: attrs)
            }
        }
    }
}
