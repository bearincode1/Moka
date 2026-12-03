import AppKit
import IDEmSyntax
import IDEmEditor
import IDEmGit
import IDEmCore

/// Side-by-side diff window with synchronized scrolling and change navigation.
@MainActor public enum DiffWindow {
    private static var open: [DiffWindowController] = []

    public static func show(title: String, leftTitle: String, left: String, rightTitle: String, right: String,
                            language: Language, settings: AppSettings) {
        let c = DiffWindowController(title: title, leftTitle: leftTitle, left: left, rightTitle: rightTitle,
                                     right: right, language: language, settings: settings)
        open.append(c)
        c.onClose = { [weak c] in open.removeAll { $0 === c } }
        c.showWindow(nil)
        c.window?.makeKeyAndOrderFront(nil)
    }
}

@MainActor final class DiffWindowController: NSWindowController, NSWindowDelegate {
    var onClose: (() -> Void)?
    init(title: String, leftTitle: String, left: String, rightTitle: String, right: String,
         language: Language, settings: AppSettings) {
        let diff = FileDiffView(title: title, leftTitle: leftTitle, left: left, rightTitle: rightTitle,
                                right: right, language: language, settings: settings)
        let win = NSWindow(contentRect: diff.frame, styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        super.init(window: win)
        win.title = title
        win.isReleasedWhenClosed = false
        win.contentView = diff
        win.center()
        win.delegate = self
    }
    required init?(coder: NSCoder) { fatalError() }
    func windowWillClose(_ notification: Notification) { onClose?() }
}

/// Shared by standalone Git comparisons and the inline agent review workspace.
@MainActor public final class FileDiffView: NSView {
    private let leftView = NSTextView(), rightView = NSTextView()
    let leftScroll = NSScrollView(), rightScroll = NSScrollView()
    private var hunkRows: [Range<Int>] = []
    private var rowStarts: [Int] = []
    private var current = -1
    private var syncing = false
    private let countLabel = ThemedLabel("", size: 11, role: .secondary)
    private var sideLabels: [ThemedLabel] = []
    private var sourceLeft = "", sourceRight = ""
    private var settings: AppSettings
    private var observers: [NSObjectProtocol] = []
    private var language: Language = .plain

    public init(title: String, leftTitle: String, left: String, rightTitle: String, right: String,
                language: Language, settings: AppSettings) {
        self.settings = settings
        super.init(frame: NSRect(x: 0, y: 0, width: 1100, height: 700))
        self.language = language
        sourceLeft = left; sourceRight = right
        build(title: title, leftTitle: leftTitle, rightTitle: rightTitle, settings: settings)
        fill(left: left, right: right, settings: settings)
    }
    public required init?(coder: NSCoder) { fatalError() }

    private func configure(_ tv: NSTextView, scroll: NSScrollView, font: NSFont) {
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = false
        tv.font = font
        tv.isHorizontallyResizable = true
        tv.isVerticallyResizable = true
        tv.autoresizingMask = []
        tv.textContainer?.widthTracksTextView = false
        tv.textContainer?.containerSize = NSSize(width: 1e7, height: 1e7)
        tv.textContainerInset = NSSize(width: 4, height: 4)
        tv.drawsBackground = true
        scroll.documentView = tv
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.drawsBackground = true
        scroll.contentView.postsBoundsChangedNotifications = true
    }

