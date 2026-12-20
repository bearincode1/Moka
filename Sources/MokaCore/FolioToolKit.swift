import AppKit

// Folio II pieces shared by the tool surfaces (Git, code review, databases, containers, debugger, terminal): one
// tab strip, one icon button and the diff colours (buttons are `RoastButton`, rows `FlatRowView`), so every tool draws the same
// way and themes only change colours. Colours come from `ChromeTheme`; fonts from `UI.Font`.

/// Type and colour roles of the tool surfaces.
public enum FolioTool {
    /// Height of a tool's tab header (Terminal / Tests / Problems, Commit / Log / Branches): 37 pt like the editor's
    /// terminal header.
    public static var tabHeaderHeight: CGFloat { max(37, UI.Font.scaled(37).rounded()) }

    /// Fraunces titles: 19 for a panel's own title, 17 for a section inside it.
    @MainActor public static func panelTitleFont() -> NSFont { UI.Font.heading(19) }
    @MainActor public static func sectionTitleFont() -> NSFont { UI.Font.heading(17) }
    /// Instrument Sans label at 13–15 pt.
    @MainActor public static func labelFont(_ size: CGFloat = 13, _ weight: NSFont.Weight = .regular) -> NSFont { UI.Font.ui(size, weight) }
    /// IBM Plex Mono for hashes, paths, SQL and branch names.
    @MainActor public static func monoFont(_ size: CGFloat = 12, _ weight: NSFont.Weight = .regular) -> NSFont { UI.Font.monoUI(size, weight) }

    // MARK: Diff colours

    /// A whole added line: meadow at low alpha.
    public static func addedLine(_ t: ChromeTheme) -> NSColor { t.meadow.withAlphaComponent(t.isDark ? 0.14 : 0.11) }
    /// A whole removed line: poppy at low alpha.
    public static func removedLine(_ t: ChromeTheme) -> NSColor { t.poppy.withAlphaComponent(t.isDark ? 0.15 : 0.09) }
    /// A modified line (side-by-side viewer): lagoon at low alpha.
    public static func modifiedLine(_ t: ChromeTheme) -> NSColor { t.lagoon.withAlphaComponent(t.isDark ? 0.14 : 0.10) }
    /// The changed characters inside a line: the same hue, stronger.
    public static func addedWord(_ t: ChromeTheme) -> NSColor { t.meadow.withAlphaComponent(t.isDark ? 0.32 : 0.26) }
    public static func removedWord(_ t: ChromeTheme) -> NSColor { t.poppy.withAlphaComponent(t.isDark ? 0.32 : 0.22) }
    public static func modifiedWord(_ t: ChromeTheme) -> NSColor { t.lagoon.withAlphaComponent(t.isDark ? 0.30 : 0.24) }
    /// Filler opposite an insertion or deletion in the side-by-side viewer.
    public static func fillerLine(_ t: ChromeTheme) -> NSColor { t.text.withAlphaComponent(0.035) }
    /// Line numbers and other gutters.
    public static func gutterText(_ t: ChromeTheme) -> NSColor { t.mutedText }
}

// MARK: - Tab strip

/// Text tabs on a 37 pt header (Terminal / Tests / Problems, Commit / Log / Branches): Instrument Sans 13, the
/// active tab in ink semibold, the others quiet. A hairline closes the header. Trailing accessories (+, ×) sit on the
/// right. API-compatible with `FlatTabBar`.
public final class FolioTabStrip: ThemedView {
    public var onSelect: ((Int) -> Void)?
    public private(set) var selectedIndex = 0
    public private(set) var buttons: [NSButton] = []
    private let stack = NSStackView()
    private let trailingStack = NSStackView()
    public enum HairlineEdge { case top, bottom, none }
    /// Where the strip's hairline runs: under the tabs (a tool's header) or above them (the terminal under code).
    public var hairlineEdge: HairlineEdge = .bottom { didSet { needsDisplay = true } }
    /// Colour of a tab's title instead of the active/quiet one (e.g. a production terminal in poppy).
    public var titleColorOverrides: [Int: NSColor] = [:] { didSet { select(selectedIndex, notify: false) } }

