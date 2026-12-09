import AppKit

/// The three button kinds of the Roast themes.
public enum ButtonKind {
    /// 34x34 icon button: no fill at rest, `fill` on hover. The enamel icon under a Roast, else the tinted SF Symbol.
    case icon(ToolIcon, fallbackSymbol: String)
    /// 30-high text button. `quiet`: `fill` background and text colour; otherwise no fill and secondary text.
    case text(quiet: Bool)
    /// 30-high solid button with an optional shortcut hint drawn at 55 % after the title.
    case primary(shortcut: String?)
}

/// A button that draws itself per the Roast style when the theme in effect for its appearance is a Roast theme, and
/// otherwise looks as AppKit buttons did before (`.rounded` bezel; borderless SF Symbol for icon buttons).
@MainActor public final class RoastButton: NSButton {
    public let kind: ButtonKind
    /// An enamel image drawn before the title of a Roast text or primary button (16 pt, 8 pt gap). Ignored by the
    /// native look and by icon buttons.
    public var leadingImage: NSImage? { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    /// Title colour of a Roast text or primary button instead of the kind's own (e.g. the danger colour of a
    /// production terminal tab).
    public var titleColorOverride: NSColor? { didSet { needsDisplay = true } }
    static let leadingImageSize: CGFloat = 16
    private var leadingWidth: CGFloat { leadingImage == nil ? 0 : Self.leadingImageSize + 8 }
    private var hovering = false { didSet { if hovering != oldValue { needsDisplay = true } } }
    private var observer: NSObjectProtocol?

    public init(kind: ButtonKind, title: String, target: AnyObject?, action: Selector?) {
        self.kind = kind
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        if case .primary(let s?) = kind, !s.isEmpty { keyEquivalent = "\r" }
        observer = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshStyle() }
        }
        refreshStyle()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    // MARK: Theme resolution

