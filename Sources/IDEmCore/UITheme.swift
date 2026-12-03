import AppKit

// MARK: - Design tokens

/// The one small token set every surface draws from: type scale, spacing, control heights, radii, icon sizes and
/// semantic status colours. Prefer these over literals so chrome stays consistent.
public enum UI {
    /// Type scale: caption 11 / body 12 / base 13 / title 15.
    public enum Font {
        public static let caption: CGFloat = 11, body: CGFloat = 12, base: CGFloat = 13, title: CGFloat = 15
        public static func caption(_ w: NSFont.Weight = .regular) -> NSFont { .systemFont(ofSize: caption, weight: w) }
        public static func body(_ w: NSFont.Weight = .regular) -> NSFont { .systemFont(ofSize: body, weight: w) }
        public static func base(_ w: NSFont.Weight = .regular) -> NSFont { .systemFont(ofSize: base, weight: w) }
        public static func title(_ w: NSFont.Weight = .semibold) -> NSFont { .systemFont(ofSize: title, weight: w) }
        public static func mono(_ size: CGFloat = body, _ w: NSFont.Weight = .regular) -> NSFont { .monospacedSystemFont(ofSize: size, weight: w) }
    }
    /// Spacing scale 4 / 8 / 12 / 16 / 24.
    public enum Space { public static let xs: CGFloat = 4, s: CGFloat = 8, m: CGFloat = 12, l: CGFloat = 16, xl: CGFloat = 24 }
    /// Control heights: 24 small (toolbars, strips), 28 regular (dialogs, inputs); rows are 24, section headers 32.
    public enum Control { public static let small: CGFloat = 24, regular: CGFloat = 28, row: CGFloat = 24, header: CGFloat = 32 }
    /// Corner radii: 4 small (rows, pills), 6 medium (buttons, inputs), 10 large (cards, composer).
    public enum Radius { public static let small: CGFloat = 4, medium: CGFloat = 6, large: CGFloat = 10 }
    /// SF Symbol point sizes: 14 in toolbars/rows, 16 in headers and empty states.
    public enum Icon { public static let small: CGFloat = 14, regular: CGFloat = 16 }

    /// A colour that follows light/dark appearance and the active theme.
    public static func dynamic(_ pick: @escaping (ChromeTheme) -> NSColor) -> NSColor {
        NSColor(name: nil) { ap in pick(ThemeRegistry.shared.resolvedChrome(dark: ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)) }
    }
    /// Semantic status colours (success / danger / warning / info / neutral), tuned for both appearances.
    public enum Status {
        public static let success = dynamic { $0.isDark ? ChromeTheme.hex(0x5FB865) : ChromeTheme.hex(0x067D17) }
        public static let danger = dynamic { $0.isDark ? ChromeTheme.hex(0xF75464) : ChromeTheme.hex(0xC7222D) }
        public static let warning = dynamic { $0.isDark ? ChromeTheme.hex(0xE5A04C) : ChromeTheme.hex(0xB5651D) }
        public static let info = dynamic { $0.isDark ? ChromeTheme.hex(0x548AF7) : ChromeTheme.hex(0x2B5FD9) }
        public static let neutral = dynamic { $0.secondaryText }
    }
}

// MARK: - Chrome theme (PhpStorm New UI colours)

/// Colours for the IDE chrome (panels, stripes, borders), matching PhpStorm's New UI "Dark" and "Light" themes.
public struct ChromeTheme {
    public let isDark: Bool
    public let panel: NSColor        // tool windows, stripes, toolbar, status bar
    public let editor: NSColor       // editor + tab strip
    public let border: NSColor       // 1px separators
    public let hover: NSColor
    public let selected: NSColor     // selected stripe button / tab hover
    public let treeSelection: NSColor
    public let accent: NSColor
    public let text: NSColor
    public let secondaryText: NSColor

    init(isDark: Bool, panel: NSColor, editor: NSColor, border: NSColor, hover: NSColor, selected: NSColor,
         treeSelection: NSColor, accent: NSColor, text: NSColor, secondaryText: NSColor) {
        self.isDark = isDark; self.panel = panel; self.editor = editor; self.border = border; self.hover = hover
        self.selected = selected; self.treeSelection = treeSelection; self.accent = accent; self.text = text
        self.secondaryText = secondaryText
    }