    public init(titles: [String], trailing: [NSView] = []) {
        super.init(frame: .zero)
        bottomBorder = false
        stack.orientation = .horizontal
        stack.spacing = 16
        stack.alignment = .centerY
        trailingStack.orientation = .horizontal
        trailingStack.spacing = 4
        trailingStack.alignment = .centerY
        for s in [stack, trailingStack] { s.translatesAutoresizingMaskIntoConstraints = false; addSubview(s) }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: FolioTool.tabHeaderHeight),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            trailingStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            trailingStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            trailingStack.leadingAnchor.constraint(greaterThanOrEqualTo: stack.trailingAnchor, constant: 8),
        ])
        stack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setTitles(titles)
        trailing.forEach { trailingStack.addArrangedSubview($0) }
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Replaces every tab (keeps the selection when it still exists).
    public func setTitles(_ titles: [String]) {
        buttons.forEach { $0.removeFromSuperview() }
        buttons = titles.enumerated().map { i, t in
            let b = NSButton(title: t, target: self, action: #selector(tapped(_:)))
            b.isBordered = false
            b.tag = i
            b.setButtonType(.momentaryChange)
            b.translatesAutoresizingMaskIntoConstraints = false
            b.setAccessibilityRole(.radioButton)
            stack.addArrangedSubview(b)
            return b
        }
        select(min(selectedIndex, max(0, titles.count - 1)), notify: false)
    }

    public func setTrailing(_ views: [NSView]) {
        trailingStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        views.forEach { trailingStack.addArrangedSubview($0) }
    }

    @objc private func tapped(_ sender: NSButton) { select(sender.tag, notify: true) }

    /// Renames a tab, e.g. to show a count ("Changes  12").
    public func setTitle(_ title: String, at i: Int) {
        guard buttons.indices.contains(i), buttons[i].title != title else { return }
        buttons[i].title = title
        select(selectedIndex, notify: false)
    }

    public func select(_ i: Int, notify: Bool = true) {
        selectedIndex = i
        let t = ChromeTheme.current(for: self)
        for (j, b) in buttons.enumerated() {
            let active = j == i
            b.attributedTitle = NSAttributedString(string: b.title, attributes: [
                .font: FolioTool.labelFont(13, active ? .semibold : .regular),
                .foregroundColor: titleColorOverrides[j] ?? (active ? t.text : t.secondaryText)])
            b.setAccessibilityValue(active)
        }
        needsDisplay = true
        if notify { onSelect?(i) }
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard hairlineEdge != .none else { return }
        ChromeTheme.current(for: self).hairline.setFill()
        let atTop = (hairlineEdge == .top) != isFlipped
        NSRect(x: 0, y: atTop ? bounds.maxY - 1 : 0, width: bounds.width, height: 1).fill(using: .sourceOver)
    }
    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); select(selectedIndex, notify: false) }
}

// MARK: - Buttons

/// The two Folio actions of the tool surfaces, drawn by `RoastButton`: primary (`action` fill) and secondary
/// (`document` fill with a hairline).
public enum FolioAction { case primary, secondary }

public extension RoastButton {
    /// A Folio action button. `compact` pins it to 28 pt for toolbars and strips; otherwise it keeps RoastButton's
    /// 34 pt. `shortcut` labels the primary button with its real binding (and makes it the Return button).
    static func folio(_ title: String, _ action: FolioAction, compact: Bool = false, shortcut: String? = nil,
                      target: AnyObject?, action selector: Selector?) -> RoastButton {
        let b = RoastButton(kind: action == .primary ? .primary(shortcut: shortcut) : .text(quiet: true),
                            title: title, target: target, action: selector)
        b.translatesAutoresizingMaskIntoConstraints = false
        if compact { b.heightAnchor.constraint(equalToConstant: max(28, UI.Font.scaled(28).rounded())).isActive = true }
        return b
    }
}

