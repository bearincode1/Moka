import AppKit
import MokaCore

/// Focus mode's session switcher: one tab per listed session (the list's order, Done left out), then `+`, a ⌄ menu
/// with every tab and the Done sessions, and ⤡ to bring the list back.
@MainActor final class SessionTabStrip: ThemedView {
    var onSelect: ((UUID) -> Void)?
    var onNew: (() -> Void)?
    var onExitFocus: (() -> Void)?
    /// The new-session draft's tab, first when one is open.
    var onSelectDraft: (() -> Void)?
    private lazy var draftTab = SessionTabButton(target: self, action: #selector(draftTapped))
    private var draftSelected = false
    /// Every tab with its status, the Done sessions, and New Session.
    let overflowMenu = NSMenu()

    static let height: CGFloat = 32
    static let maxTabWidth: CGFloat = 160

    private let scroll = NSScrollView()
    private let stack = NSStackView()
    private let plus = ToolbarIconButton(symbol: "plus", tip: "New Agent Session", target: nil, action: nil)
    private let more = ToolbarIconButton(symbol: "chevron.down", tip: "All sessions", target: nil, action: nil)
    private let exit = ToolbarIconButton(symbol: "arrow.down.right.and.arrow.up.left", tip: "Show the session list", target: nil, action: nil)
    private var tabs: [(id: UUID, button: SessionTabButton)] = []
    private var selected: UUID?

    override init(frame: NSRect) {
        super.init(frame: frame)
        fill = { $0.panel }
        bottomBorder = true
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        scroll.documentView = doc
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        scroll.horizontalScrollElasticity = .allowed
        scroll.translatesAutoresizingMaskIntoConstraints = false
        plus.target = self; plus.action = #selector(newTapped)
        more.target = self; more.action = #selector(moreTapped)
        exit.target = self; exit.action = #selector(exitTapped)
        for v in [scroll, plus, more, exit] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor), scroll.trailingAnchor.constraint(equalTo: plus.leadingAnchor, constant: -2),
            plus.trailingAnchor.constraint(equalTo: more.leadingAnchor, constant: -2), plus.centerYAnchor.constraint(equalTo: centerYAnchor),
            more.trailingAnchor.constraint(equalTo: exit.leadingAnchor, constant: -2), more.centerYAnchor.constraint(equalTo: centerYAnchor),
            exit.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8), exit.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor), stack.topAnchor.constraint(equalTo: doc.topAnchor),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor), stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            doc.heightAnchor.constraint(equalTo: scroll.contentView.heightAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Rebuilds the tabs for `sessions` (already in list order) and the overflow menu (`done` adds the Done sessions).
    /// `draft`: nil without a draft, otherwise whether its tab is the selected one.
    func show(_ sessions: [AgentSessionRecord], selected: UUID?, done: [AgentSessionRecord] = [], draft: Bool? = nil) {
        self.selected = selected
        draftSelected = draft == true
        if let draft {
            if draftTab.superview == nil { stack.insertArrangedSubview(draftTab, at: 0) }
            draftTab.configureDraft(selected: draft)
        } else if draftTab.superview != nil {
            draftTab.removeFromSuperview()
        }
        let ids = sessions.map(\.id)
        if ids != tabs.map(\.id) {
            tabs.forEach { $0.button.removeFromSuperview() }
            tabs = sessions.map { r in
                let b = SessionTabButton(target: self, action: #selector(tabTapped(_:)))
                stack.addArrangedSubview(b)
                return (r.id, b)
            }
        }
        for (r, t) in zip(sessions, tabs) { t.button.configure(r, selected: r.id == selected) }
        overflowMenu.removeAllItems()
        for r in sessions + done {
            let it = NSMenuItem(title: r.title, action: #selector(menuSelect(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = r.id
            it.image = SessionTabButton.glyph(r.status)
            it.state = r.id == selected ? .on : .off
            overflowMenu.addItem(it)
        }
        if !overflowMenu.items.isEmpty { overflowMenu.addItem(.separator()) }
        let new = NSMenuItem(title: "New Session", action: #selector(newTapped), keyEquivalent: "")
        new.target = self
        overflowMenu.addItem(new)
    }

    @objc private func tabTapped(_ sender: NSButton) {
        guard let t = tabs.first(where: { $0.button === sender }) else { return }
        onSelect?(t.id)
    }
    @objc private func menuSelect(_ sender: NSMenuItem) { if let id = sender.representedObject as? UUID { onSelect?(id) } }
    @objc private func newTapped() { onNew?() }
    @objc private func draftTapped() { onSelectDraft?() }
    @objc private func exitTapped() { onExitFocus?() }
    @objc private func moreTapped() { overflowMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: more.bounds.height + 4), in: more) }

    // MARK: Test accessors

    var tabTitles: [String] { tabs.map(\.button.sessionTitle) }
    var selectedTitle: String? { draftSelected ? draftTab.sessionTitle : tabs.first { $0.id == selected }?.button.sessionTitle }
    var exitButtonForTesting: NSButton { exit }
    func clickTabForTesting(_ title: String) { tabs.first { $0.button.sessionTitle == title }?.button.performClick(nil) }
}

/// One focus-mode tab: the session's status glyph and its title, truncated; the selected tab is filled.
@MainActor final class SessionTabButton: NSButton {
    private(set) var sessionTitle = ""
    private var isSelectedTab = false { didSet { needsDisplay = true } }

    init(target: AnyObject, action: Selector) {
        super.init(frame: .zero)
        self.target = target
        self.action = action
        isBordered = false
        imagePosition = .imageLeading
        imageHugsTitle = true
        lineBreakMode = .byTruncatingTail
        font = UI.Font.ui(UI.Font.base)
        setButtonType(.momentaryChange)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(lessThanOrEqualToConstant: SessionTabStrip.maxTabWidth).isActive = true
        heightAnchor.constraint(equalToConstant: 24).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ r: AgentSessionRecord, selected: Bool) {
        sessionTitle = r.title
        title = " " + r.title + "  "
        image = Self.glyph(r.status)
        toolTip = r.title + " · " + SessionFormat.statusText(r.status)
        isSelectedTab = selected
        setAccessibilityLabel(r.title + ", " + SessionFormat.statusText(r.status))
    }

    /// The draft's tab: italic "New session" with a pencil.
    func configureDraft(selected: Bool) {
        sessionTitle = NewSessionDraftView.title
        title = " " + sessionTitle + "  "
        font = NSFontManager.shared.convert(UI.Font.ui(UI.Font.base), toHaveTrait: .italicFontMask)
        image = NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold))
        toolTip = "New session (not started yet)"
        isSelectedTab = selected
        setAccessibilityLabel("New session draft")
    }

    /// The list's status colours as a small filled glyph.
    static func glyph(_ s: SessionStatus) -> NSImage? {
        let (symbol, color): (String, NSColor) = {
            switch SessionGroup.group(of: s) {
            case .needsYou: return ("exclamationmark.triangle.fill", .systemOrange)
            case .working: return ("circle.fill", .systemBlue)
            case .readyForReview: return ("checkmark.circle.fill", .systemGreen)
            case .idle: return (s == .failed ? "xmark.circle.fill" : "circle", s == .failed ? .systemRed : .secondaryLabelColor)
            case .done: return ("checkmark.circle", .tertiaryLabelColor)
            }
        }()
        return NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold).applying(.init(paletteColors: [color])))
    }

    override func draw(_ dirtyRect: NSRect) {
        if isSelectedTab {
            ChromeTheme.current(for: self).selected.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: UI.Radius.large, yRadius: UI.Radius.large).fill()
        }
        super.draw(dirtyRect)
    }
}

@MainActor private final class FlippedView: NSView { override var isFlipped: Bool { true } }