    /// Builds the chrome colours from a theme; missing or unparsable keys fall back to the matching built-in values.
    init(theme: Theme) {
        let fallback = theme.isDark ? ChromeTheme.dark : ChromeTheme.light
        func c(_ key: String, _ fb: NSColor) -> NSColor { theme.chrome[key].flatMap(ThemeColor.parse) ?? fb }
        self.init(isDark: theme.isDark, panel: c("panel", fallback.panel), editor: c("editor", fallback.editor),
                  border: c("border", fallback.border), hover: c("hover", fallback.hover),
                  selected: c("selected", fallback.selected), treeSelection: c("treeSelection", fallback.treeSelection),
                  accent: c("accent", fallback.accent), text: c("text", fallback.text),
                  secondaryText: c("secondaryText", fallback.secondaryText))
    }

    /// Property name → hex, the form stored in a `Theme`.
    var dictionary: [String: String] {
        ["panel": ThemeColor.hex(panel), "editor": ThemeColor.hex(editor), "border": ThemeColor.hex(border),
         "hover": ThemeColor.hex(hover), "selected": ThemeColor.hex(selected), "treeSelection": ThemeColor.hex(treeSelection),
         "accent": ThemeColor.hex(accent), "text": ThemeColor.hex(text), "secondaryText": ThemeColor.hex(secondaryText)]
    }

    public static func hex(_ v: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
    }

    public static let dark = ChromeTheme(isDark: true, panel: hex(0x2B2D30), editor: hex(0x1E1F22), border: hex(0x1E1F22), hover: hex(0x393B40),
                                  selected: hex(0x43454A), treeSelection: hex(0x2E436E), accent: hex(0x3574F0),
                                  text: hex(0xDFE1E5), secondaryText: hex(0x868A91))
    public static let light = ChromeTheme(isDark: false, panel: hex(0xF7F8FA), editor: hex(0xFFFFFF), border: hex(0xEBECF0), hover: hex(0xEBECF0),
                                   selected: hex(0xDFE1E5), treeSelection: hex(0xD5E1FF), accent: hex(0x3574F0),
                                   text: hex(0x000000), secondaryText: hex(0x6C707E))

    public static func current(for view: NSView? = nil) -> ChromeTheme {
        let app = view?.effectiveAppearance ?? NSApp.effectiveAppearance
        return ThemeRegistry.shared.resolvedChrome(dark: app.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
    }

    /// Applies the user's theme choice (system / light / dark) to the whole app.
    @MainActor public static func applyAppearanceSetting(_ setting: String) {
        switch setting {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: NSApp.appearance = nil
        }
    }
}

/// A plain view filled with a theme colour that follows light/dark changes.
open class ThemedView: NSView {
    public var fill: (ChromeTheme) -> NSColor = { $0.panel } { didSet { needsDisplay = true } }
    public var bottomBorder = false, topBorder = false, rightBorder = false, leftBorder = false
    public override init(frame frameRect: NSRect) { super.init(frame: frameRect) }
    public convenience init() { self.init(frame: .zero) }
    public required init?(coder: NSCoder) { super.init(coder: coder) }
    private var themeObserver: NSObjectProtocol?
    open override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Observe only while on screen so views that are never shown do not pile up observers.
        if window != nil, themeObserver == nil {
            themeObserver = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.needsDisplay = true }
            }
        } else if window == nil, let o = themeObserver {
            NotificationCenter.default.removeObserver(o); themeObserver = nil
        }
    }
    deinit { if let o = themeObserver { NotificationCenter.default.removeObserver(o) } }
    open override var isOpaque: Bool { true }
    open override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        fill(t).setFill(); bounds.fill()
        t.border.setFill()
        if bottomBorder { NSRect(x: 0, y: isFlipped ? bounds.maxY - 1 : 0, width: bounds.width, height: 1).fill() }
        if topBorder { NSRect(x: 0, y: isFlipped ? 0 : bounds.maxY - 1, width: bounds.width, height: 1).fill() }
        if rightBorder { NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height).fill() }
        if leftBorder { NSRect(x: 0, y: 0, width: 1, height: bounds.height).fill() }
    }
    open override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

