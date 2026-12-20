import AppKit
import MokaCore

/// A single tab in the tab bar.
@MainActor
final class TabItemView: NSView {
    let path: String
    var onSelect: (() -> Void)?
    var onClose: (() -> Void)?
    var onContext: ((NSEvent) -> Void)?
    private let label = NSTextField(labelWithString: "")
    private let close = NSButton()
    private let dirtyDot = NSView()
    var isActive = false { didSet { needsDisplay = true; applyLabelColor(); close.alphaValue = isActive ? 1 : 0 } }
    /// Kept for callers from before Folio II; every theme now draws the one Folio tab.
    var roast = true
    /// Folio II tab: a 32 pt pill, radius 9, inside a 44 pt strip.
    static let roastRadius: CGFloat = 9
    static let roastHeight: CGFloat = 44
    static let pillHeight: CGFloat = 32
    private var heightConstraint: NSLayoutConstraint!
    var isDirty = false { didSet { dirtyDot.isHidden = !isDirty } }
    private var tracking: NSTrackingArea?
    private var hovering = false { didSet { close.alphaValue = (hovering || isActive) ? 1 : 0.0; needsDisplay = true } }
    private let kindTag = NSTextField(labelWithString: "")
    private let icon = NSImageView()

    init(path: String, title: String) {
        self.path = path
        super.init(frame: .zero)
        label.stringValue = title
        label.font = UI.Font.ui(14, .medium)
        label.lineBreakMode = .byTruncatingMiddle
        label.toolTip = path
        close.image = FolioIcons.image("close", size: 13)
        close.isBordered = false
        close.imageScaling = .scaleNone
        close.target = self
        close.action = #selector(closeTapped)
        close.alphaValue = 0
        close.setAccessibilityLabel("Close \(title)")
        dirtyDot.wantsLayer = true
        dirtyDot.layer?.cornerRadius = 3
        dirtyDot.isHidden = true
        // The file kind: a short italic mono tag ("php", "ts") in the accent, or the Folio document glyph.
        let short = Self.shortTag(for: path)
        kindTag.stringValue = short ?? ""
        kindTag.isHidden = short == nil
        icon.image = FolioIcons.image("doc", size: 15)
        icon.isHidden = short != nil
        let leadingMark = NSStackView(views: [kindTag, icon])
        for v in [leadingMark, label, close, dirtyDot] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        heightConstraint = heightAnchor.constraint(equalToConstant: Self.roastHeight)
        NSLayoutConstraint.activate([
            heightConstraint,
            leadingMark.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            leadingMark.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: leadingMark.trailingAnchor, constant: 7),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.widthAnchor.constraint(lessThanOrEqualToConstant: 220),
            dirtyDot.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 6),
            dirtyDot.centerYAnchor.constraint(equalTo: centerYAnchor),
            dirtyDot.widthAnchor.constraint(equalToConstant: 6), dirtyDot.heightAnchor.constraint(equalToConstant: 6),
            close.leadingAnchor.constraint(equalTo: dirtyDot.trailingAnchor, constant: 4),
            close.centerYAnchor.constraint(equalTo: centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 16),
            close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
        ])
        applyLabelColor()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func applyLabelColor() {
        let t = ChromeTheme.current(for: self)
        label.textColor = isActive ? t.text : t.secondaryText
        kindTag.font = NSFontManager.shared.convert(UI.Font.monoUI(11), toHaveTrait: .italicFontMask)
        kindTag.textColor = t.accent
        icon.contentTintColor = t.secondaryText
        close.contentTintColor = t.secondaryText
        dirtyDot.layer?.backgroundColor = t.accent.cgColor
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); applyLabelColor(); needsDisplay = true }

    var labelFontForTesting: NSFont { label.font ?? UI.Font.ui(UI.Font.base) }
    var cornerRadiusForTesting: CGFloat { Self.roastRadius }
    var drawsRimForTesting: Bool { false }
    var closeButtonForTesting: NSButton { close }
    var dirtyDotVisibleForTesting: Bool { !dirtyDot.isHidden }

    /// The short language tag Folio II prints before a file name, nil for kinds without one.
    static func shortTag(for path: String) -> String? {
        switch Language.detect(path: path) {
        case .php: return "php"
        case .blade: return "blade"
        case .twig: return "twig"
        case .html: return "html"
        case .javascript: return "js"
        case .typescript: return "ts"
        case .python: return "py"
        case .swift: return "swift"
        case .css: return "css"
        case .sql: return "sql"
        default: return nil
        }
    }

    /// Kept for the file tree and menus: the Folio document glyph.
    static func icon(for path: String) -> NSImage? { FolioIcons.image("doc", size: 14) }

    @objc private func closeTapped() { onClose?() }

    override func mouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 { onClose?(); return }
        onSelect?()
    }
    override func otherMouseDown(with event: NSEvent) { onClose?() }
    override func rightMouseDown(with event: NSEvent) { onContext?(event) }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        addTrackingArea(tracking!)
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    /// Folio II: the selected tab sits on the navigation colour as a 32 pt pill; hover shows the 4 % wash.
    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let inset = (bounds.height - Self.pillHeight) / 2
        let pill = NSBezierPath(roundedRect: bounds.insetBy(dx: 3, dy: inset), xRadius: Self.roastRadius, yRadius: Self.roastRadius)
        if isActive { t.panel.setFill(); pill.fill() }
        else if hovering { t.hoverWash.setFill(); pill.fill() }
    }
}