/// Borderless icon button for tool headers and toolbars: a Folio line icon when one matches the SF Symbol, else the
/// symbol at regular weight; quiet tint, ink and `hoverWash` on hover. Same initializer as `ToolbarIconButton`.
public final class FolioIconButton: NSButton {
    private var hovering = false { didSet { if hovering != oldValue { needsDisplay = true } } }
    /// Tint while not hovered (defaults to the theme's secondary text).
    public var tint: ((ChromeTheme) -> NSColor)? { didSet { needsDisplay = true } }
    public let side: CGFloat

    /// SF Symbol names that have a Folio line icon.
    public static let folioEquivalent: [String: String] = [
        "plus": "plus", "xmark": "close", "arrow.clockwise": "refresh", "magnifyingglass": "search",
        "play.fill": "play", "play": "play", "pause.fill": "pause", "pause": "pause", "pause.circle": "pause",
        "chevron.down": "down", "chevron.left": "back", "chevron.right": "next", "ellipsis": "more",
        "arrow.up.forward.square": "open", "terminal": "terminal", "apple.terminal": "terminal",
        "gearshape": "settings", "checkmark": "check", "lock": "lock", "bell": "bell", "doc": "doc",
        "doc.text": "doc", "folder": "folder", "cylinder": "db", "arrow.up": "arrow", "chevron.up.chevron.down": "both",
        "sidebar.left": "panel", "sidebar.right": "right",
    ]

    /// The Folio line icon for `symbol`, else the SF Symbol; template either way.
    @MainActor public static func glyph(_ symbol: String, size: CGFloat = 15, label: String? = nil) -> NSImage? {
        if let name = folioEquivalent[symbol], let img = FolioIcons.image(name, size: size + 1) {
            img.accessibilityDescription = label ?? name
            return img
        }
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: size - 2, weight: .regular))
        img?.isTemplate = true
        return img
    }

    public init(symbol: String, tip: String, target: AnyObject?, action: Selector?, side: CGFloat = 28) {
        self.side = side
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        image = Self.glyph(symbol, label: tip)
        imagePosition = .imageOnly
        imageScaling = .scaleNone
        isBordered = false
        toolTip = tip
        setAccessibilityLabel(tip)
        self.target = target
        self.action = action
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: side).isActive = true
        heightAnchor.constraint(equalToConstant: side).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Changes the glyph (e.g. a toggle between two modes).
    public func setSymbol(_ symbol: String) { image = Self.glyph(symbol, label: toolTip); needsDisplay = true }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for a in trackingAreas where a.owner === self { removeTrackingArea(a) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    public override func mouseEntered(with event: NSEvent) { hovering = true }
    public override func mouseExited(with event: NSEvent) { hovering = false }
    public override func viewDidHide() { super.viewDidHide(); hovering = false }
    public override var isEnabled: Bool { didSet { needsDisplay = true } }

    public override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        if (hovering && isEnabled) || isHighlighted || state == .on {
            t.hoverWash.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: UI.Radius.medium, yRadius: UI.Radius.medium).fill()
        }
        let base = tint?(t) ?? t.secondaryText
        contentTintColor = !isEnabled ? base.withAlphaComponent(0.45) : ((hovering || state == .on) ? t.text : base)
        super.draw(dirtyRect)
    }
}

// MARK: - Labels

/// A Folio section title ("Changes", "Connections"): Fraunces 17 in ink.
@MainActor public func folioSectionLabel(_ text: String, size: CGFloat = 17) -> NSTextField {
    let l = NSTextField(labelWithString: text)
    l.font = UI.Font.heading(size)
    l.textColor = UI.dynamic { $0.text }
    l.lineBreakMode = .byTruncatingTail
    l.translatesAutoresizingMaskIntoConstraints = false
    return l
}

/// A 1 pt hairline view (horizontal unless `vertical`).
public final class FolioHairline: NSView {
    public init(vertical: Bool = false) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        (vertical ? widthAnchor : heightAnchor).constraint(equalToConstant: 1).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
    public override func draw(_ dirtyRect: NSRect) { ChromeTheme.current(for: self).hairline.setFill(); bounds.fill(using: .sourceOver) }
    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}