/// Split view with New UI 1px dividers.
public final class ThemedSplitView: NSSplitView {
    public override var dividerColor: NSColor { ChromeTheme.current(for: self).border }
    public override var dividerThickness: CGFloat { 1 }
    private var themeObserver: NSObjectProtocol?
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, themeObserver == nil {
            themeObserver = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.needsDisplay = true }
            }
        } else if window == nil, let o = themeObserver {
            NotificationCenter.default.removeObserver(o); themeObserver = nil
        }
    }
    deinit { if let o = themeObserver { NotificationCenter.default.removeObserver(o) } }
    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}


/// Row view with New UI selection colours (instead of the system accent highlight).
public final class FlatRowView: NSTableRowView {
    public override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let t = ChromeTheme.current(for: self)
        let focused = (window?.firstResponder as? NSView)?.isDescendant(of: superview ?? self) ?? false
        (focused ? t.treeSelection : t.selected).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 1), xRadius: UI.Radius.small, yRadius: UI.Radius.small).fill()
    }
    public override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

// MARK: - Small building blocks for tool windows

/// Flat icon button used in tool window toolbars (New UI style: no bezel, hover highlight).
public final class ToolbarIconButton: NSButton {
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    public init(symbol: String, tip: String, target: AnyObject?, action: Selector?) {
        super.init(frame: NSRect(x: 0, y: 0, width: UI.Control.small, height: UI.Control.small))
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?.withSymbolConfiguration(.init(pointSize: UI.Icon.small, weight: .regular))
        imagePosition = .imageOnly
        isBordered = false
        toolTip = tip
        self.target = target
        self.action = action
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: UI.Control.small).isActive = true
        heightAnchor.constraint(equalToConstant: UI.Control.small).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    public override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(tracking!)
    }
    public override func mouseEntered(with event: NSEvent) { hovering = true }
    public override func mouseExited(with event: NSEvent) { hovering = false }
    public override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        if hovering && isEnabled { t.hover.setFill(); NSBezierPath(roundedRect: bounds, xRadius: UI.Radius.medium, yRadius: UI.Radius.medium).fill() }
        contentTintColor = isEnabled ? t.text.withAlphaComponent(0.85) : t.secondaryText.withAlphaComponent(0.5)
        super.draw(dirtyRect)
    }
}

/// Primary (filled accent) / secondary (outlined) buttons like New UI dialogs and the commit panel.
public final class FlatButton: NSButton {
    public enum Style { case primary, secondary }
    /// `.regular` is 28pt (dialogs, forms); `.small` is 24pt (toolbars and header strips).
    public enum Size { case small, regular
        var height: CGFloat { self == .small ? UI.Control.small : UI.Control.regular }
        var fontSize: CGFloat { self == .small ? UI.Font.body : UI.Font.base }
    }
    public let size: Size
    public var style: Style { didSet { needsDisplay = true } }
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    public init(title: String, style: Style, size: Size = .regular, target: AnyObject?, action: Selector?) {
        self.style = style
        self.size = size
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        self.target = target
        self.action = action
        font = .systemFont(ofSize: size.fontSize, weight: style == .primary ? .semibold : .regular)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: size.height).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    public override var intrinsicContentSize: NSSize {
        let w = (title as NSString).size(withAttributes: [.font: font ?? NSFont.systemFont(ofSize: size.fontSize)]).width
        return NSSize(width: ceil(w) + (size == .small ? UI.Space.l + UI.Space.s : UI.Space.xl + UI.Space.xs), height: size.height)
    }
    public override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(tracking!)
    }
    public override func mouseEntered(with event: NSEvent) { hovering = true }
    public override func mouseExited(with event: NSEvent) { hovering = false }
    public override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: r, xRadius: UI.Radius.medium, yRadius: UI.Radius.medium)
        let fg: NSColor
        switch style {
        case .primary:
            (isEnabled ? (hovering ? t.accent.blended(withFraction: 0.12, of: .white) ?? t.accent : t.accent) : t.selected).setFill()
            path.fill()
            fg = isEnabled ? .white : t.secondaryText
        case .secondary:
            (hovering ? t.hover : NSColor.clear).setFill()
            path.fill()
            t.selected.setStroke(); path.lineWidth = 1; path.stroke()
            fg = isEnabled ? t.text : t.secondaryText
        }
        let attrs: [NSAttributedString.Key: Any] = [.font: font ?? NSFont.systemFont(ofSize: size.fontSize), .foregroundColor: fg]
        let textSize = (title as NSString).size(withAttributes: attrs)
        (title as NSString).draw(at: NSPoint(x: (bounds.width - textSize.width) / 2, y: (bounds.height - textSize.height) / 2), withAttributes: attrs)
    }
}