/// Tab strip + editor container + empty state.
@MainActor
final class EditorArea: ThemedView {
    convenience init() { self.init(frame: .zero) }
    var onSelect: ((Int) -> Void)?
    var onClose: ((Int) -> Void)?
    var onCloseOthers: ((Int) -> Void)?
    var onCloseAll: (() -> Void)?
    var onReveal: ((Int) -> Void)?
    var onSplit: ((Int, Bool, Bool) -> Void)?

    private let tabScroll = NSScrollView()
    private let tabStack = NSStackView()
    private let container = NSView()
    private let emptyState = NSStackView()
    private var tabs: [TabItemView] = []
    private let doc = FlippedView()
    private var current: NSView?
    private var overlay: NSView?
    private var stripHeight: NSLayoutConstraint!
    /// "Changed on disk by …" above the active editor.
    let conflictBar = DiskConflictBar()
    private var conflictHeight: NSLayoutConstraint!
    private var roastObserver: RoastAppearanceObserver?
    /// The folder paths are shown relative to (the worktree); nil shows them from the home folder.
    var pathRoot: String? { didSet { if pathRoot != oldValue { setPath(shownPath) } } }
    private var shownPath: String?
    /// Folio II path bar under the tabs: the active file's folders and name, Instrument Sans 13.
    let pathBar = NSTextField(labelWithString: "")
    private var pathHeight: NSLayoutConstraint!
    static let pathBarHeight: CGFloat = 37