    private func build(title: String, leftTitle: String, rightTitle: String, settings: AppSettings) {
        let font = NSFont(name: settings.fontName, size: settings.fontSize) ?? .monospacedSystemFont(ofSize: settings.fontSize, weight: .regular)
        configure(leftView, scroll: leftScroll, font: font)
        configure(rightView, scroll: rightScroll, font: font)

        func header(_ t: String) -> ThemedView {
            let l = ThemedLabel(t, size: 11, weight: .medium, role: .secondary)
            l.lineBreakMode = .byTruncatingMiddle
            sideLabels.append(l)
            let h = ThemedView()
            h.bottomBorder = true
            l.translatesAutoresizingMaskIntoConstraints = false
            h.addSubview(l)
            NSLayoutConstraint.activate([
                h.heightAnchor.constraint(equalToConstant: 24),
                l.leadingAnchor.constraint(equalTo: h.leadingAnchor, constant: 10),
                l.trailingAnchor.constraint(equalTo: h.trailingAnchor, constant: -10),
                l.centerYAnchor.constraint(equalTo: h.centerYAnchor),
            ])
            return h
        }
        func pane(_ h: NSView, _ s: NSScrollView) -> NSView {
            let v = NSView()
            for c in [h, s] { c.translatesAutoresizingMaskIntoConstraints = false; v.addSubview(c) }
            NSLayoutConstraint.activate([
                h.topAnchor.constraint(equalTo: v.topAnchor), h.leadingAnchor.constraint(equalTo: v.leadingAnchor), h.trailingAnchor.constraint(equalTo: v.trailingAnchor),
                s.topAnchor.constraint(equalTo: h.bottomAnchor), s.leadingAnchor.constraint(equalTo: v.leadingAnchor),
                s.trailingAnchor.constraint(equalTo: v.trailingAnchor), s.bottomAnchor.constraint(equalTo: v.bottomAnchor),
            ])
            return v
        }
        let split = ThemedSplitView()
        split.isVertical = true
        split.addArrangedSubview(pane(header(leftTitle), leftScroll))
        split.addArrangedSubview(pane(header(rightTitle), rightScroll))
        // Equal halves.
        split.arrangedSubviews[0].widthAnchor.constraint(equalTo: split.arrangedSubviews[1].widthAnchor).isActive = true

        let prev = ToolbarIconButton(symbol: "chevron.up", tip: "Previous Difference (⇧F7)", target: self, action: #selector(previousChange))
        prev.keyEquivalent = String(UnicodeScalar(NSF7FunctionKey)!)
        prev.keyEquivalentModifierMask = [.shift]
        let next = ToolbarIconButton(symbol: "chevron.down", tip: "Next Difference (F7)", target: self, action: #selector(nextChange))
        next.keyEquivalent = String(UnicodeScalar(NSF7FunctionKey)!)
        next.keyEquivalentModifierMask = []
        let fileTitle = ThemedLabel(title, size: 12, weight: .medium, role: .secondary)
        fileTitle.lineBreakMode = .byTruncatingMiddle
        let bar = ToolbarRow(left: [prev, next, countLabel], right: [fileTitle], border: true)

        let root = self
        for v in [bar, split] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(v) }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: root.topAnchor),
            bar.leadingAnchor.constraint(equalTo: root.leadingAnchor), bar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            split.topAnchor.constraint(equalTo: bar.bottomAnchor),
            split.leadingAnchor.constraint(equalTo: root.leadingAnchor), split.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            split.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.themeDidChange() }
        })
        observers.append(nc.addObserver(forName: NSView.boundsDidChangeNotification, object: leftScroll.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sync(from: self!.leftScroll, to: self!.rightScroll) }
        })
        observers.append(nc.addObserver(forName: NSView.boundsDidChangeNotification, object: rightScroll.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sync(from: self!.rightScroll, to: self!.leftScroll) }
        })
    }

    private var filledKey: [Int] = []
    /// Redraws with the new theme colours, keeping the scroll position; skipped when this theme is already shown.
    func themeDidChange() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let key = [ThemeRegistry.shared.generation, dark ? 1 : 0]
        guard key != filledKey else { return }
        let origin = leftScroll.contentView.bounds.origin
        fill(left: sourceLeft, right: sourceRight, settings: settings)
        leftScroll.contentView.scroll(to: origin); leftScroll.reflectScrolledClipView(leftScroll.contentView)
        rightScroll.contentView.scroll(to: origin); rightScroll.reflectScrolledClipView(rightScroll.contentView)
    }

    private func sync(from: NSScrollView, to: NSScrollView) {
        guard !syncing else { return }
        syncing = true
        let o = from.contentView.bounds.origin
        to.contentView.scroll(to: NSPoint(x: o.x, y: o.y))
        to.reflectScrolledClipView(to.contentView)
        syncing = false
    }

    /// New UI diff tints: added green, modified blue, deleted grey/red.
    private func color(_ k: DiffRowKind, dark: Bool) -> NSColor? {
        switch k {
        case .same: return nil
        case .added: return ChromeTheme.hex(dark ? 0x294436 : 0xE9F5E6)
        case .modified: return ChromeTheme.hex(dark ? 0x2B3C55 : 0xE5EEFF)
        case .removed: return ChromeTheme.hex(dark ? 0x484A4A : 0xF5E5E5)
        case .filler: return dark ? ChromeTheme.hex(0x2B2D30) : ChromeTheme.hex(0xF3F4F6)
        }
    }

    private func fill(left: String, right: String, settings: AppSettings) {
        filledKey = [ThemeRegistry.shared.generation, effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 1 : 0]
        let a = DiffAligner.splitLines(left), b = DiffAligner.splitLines(right)
        let rows = DiffAligner.rows(old: a, new: b)
        var lt = "", rt = ""
        rowStarts = []
        for r in rows {
            rowStarts.append((lt as NSString).length)
            lt += (r.leftLine.map { a[$0] } ?? "") + "\n"
            rt += (r.rightLine.map { b[$0] } ?? "") + "\n"
        }
        let font = leftView.font ?? .monospacedSystemFont(ofSize: 13, weight: .regular)
        let theme = EditorTheme.current(for: effectiveAppearance)
        let la = NSMutableAttributedString(string: lt, attributes: [.font: font, .foregroundColor: theme.foreground])
        let ra = NSMutableAttributedString(string: rt, attributes: [.font: font, .foregroundColor: theme.foreground])
        for (attr, text) in [(la, lt), (ra, rt)] where language != .plain && (text as NSString).length < 3_000_000 {
            let hl = SyntaxHighlighter(language: language)
            hl.reset(text: text as NSString)
            for t in hl.tokens(in: NSRange(location: 0, length: (text as NSString).length)) {
                if let c = theme.colors[t.kind] { attr.addAttribute(.foregroundColor, value: c, range: t.range) }
            }
        }
        for v in [leftView, rightView] { v.backgroundColor = theme.background; v.insertionPointColor = theme.foreground }
        let lns = lt as NSString, rns = rt as NSString
        var pos = 0, rightPos = 0
        for r in rows {
            let lr = lns.lineRange(for: NSRange(location: pos, length: 0))
            let rr = rns.lineRange(for: NSRange(location: rightPos, length: 0))
            if let c = color(r.left, dark: theme.isDark) { la.addAttribute(.backgroundColor, value: c, range: lr) }
            if let c = color(r.right, dark: theme.isDark) { ra.addAttribute(.backgroundColor, value: c, range: rr) }
            pos = NSMaxRange(lr); rightPos = NSMaxRange(rr)
        }
        leftView.textStorage?.setAttributedString(la)
        rightView.textStorage?.setAttributedString(ra)

        hunkRows = []; current = -1
        var start: Int?
        for (i, r) in rows.enumerated() {
            let changed = !(r.left == .same && r.right == .same)
            if changed && start == nil { start = i }
            if !changed, let s = start { hunkRows.append(s..<i); start = nil }
        }
        if let s = start { hunkRows.append(s..<rows.count) }
        countLabel.stringValue = hunkRows.isEmpty ? "No differences" : "\(hunkRows.count) change\(hunkRows.count == 1 ? "" : "s")"
    }

    private func goTo(_ idx: Int) {
        guard !hunkRows.isEmpty else { return }
        current = (idx + hunkRows.count) % hunkRows.count
        let row = hunkRows[current].lowerBound
        guard row < rowStarts.count, let lm = leftView.layoutManager else { return }
        let glyph = lm.glyphIndexForCharacter(at: rowStarts[row])
        let rect = lm.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        leftScroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, rect.minY - 60)))
        leftScroll.reflectScrolledClipView(leftScroll.contentView)
        countLabel.stringValue = "Change \(current + 1) of \(hunkRows.count)"
    }

    @objc func nextChange() { goTo(current + 1) }
    @objc func previousChange() { goTo(current < 0 ? hunkRows.count - 1 : current - 1) }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        fill(left: sourceLeft, right: sourceRight, settings: settings)
    }

    deinit { MainActor.assumeIsolated { observers.forEach(NotificationCenter.default.removeObserver) } }
}