/// Flat text tabs (Commit / Log / Branches, Find results…) with an accent underline, like New UI tool window tabs.
public final class FlatTabBar: ThemedView {
    public var onSelect: ((Int) -> Void)?
    public private(set) var selectedIndex = 0
    private var buttons: [NSButton] = []
    private let stack = NSStackView()

    public init(titles: [String]) {
        super.init(frame: .zero)
        bottomBorder = true
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: UI.Control.header),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UI.Space.s),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        for (i, t) in titles.enumerated() {
            let b = NSButton(title: t, target: self, action: #selector(tapped(_:)))
            b.isBordered = false
            b.tag = i
            b.font = UI.Font.base()
            b.translatesAutoresizingMaskIntoConstraints = false
            b.widthAnchor.constraint(greaterThanOrEqualToConstant: 60).isActive = true
            buttons.append(b)
            stack.addArrangedSubview(b)
        }
        select(0, notify: false)
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func tapped(_ sender: NSButton) { select(sender.tag, notify: true) }

    public func select(_ i: Int, notify: Bool = true) {
        selectedIndex = i
        let t = ChromeTheme.current(for: self)
        for (j, b) in buttons.enumerated() {
            b.contentTintColor = j == i ? t.text : t.secondaryText
            b.attributedTitle = NSAttributedString(string: b.title, attributes: [
                .font: UI.Font.base(j == i ? .semibold : .regular),
                .foregroundColor: j == i ? t.text : t.secondaryText])
        }
        needsDisplay = true
        if notify { onSelect?(i) }
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard buttons.indices.contains(selectedIndex) else { return }
        let b = buttons[selectedIndex]
        let f = convert(b.bounds, from: b)
        ChromeTheme.current(for: self).accent.setFill()
        NSRect(x: f.minX + 4, y: isFlipped ? bounds.maxY - 2 : 0, width: f.width - 8, height: 2).fill()
    }
    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); select(selectedIndex, notify: false) }
}

/// Section header text ("CHANGES  3 files") and status colours shared by tool windows.
public enum UIStyle {
    public static func statusColor(_ code: String, dark: Bool) -> NSColor {
        switch code {
        case "M", "R": return dark ? ChromeTheme.hex(0x6897BB) : ChromeTheme.hex(0x0032A0)   // modified: blue
        case "A": return dark ? ChromeTheme.hex(0x629755) : ChromeTheme.hex(0x067D17)        // added: green
        case "D": return dark ? ChromeTheme.hex(0x6C6C6C) : ChromeTheme.hex(0x6C707E)        // deleted: grey
        case "?": return dark ? ChromeTheme.hex(0xD1675A) : ChromeTheme.hex(0xC7222D)        // unversioned: red
        case "C": return ChromeTheme.hex(0xE5A04C)                                            // conflict
        default: return dark ? ChromeTheme.hex(0xDFE1E5) : .black
        }
    }

    /// Dynamic version of `statusColor` for views that must follow appearance without refreshing.
    public static func dynamicStatusColor(_ code: String) -> NSColor {
        NSColor(name: nil) { ap in statusColor(code, dark: ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua) }
    }

    /// Standard tool window table setup: 24pt rows, flat selection, no grid.
    @MainActor public static func styleTable(_ t: NSTableView) {
        t.rowHeight = UI.Control.row
        t.style = .plain
        t.backgroundColor = .clear
        t.gridStyleMask = []
        t.intercellSpacing = NSSize(width: 6, height: 0)
        t.usesAlternatingRowBackgroundColors = false
    }
}