    private var isDarkAppearance: Bool { effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
    private var theme: Theme { ThemeRegistry.shared.resolvedTheme(dark: isDarkAppearance) }
    private var chrome: ChromeTheme { ThemeRegistry.shared.resolvedChrome(dark: isDarkAppearance) }
    private var isRoastStyle: Bool { RoastStyle.for(theme) != nil }

    /// The enamel image when one is actually returned for the theme in effect, else nil.
    private var enamelImage: NSImage? {
        guard case .icon(let icon, _) = kind else { return nil }
        return IconCatalog.image(icon, for: theme)
    }

    /// Drawn by this class (Roast text/primary, or an icon with an enamel image) rather than by AppKit's cell.
    private var drawsItself: Bool {
        if case .icon = kind { return enamelImage != nil }
        return isRoastStyle
    }

    private func refreshStyle() {
        switch kind {
        case .icon(_, let symbol):
            isBordered = false
            imagePosition = .imageOnly
            title = ""
            if let enamelImage {
                image = enamelImage
                contentTintColor = nil
            } else {
                image = IconCatalog.image(iconValue, fallbackSymbol: symbol, for: self, pointSize: 14)
                contentTintColor = chrome.secondaryText
            }
        case .text, .primary:
            if drawsItself {
                isBordered = false
            } else {
                isBordered = true
                bezelStyle = .rounded
            }
        }
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    private var iconValue: ToolIcon { if case .icon(let i, _) = kind { return i }; return .agents }
    private var isIcon: Bool { if case .icon = kind { return true }; return false }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshStyle()
    }

    // MARK: Colours (internal for tests)

    static let primaryDarkFill = NSColor(srgbRed: 0xED / 255.0, green: 0xE5 / 255.0, blue: 0xD8 / 255.0, alpha: 1)
    static let primaryDarkText = NSColor(srgbRed: 0x1E / 255.0, green: 0x1A / 255.0, blue: 0x16 / 255.0, alpha: 1)
    static let primaryLightFill = NSColor(srgbRed: 0x2A / 255.0, green: 0x23 / 255.0, blue: 0x1D / 255.0, alpha: 1)
    static let primaryLightText = NSColor(srgbRed: 0xFB / 255.0, green: 0xF8 / 255.0, blue: 0xF2 / 255.0, alpha: 1)

    /// The resting background of a Roast button (before hover or press): the solid primary colour, the quiet text
    /// button's `fill`, or clear.
    func fillColor(for dark: Bool) -> NSColor {
        switch kind {
        case .primary: return dark ? Self.primaryDarkFill : Self.primaryLightFill
        case .text(let quiet): return quiet ? ThemeRegistry.shared.resolvedChrome(dark: dark).fill : .clear
        case .icon: return .clear
        }
    }

    func titleColor(for dark: Bool) -> NSColor {
        let c = ThemeRegistry.shared.resolvedChrome(dark: dark)
        if let titleColorOverride, !isIcon { return titleColorOverride }
        switch kind {
        case .primary: return dark ? Self.primaryDarkText : Self.primaryLightText
        case .text(let quiet): return quiet ? c.text : c.secondaryText
        case .icon: return c.secondaryText
        }
    }

    /// Alpha the whole button is drawn at.
    var drawAlpha: CGFloat { isEnabled ? 1 : 0.45 }

    private func currentFill(dark: Bool) -> NSColor {
        var c = fillColor(for: dark)
        let hoverFill = ThemeRegistry.shared.resolvedChrome(dark: dark).fill
        if case .primary = kind {
            if hovering && isEnabled && !isHighlighted { /* solid stays solid on hover */ }
        } else if (hovering && isEnabled) || isHighlighted {
            c = hoverFill
        }
        if isHighlighted, let darker = c.blended(withFraction: 0.06, of: .black) { c = darker }
        return c
    }

    // MARK: Sizing

    private var titleFont: NSFont {
        if case .primary = kind { return UI.Font.ui(13, .semibold) }
        return UI.Font.ui(13, .medium)
    }
    private var shortcutFont: NSFont { UI.Font.monoUI(11) }
    private var shortcutText: String? { if case .primary(let s?) = kind, !s.isEmpty { return s }; return nil }

    public override var intrinsicContentSize: NSSize {
        switch kind {
        case .icon: return NSSize(width: 34, height: 34)
        case .text, .primary:
            guard drawsItself else { return super.intrinsicContentSize }
            var w = (title as NSString).size(withAttributes: [.font: titleFont]).width
            if let s = shortcutText { w += 8 + (s as NSString).size(withAttributes: [.font: shortcutFont]).width }
            return NSSize(width: ceil(w + leadingWidth) + 28, height: 30)
        }
    }

    // MARK: Accessibility

    public override func accessibilityLabel() -> String? {
        if case .icon(let icon, _) = kind {
            if let tip = toolTip, !tip.isEmpty { return tip }
            return title.isEmpty ? icon.rawValue : title
        }
        return title
    }

    // MARK: Hover

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for a in trackingAreas where a.owner === self { removeTrackingArea(a) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil))
    }
    public override func mouseEntered(with event: NSEvent) { hovering = true }
    public override func mouseExited(with event: NSEvent) { hovering = false }
    /// A button hidden (or moved off screen) under the cursor never gets `mouseExited`; drop the stale hover.
    public override func viewDidHide() { super.viewDidHide(); hovering = false }
    public override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); hovering = false }

    var isHoveringForTesting: Bool { get { hovering } set { hovering = newValue } }

    public override var isEnabled: Bool { didSet { needsDisplay = true } }
    public override var isHighlighted: Bool { didSet { needsDisplay = true } }

    // MARK: Drawing

    public override func draw(_ dirtyRect: NSRect) {
        guard drawsItself else { super.draw(dirtyRect); return }
        let dark = isDarkAppearance
        let ctx = NSGraphicsContext.current?.cgContext
        let faded = drawAlpha < 1
        if faded { ctx?.setAlpha(drawAlpha); ctx?.beginTransparencyLayer(auxiliaryInfo: nil) }
        defer { if faded { ctx?.endTransparencyLayer() } }

        let radius: CGFloat
        if case .icon = kind { radius = 12 } else { radius = 10 }
        let fill = currentFill(dark: dark)
        if fill.alphaComponent > 0 {
            fill.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        }

        if case .icon = kind {
            guard let img = enamelImage else { return }
            let s = img.size
            img.draw(in: NSRect(x: bounds.midX - s.width / 2, y: bounds.midY - s.height / 2, width: s.width, height: s.height))
            return
        }

        let color = titleColor(for: dark)
        let titleAttr: [NSAttributedString.Key: Any] = [.font: titleFont, .foregroundColor: color]
        let ts = (title as NSString).size(withAttributes: titleAttr)
        var total = ts.width
        var sAttr: [NSAttributedString.Key: Any] = [:]
        var ss = NSSize.zero
        if let s = shortcutText {
            sAttr = [.font: shortcutFont, .foregroundColor: color.withAlphaComponent(0.55)]
            ss = (s as NSString).size(withAttributes: sAttr)
            total += 8 + ss.width
        }
        total += leadingWidth
        var x = (bounds.width - total) / 2
        if let img = leadingImage {
            let d = Self.leadingImageSize
            img.draw(in: NSRect(x: x, y: (bounds.height - d) / 2, width: d, height: d))
            x += leadingWidth
        }
        (title as NSString).draw(at: NSPoint(x: x, y: (bounds.height - ts.height) / 2), withAttributes: titleAttr)
        if let s = shortcutText {
            x += ts.width + 8
            (s as NSString).draw(at: NSPoint(x: x, y: (bounds.height - ss.height) / 2), withAttributes: sAttr)
        }
    }
}
