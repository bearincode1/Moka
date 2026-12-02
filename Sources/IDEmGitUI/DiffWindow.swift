import AppKit
import IDEmSyntax
import IDEmEditor
import IDEmGit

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
    private let leftView = NSTextView(), rightView = NSTextView()
    private let leftScroll = NSScrollView(), rightScroll = NSScrollView()
    private var hunkRows: [Range<Int>] = []
    private var rowStarts: [Int] = []
    private var current = -1
    private var syncing = false
    private let countLabel = NSTextField(labelWithString: "")
    private var observers: [NSObjectProtocol] = []
    private var language: Language = .plain

    init(title: String, leftTitle: String, left: String, rightTitle: String, right: String,
         language: Language, settings: AppSettings) {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
                           styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        win.title = title
        win.isReleasedWhenClosed = false
        win.center()
        super.init(window: win)
        win.delegate = self
        self.language = language
        build(window: win, leftTitle: leftTitle, rightTitle: rightTitle, settings: settings)
        fill(left: left, right: right, settings: settings)
    }
    required init?(coder: NSCoder) { fatalError() }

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
        tv.backgroundColor = .textBackgroundColor
        tv.textColor = .textColor
        scroll.documentView = tv
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.drawsBackground = true
        scroll.contentView.postsBoundsChangedNotifications = true
    }

    private func build(window: NSWindow, leftTitle: String, rightTitle: String, settings: AppSettings) {
        let font = NSFont(name: settings.fontName, size: settings.fontSize) ?? .monospacedSystemFont(ofSize: settings.fontSize, weight: .regular)
        configure(leftView, scroll: leftScroll, font: font)
        configure(rightView, scroll: rightScroll, font: font)

        func header(_ t: String) -> NSTextField {
            let l = NSTextField(labelWithString: t)
            l.font = .systemFont(ofSize: 11, weight: .medium)
            l.textColor = .secondaryLabelColor
            l.lineBreakMode = .byTruncatingMiddle
            return l
        }
        func pane(_ h: NSTextField, _ s: NSScrollView) -> NSView {
            let st = NSStackView(views: [h, s])
            st.orientation = .vertical; st.spacing = 2; st.alignment = .leading
            h.setContentHuggingPriority(.required, for: .vertical)
            s.translatesAutoresizingMaskIntoConstraints = false
            s.widthAnchor.constraint(equalTo: st.widthAnchor).isActive = true
            return st
        }
        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(pane(header(leftTitle), leftScroll))
        split.addArrangedSubview(pane(header(rightTitle), rightScroll))
        // Equal halves.
        if split.arrangedSubviews.count == 2 {
            split.arrangedSubviews[0].widthAnchor.constraint(equalTo: split.arrangedSubviews[1].widthAnchor).isActive = true
        }

        let prev = NSButton(title: "Previous Change", target: self, action: #selector(previousChange))
        prev.keyEquivalent = String(UnicodeScalar(NSF7FunctionKey)!)
        prev.keyEquivalentModifierMask = [.shift]
        let next = NSButton(title: "Next Change", target: self, action: #selector(nextChange))
        next.keyEquivalent = String(UnicodeScalar(NSF7FunctionKey)!)
        next.keyEquivalentModifierMask = []
        for b in [prev, next] { b.bezelStyle = .rounded; b.controlSize = .small }
        countLabel.font = .systemFont(ofSize: 11)
        countLabel.textColor = .secondaryLabelColor
        let bar = NSStackView(views: [prev, next, countLabel])
        bar.orientation = .horizontal; bar.spacing = 8
        bar.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)

        let root = NSStackView(views: [bar, split])
        root.orientation = .vertical; root.spacing = 0; root.alignment = .leading
        root.distribution = .fill
        root.arrangedSubviews.last?.setContentHuggingPriority(.defaultLow, for: .vertical)
        root.arrangedSubviews.last?.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        root.arrangedSubviews.dropLast().forEach { $0.setContentHuggingPriority(.required, for: .vertical) }
        window.contentView = root
        split.translatesAutoresizingMaskIntoConstraints = false
        split.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: NSView.boundsDidChangeNotification, object: leftScroll.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sync(from: self!.leftScroll, to: self!.rightScroll) }
        })
        observers.append(nc.addObserver(forName: NSView.boundsDidChangeNotification, object: rightScroll.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sync(from: self!.rightScroll, to: self!.leftScroll) }
        })
    }

    private func sync(from: NSScrollView, to: NSScrollView) {
        guard !syncing else { return }
        syncing = true
        let o = from.contentView.bounds.origin
        to.contentView.scroll(to: NSPoint(x: o.x, y: o.y))
        to.reflectScrolledClipView(to.contentView)
        syncing = false
    }

    private func color(_ k: DiffRowKind, left: Bool) -> NSColor? {
        switch k {
        case .same: return nil
        case .added: return NSColor.systemGreen.withAlphaComponent(0.28)
        case .modified: return NSColor.systemBlue.withAlphaComponent(0.25)
        case .removed: return NSColor.systemRed.withAlphaComponent(0.25)
        case .filler: return NSColor.gray.withAlphaComponent(0.12)
        }
    }

    private func fill(left: String, right: String, settings: AppSettings) {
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
        let theme = EditorTheme.current(for: NSApp.effectiveAppearance)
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
        var pos = 0
        for r in rows {
            let lr = lns.lineRange(for: NSRange(location: pos, length: 0))
            let rr = rns.lineRange(for: NSRange(location: pos, length: 0))
            if let c = color(r.left, left: true) { la.addAttribute(.backgroundColor, value: c, range: lr) }
            if let c = color(r.right, left: false) { ra.addAttribute(.backgroundColor, value: c, range: rr) }
            pos = NSMaxRange(lr)
        }
        leftView.textStorage?.setAttributedString(la)
        rightView.textStorage?.setAttributedString(ra)

        hunkRows = []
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

    func windowWillClose(_ notification: Notification) {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        onClose?()
    }
}
