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
    /// Roast look: ui 13 pt text, the selected tab on `fill` with a 1-px `rim`, radius 10, and a taller tab.
    var roast = false { didSet { if roast != oldValue { applyRoast() } } }
    static let roastRadius: CGFloat = 10
    static let roastHeight: CGFloat = 36
    private var heightConstraint: NSLayoutConstraint!
    var isDirty = false { didSet { dirtyDot.isHidden = !isDirty } }
    private var tracking: NSTrackingArea?
    private var hovering = false { didSet { close.alphaValue = (hovering || isActive) ? 1 : 0.0; needsDisplay = true } }

    init(path: String, title: String) {
        self.path = path
        super.init(frame: .zero)
        label.stringValue = title
        label.font = UI.Font.ui(UI.Font.base)
        label.lineBreakMode = .byTruncatingMiddle
        label.toolTip = path
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close")?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold))
        close.isBordered = false
        close.target = self
        close.action = #selector(closeTapped)
        close.alphaValue = 0
        dirtyDot.wantsLayer = true
        dirtyDot.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        dirtyDot.layer?.cornerRadius = UI.Radius.small
        dirtyDot.isHidden = true
        for v in [label, close, dirtyDot] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        heightConstraint = heightAnchor.constraint(equalToConstant: UI.Control.regular)
        let icon = NSImageView()
        icon.image = Self.icon(for: path)
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)
        NSLayoutConstraint.activate([
            heightConstraint,
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 14),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.widthAnchor.constraint(lessThanOrEqualToConstant: 200),
            dirtyDot.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 5),
            dirtyDot.centerYAnchor.constraint(equalTo: centerYAnchor),
            dirtyDot.widthAnchor.constraint(equalToConstant: 6), dirtyDot.heightAnchor.constraint(equalToConstant: 6),
            close.leadingAnchor.constraint(equalTo: dirtyDot.trailingAnchor, constant: 4),
            close.centerYAnchor.constraint(equalTo: centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 14),
            close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    private func applyLabelColor() {
        if roast { let t = ChromeTheme.current(for: self); label.textColor = isActive ? t.text : t.secondaryText }
        else { label.textColor = isActive ? .labelColor : .secondaryLabelColor }
    }

    private func applyRoast() {
        label.font = roast ? UI.Font.ui(13) : UI.Font.ui(UI.Font.base)
        heightConstraint.constant = roast ? Self.roastHeight : UI.Control.regular
        applyLabelColor()
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); applyLabelColor(); needsDisplay = true }

    var labelFontForTesting: NSFont { label.font ?? UI.Font.ui(UI.Font.base) }
    var cornerRadiusForTesting: CGFloat { roast ? Self.roastRadius : UI.Radius.small }
    var drawsRimForTesting: Bool { roast && isActive }
    var closeButtonForTesting: NSButton { close }
    var dirtyDotVisibleForTesting: Bool { !dirtyDot.isHidden }

    static func icon(for path: String) -> NSImage? {
        let (symbol, color): (String, NSColor) = {
            switch Language.detect(path: path) {
            case .php: return ("p.square.fill", .systemIndigo)
            case .blade, .twig, .html: return ("chevron.left.forwardslash.chevron.right", UI.Status.warning)
            case .javascript: return ("j.square.fill", .systemYellow)
            case .typescript: return ("t.square.fill", UI.Status.info)
            case .python: return ("p.circle.fill", .systemTeal)
            case .swift: return ("swift", UI.Status.warning)
            case .css: return ("number.square.fill", .systemPurple)
            case .sql: return ("cylinder", UI.Status.neutral)
            default: return ("doc", .secondaryLabelColor)
            }
        }()
        return NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .regular).applying(.init(paletteColors: [color])))
    }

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

    // New UI tabs: no separators, hover background, accent underline on the selected tab.
    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        if roast {
            let pill = NSBezierPath(roundedRect: bounds.insetBy(dx: 2.5, dy: 3.5), xRadius: Self.roastRadius, yRadius: Self.roastRadius)
            if isActive { t.fill.setFill(); pill.fill(); t.rim.setStroke(); pill.lineWidth = 1; pill.stroke() }
            else if hovering { t.fill.withAlphaComponent(0.6).setFill(); pill.fill() }
            return
        }
        if hovering && !isActive {
            t.hover.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 4), xRadius: UI.Radius.small, yRadius: UI.Radius.small).fill()
        }
        if isActive {
            t.accent.setFill()
            NSRect(x: 4, y: 0, width: bounds.width - 8, height: 2).fill()
        }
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
        let sep = NSBox(); sep.boxType = .separator; sep.translatesAutoresizingMaskIntoConstraints = false
        addSubview(tabScroll); addSubview(sep); addSubview(container)

        emptyState.orientation = .vertical
        emptyState.alignment = .centerX
        emptyState.spacing = 8
        emptyState.translatesAutoresizingMaskIntoConstraints = false
        for (t, k) in [("Search Everywhere", "Double ⇧"), ("Go to File", "⇧⌘O"), ("Go to Class", "⌘O"),
                       ("Find in Project", "⇧⌘F"), ("Switch Worktree", "⌃⌘T"), ("Terminal", "⌥F12")] {
            let l = NSTextField(labelWithString: "\(t)   \(k)")
            l.font = UI.Font.ui(UI.Font.base)
            l.textColor = .tertiaryLabelColor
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
            tabScroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            tabScroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            sep.topAnchor.constraint(equalTo: tabScroll.bottomAnchor),
            sep.leadingAnchor.constraint(equalTo: leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: trailingAnchor),
            container.topAnchor.constraint(equalTo: sep.bottomAnchor),
            container.leadingAnchor.constraint(equalTo: leadingAnchor),
            container.trailingAnchor.constraint(equalTo: trailingAnchor),
            container.bottomAnchor.constraint(equalTo: bottomAnchor),
            emptyState.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        roastObserver = RoastAppearanceObserver { [weak self] in self?.refreshRoast() }
    }
    required init?(coder: NSCoder) { fatalError() }

    private var isRoast: Bool { IconCatalog.isRoast(for: self) }
    private var tabHeight: CGFloat { isRoast ? TabItemView.roastHeight : 30 }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); roastObserver?.appearanceChanged() }

    /// Applies the Roast tab look (or today's) to every tab and the strip after a theme flip. The editor text is untouched.
    func refreshRoast() {
        let r = isRoast
        stripHeight.constant = r ? TabItemView.roastHeight : UI.Control.regular
        for t in tabs { t.roast = r }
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
            t.roast = isRoast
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
        stripHeight.constant = isRoast ? TabItemView.roastHeight : UI.Control.regular
        layoutTabs()
        if tabs.indices.contains(active) {
            tabs[active].scrollToVisible(tabs[active].bounds)
        }
    }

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