    override init(frame: NSRect) {
        super.init(frame: frame)
        fill = { $0.editor }
        tabStack.orientation = .horizontal
        tabStack.spacing = 0
        tabStack.translatesAutoresizingMaskIntoConstraints = true
        doc.translatesAutoresizingMaskIntoConstraints = true
        doc.addSubview(tabStack)
        tabScroll.documentView = doc
        tabScroll.hasHorizontalScroller = false
        tabScroll.drawsBackground = false
        tabScroll.contentView.drawsBackground = false
        tabScroll.horizontalScrollElasticity = .allowed
        tabScroll.verticalScrollElasticity = .none
        tabScroll.translatesAutoresizingMaskIntoConstraints = false
        container.translatesAutoresizingMaskIntoConstraints = false
        let sep = ThemedView(); sep.fill = { $0.hairline }; sep.translatesAutoresizingMaskIntoConstraints = false
        sep.heightAnchor.constraint(equalToConstant: 1).isActive = true
        pathBar.translatesAutoresizingMaskIntoConstraints = false
        pathBar.lineBreakMode = .byTruncatingHead
        pathBar.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let pathHolder = NSView(); pathHolder.translatesAutoresizingMaskIntoConstraints = false
        pathHolder.addSubview(pathBar)
        addSubview(tabScroll); addSubview(sep); addSubview(pathHolder); addSubview(container)
        pathHeight = pathHolder.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            pathHeight,
            pathHolder.topAnchor.constraint(equalTo: sep.bottomAnchor),
            pathHolder.leadingAnchor.constraint(equalTo: leadingAnchor),
            pathHolder.trailingAnchor.constraint(equalTo: trailingAnchor),
            pathBar.leadingAnchor.constraint(equalTo: pathHolder.leadingAnchor, constant: 20),
            pathBar.trailingAnchor.constraint(lessThanOrEqualTo: pathHolder.trailingAnchor, constant: -20),
            pathBar.centerYAnchor.constraint(equalTo: pathHolder.centerYAnchor),
        ])
        pathHolder.clipsToBounds = true

        emptyState.orientation = .vertical
        emptyState.alignment = .centerX
        emptyState.spacing = 9
        emptyState.translatesAutoresizingMaskIntoConstraints = false
        // Folio II empty state: the cup, a Fraunces line and the shortcuts as quiet label / mono key pairs.
        let cup = NSImageView(image: FolioIcons.image("cup", size: 34) ?? NSImage())
        cup.contentTintColor = ChromeTheme.current().mutedText
        emptyState.addArrangedSubview(cup)
        let title = NSTextField(labelWithString: "Nothing brewing yet")
        title.font = UI.Font.heading(22)
        title.textColor = ChromeTheme.current().text
        emptyState.addArrangedSubview(title)
        emptyState.setCustomSpacing(18, after: title)
        for (t, k) in [("Search Everywhere", "Double ⇧"), ("Go to File", "⇧⌘O"), ("Go to Class", "⌘O"),
                       ("Find in Project", "⇧⌘F"), ("Switch Worktree", "⌃⌘T"), ("Terminal", "⌥F12")] {
            let l = NSTextField(labelWithString: "")
            l.attributedStringValue = {
                let s = NSMutableAttributedString(string: t + "   ", attributes: [.font: UI.Font.ui(14), .foregroundColor: UI.dynamic { $0.secondaryText }])
                s.append(NSAttributedString(string: k, attributes: [.font: UI.Font.monoUI(12), .foregroundColor: UI.dynamic { $0.mutedText }]))
                return s
            }()
            emptyState.addArrangedSubview(l)
        }
        container.addSubview(emptyState)
        conflictBar.translatesAutoresizingMaskIntoConstraints = false
        conflictBar.isHidden = true
        container.addSubview(conflictBar)
        conflictHeight = conflictBar.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            conflictBar.topAnchor.constraint(equalTo: container.topAnchor),
            conflictBar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            conflictBar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            conflictHeight,
        ])

        stripHeight = tabScroll.heightAnchor.constraint(equalToConstant: UI.Control.regular)
        NSLayoutConstraint.activate([
            stripHeight,
            tabScroll.topAnchor.constraint(equalTo: topAnchor),
            tabScroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            tabScroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            sep.topAnchor.constraint(equalTo: tabScroll.bottomAnchor),
            sep.leadingAnchor.constraint(equalTo: leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: trailingAnchor),
            container.topAnchor.constraint(equalTo: pathHolder.bottomAnchor),
            container.leadingAnchor.constraint(equalTo: leadingAnchor),
            container.trailingAnchor.constraint(equalTo: trailingAnchor),
            container.bottomAnchor.constraint(equalTo: bottomAnchor),
            emptyState.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        roastObserver = RoastAppearanceObserver { [weak self] in self?.refreshRoast() }
    }
    required init?(coder: NSCoder) { fatalError() }

    private var tabHeight: CGFloat { TabItemView.roastHeight }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); roastObserver?.appearanceChanged() }

    /// Applies the Roast tab look (or today's) to every tab and the strip after a theme flip. The editor text is untouched.
    func refreshRoast() {
        stripHeight.constant = TabItemView.roastHeight
        layoutTabs()
        needsLayout = true
    }

    var tabViewsForTesting: [TabItemView] { tabs }
    var stripHeightForTesting: CGFloat { stripHeight.constant }

    /// Rebuilds the tab strip from the documents and shows the active one.
    func show(documents: [Document], active: Int, editorFor: (Document) -> NSView = { $0.editor }) {
        tabStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        tabs = []
        for (i, d) in documents.enumerated() {
            let t = TabItemView(path: d.path, title: disambiguatedName(d, in: documents))
            t.isActive = i == active
            t.isDirty = d.isDirty
            t.onSelect = { [weak self] in self?.onSelect?(i) }
            t.onClose = { [weak self] in self?.onClose?(i) }
            t.onContext = { [weak self, weak t] event in
                guard let self, let t else { return }
                let m = NSMenu()
                m.addItem(ClosureMenuItem("Close") { self.onClose?(i) })
                m.addItem(ClosureMenuItem("Close Others") { self.onCloseOthers?(i) })
                m.addItem(ClosureMenuItem("Close All") { self.onCloseAll?() })
                m.addItem(.separator())
                if let onSplit = self.onSplit {
                    m.addItem(ClosureMenuItem("Split Right") { onSplit(i, true, false) })
                    m.addItem(ClosureMenuItem("Split and Move Right") { onSplit(i, true, true) })
                    m.addItem(ClosureMenuItem("Split Down") { onSplit(i, false, false) })
                    m.addItem(ClosureMenuItem("Split and Move Down") { onSplit(i, false, true) })
                    m.addItem(.separator())
                }
                m.addItem(ClosureMenuItem("Select in Project Tree") { self.onReveal?(i) })
                m.addItem(ClosureMenuItem("Copy Path") {
                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(d.path, forType: .string)
                })
                m.addItem(ClosureMenuItem("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: d.path)])
                })
                NSMenu.popUpContextMenu(m, with: event, for: t)
            }
            tabStack.addArrangedSubview(t)
            tabs.append(t)
        }
        let next: NSView? = documents.indices.contains(active) ? editorFor(documents[active]) : nil
        if next !== current {
            // An overlay hides the active view; a view leaving must not stay hidden, one arriving stays under it.
            current?.isHidden = false
            current?.removeFromSuperview()
            if let next {
                next.isHidden = overlay != nil
                next.translatesAutoresizingMaskIntoConstraints = false
                container.addSubview(next)
                NSLayoutConstraint.activate([
                    next.topAnchor.constraint(equalTo: conflictBar.bottomAnchor),
                    next.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                    next.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                    next.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                ])
            }
            current = next
        }
        emptyState.isHidden = next != nil
        setPath(documents.indices.contains(active) ? documents[active].path : nil)
        stripHeight.constant = TabItemView.roastHeight
        layoutTabs()
        if tabs.indices.contains(active) {
            tabs[active].scrollToVisible(tabs[active].bounds)
        }
    }

    /// Shows the folders and name of `path` in the path bar (nil hides the bar).
    func setPath(_ path: String?) {
        shownPath = path
        guard let path else { pathBar.stringValue = ""; pathHeight.constant = 0; return }
        let rel: String = {
            if let root = pathRoot, path.hasPrefix(root + "/") { return String(path.dropFirst(root.count + 1)) }
            return (path as NSString).abbreviatingWithTildeInPath
        }()
        let parts = rel.split(separator: "/").map(String.init)
        let t = ChromeTheme.current(for: self)
        let s = NSMutableAttributedString()
        for (i, p) in parts.enumerated() {
            if i > 0 { s.append(NSAttributedString(string: "   ›   ", attributes: [.font: UI.Font.ui(11), .foregroundColor: t.mutedText])) }
            let last = i == parts.count - 1
            s.append(NSAttributedString(string: p, attributes: [.font: UI.Font.ui(13, last ? .medium : .regular),
                                                                .foregroundColor: last ? t.text : t.secondaryText]))
        }
        pathBar.attributedStringValue = s
        pathHeight.constant = Self.pathBarHeight
    }
    var pathForTesting: String { pathBar.stringValue }

    /// Shows the bar for the active document's conflict (nil hides it).
    func setConflict(_ writer: String?) {
        conflictBar.isHidden = writer == nil
        conflictHeight.constant = writer == nil ? 0 : DiskConflictBar.height
        if let writer { conflictBar.show(sessionTitle: writer) }
    }

    private func layoutTabs() {
        let size = tabStack.fittingSize
        tabStack.frame = NSRect(x: 0, y: 0, width: size.width, height: tabHeight)
        doc.frame = NSRect(x: 0, y: 0, width: max(size.width, tabScroll.contentSize.width), height: tabHeight)
        tabStack.layoutSubtreeIfNeeded()
        // Manually framed, layer-backed views must be told to repaint after their frames change.
        doc.needsDisplay = true
        for t in tabs { t.needsDisplay = true; t.subviews.forEach { $0.needsDisplay = true } }
    }

    override func layout() {
        super.layout()
        layoutTabs()
    }

    func updateDirty(documents: [Document]) {
        for (t, d) in zip(tabs, documents) { t.isDirty = d.isDirty }
    }

    /// "index.php — users" when several tabs share a name.
    private func disambiguatedName(_ d: Document, in all: [Document]) -> String {
        let same = all.filter { $0.name == d.name }
        guard same.count > 1 else { return d.name }
        return "\(d.name) — \(((d.path as NSString).deletingLastPathComponent as NSString).lastPathComponent)"
    }
}

final class FlippedView: NSView { override var isFlipped: Bool { true } }

/// NSMenuItem that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(_ title: String, key: String = "", _ handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: key)
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { handler() }
}

extension EditorArea {
    /// Shows `view` over the document area while keeping the tab strip usable; pass nil to remove it.
    func setOverlay(_ view: NSView?) {
        overlay?.removeFromSuperview()
        overlay = view
        current?.isHidden = view != nil
        emptyState.isHidden = current != nil || view != nil
        guard let view else { return }
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }
}
