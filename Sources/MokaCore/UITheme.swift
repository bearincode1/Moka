import AppKit

// MARK: - Design tokens

/// The one small token set every surface draws from: type scale, spacing, control heights, radii, icon sizes and
/// semantic status colours. Prefer these over literals so chrome stays consistent.
public enum UI {
    /// Type scale: caption 11 / body 12 / base 13 / title 15.
    public enum Font {
        public static let caption: CGFloat = 11, body: CGFloat = 12, base: CGFloat = 13, title: CGFloat = 15
        public static func caption(_ w: NSFont.Weight = .regular) -> NSFont { make(family: UITokens.current.uiFamily, size: caption, weight: w) }
        public static func body(_ w: NSFont.Weight = .regular) -> NSFont { make(family: UITokens.current.uiFamily, size: body, weight: w) }
        public static func base(_ w: NSFont.Weight = .regular) -> NSFont { make(family: UITokens.current.uiFamily, size: base, weight: w) }
        public static func title(_ w: NSFont.Weight = .semibold) -> NSFont { make(family: UITokens.current.uiFamily, size: title, weight: w) }
        public static func mono(_ size: CGFloat = body, _ w: NSFont.Weight = .regular) -> NSFont {
            make(family: UITokens.current.monoFamily, size: size, weight: w, monospacedFallback: true)
        }
        /// Interface font at any size: the theme's UI family, else the system font.
        public static func ui(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
            make(family: UITokens.current.uiFamily, size: size, weight: weight)
        }
        /// Monospaced chrome font (hashes, paths, counts) at any size; never the code editor's font.
        public static func monoUI(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
            make(family: UITokens.current.monoFamily, size: size, weight: weight, monospacedFallback: true)
        }
        /// Heading font: the theme's heading family (semibold; the app typeface in its bold face), else system semibold.
        public static func heading(_ size: CGFloat = 18) -> NSFont {
            headingFont(family: UITokens.current.headingFamily, size: size)
        }

        static func headingFont(family: String?, size: CGFloat) -> NSFont {
            guard let family else { return .systemFont(ofSize: scaled(size), weight: .semibold) }
            // A display face (Fraunces) carries a heading at a book weight; a text face needs its semibold or bold.
            let font = make(family: family, size: size, weight: family == UITokens.headingFamily ? .regular : .semibold)
            return family == UITokens.headingFamily && font.familyName == family ? folioCut(font) : font
        }

        /// Folio II heading cut of Fraunces: weight 520 on the variable `wght` axis, the default SOFT and WONK, and the
        /// optical size following the point size, so 38 pt run titles and 17 pt section titles both read as designed.
        static func folioCut(_ font: NSFont, weight: CGFloat = 520) -> NSFont {
            let wght = 0x77676874, opsz = 0x6F70737A   // 'wght', 'opsz'
            let descriptor = font.fontDescriptor.addingAttributes([
                NSFontDescriptor.AttributeName(kCTFontVariationAttribute as String): [wght: weight, opsz: min(max(font.pointSize, 9), 144)],
            ])
            return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
        }

        /// The Folio II numeral and display face (Fraunces) at `size` and an explicit `weight` on its variable axis.
        public static func display(_ size: CGFloat, weight: CGFloat = 520) -> NSFont {
            let font = make(family: UITokens.headingFamily, size: size, weight: .regular)
            return font.familyName == UITokens.headingFamily ? folioCut(font, weight: weight) : headingFont(family: nil, size: size)
        }

        /// `size` times the interface scale from Settings (1 until the app applies it).
        public static func scaled(_ size: CGFloat) -> CGFloat {
            guard let scale = UITokens.interface?.scale, scale != 1 else { return size }
            return (size * scale * 2).rounded() / 2
        }

        /// A font of `family` at `size` (times the interface scale) and `weight`; the system font (monospaced when
        /// asked) when the family is nil, not installed, or resolves to a different family.
        static func make(family: String?, size: CGFloat, weight: NSFont.Weight, monospacedFallback: Bool = false) -> NSFont {
            let size = scaled(size)
            let fallback: NSFont = monospacedFallback ? .monospacedSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
            guard let family else { return fallback }
            if family == UITokens.appFamily {
                // The bundled family has two upright faces. Ask for them by name, so "medium" stays Regular and
                // "semibold" is Bold whatever the font matcher would have picked in between.
                let face = weight.rawValue >= NSFont.Weight.semibold.rawValue ? "JetBrainsMono-Bold" : "JetBrainsMono-Regular"
                return NSFont(name: face, size: size) ?? fallback
            }
            let descriptor = NSFontDescriptor(fontAttributes: [.family: family, .traits: [NSFontDescriptor.TraitKey.weight: weight]])
            guard let font = NSFont(descriptor: descriptor, size: size), font.familyName == family else { return fallback }
            return font
        }
    }
    /// Spacing scale 4 / 8 / 12 / 16 / 24.
    public enum Space { public static let xs: CGFloat = 4, s: CGFloat = 8, m: CGFloat = 12, l: CGFloat = 16, xl: CGFloat = 24 }
    /// Control heights: 24 small (toolbars, strips), 28 regular (dialogs, inputs); rows are 24, section headers 32.
    /// Above the default interface size they grow with it, so larger text still fits.
    public enum Control {
        public static var small: CGFloat { grown(24) }
        public static var regular: CGFloat { grown(28) }
        public static var row: CGFloat { grown(24) }
        public static var header: CGFloat { grown(32) }
        private static func grown(_ height: CGFloat) -> CGFloat { max(height, Font.scaled(height).rounded()) }
    }
    /// Corner radii from the active theme: 4 small (rows, pills), 6 medium (buttons, inputs), 10 large (cards, composer);
    /// the Roast themes use 6 / 10 / 16.
    public enum Radius {
        public static var small: CGFloat { UITokens.current.radiusSmall }
        public static var medium: CGFloat { UITokens.current.radiusMedium }
        public static var large: CGFloat { UITokens.current.radiusLarge }
    }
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

    // Stripe text colours, surface colours and the optional enamel set. Missing keys fall back (see `init`).
    public let meadow: NSColor, marigold: NSColor, tangerine: NSColor, poppy: NSColor, plum: NSColor, lagoon: NSColor
    public let rim: NSColor          // 1px hairline on islands
    public let fill: NSColor         // faint filled-control background
    /// Tertiary text, quieter than `secondaryText`. Allowed only for non-essential decoration (times, counts, hints a
    /// reader can miss). Over the sidebar's raw backdrop it measures about 3:1, so essential text (titles, labels,
    /// statuses, section headings) must use `text` or `secondaryText`.
    public let mutedText: NSColor
    /// Background of the agent composer. Roast themes set it; every other theme falls back to `editor`.
    public let composer: NSColor
    /// Folio II roles. `document`: a raised page inside the work area (an approval document, a card). `action`: the
    /// primary button's fill; `actionText` its label and glyph (dark text on the light action of dark themes).
    /// `wash`: a soft highlight behind waiting or attention states. Partial themes derive them (see `init`).
    public let document: NSColor
    public let action: NSColor
    public let actionText: NSColor
    public let wash: NSColor
    private let enamels: [Stripe: NSColor]?

    /// Selected-row fill: the accent at 10 % (light) or 14 % (dark), per the Folio II spec.
    public var selectionWash: NSColor { accent.withAlphaComponent(isDark ? 0.14 : 0.10) }
    /// Hairline: text at 12 % (light) or 15 % (dark).
    public var hairline: NSColor { text.withAlphaComponent(isDark ? 0.15 : 0.12) }
    /// Hover fill: text at 4 %.
    public var hoverWash: NSColor { text.withAlphaComponent(0.04) }

    /// The surface every boxed input shares (text fields, text areas, pop-up fields): a quiet fill that stands off
    /// the sheet, inside a hairline rim. The accent replaces the rim while the input has the keyboard focus.
    public var inputFill: NSColor { isDark ? fill : editor }
    public var inputRim: NSColor { isDark ? rim : border }

    /// The six accent stripes of the Roast palette.
    public enum Stripe: String, CaseIterable { case meadow, marigold, tangerine, poppy, plum, lagoon }

    /// Enamel (solid fill) colour of a stripe: the dedicated value on Roast themes, the stripe's text colour otherwise.
    public func enamel(_ stripe: Stripe) -> NSColor {
        if let e = enamels?[stripe] { return e }
        switch stripe {
        case .meadow: return meadow
        case .marigold: return marigold
        case .tangerine: return tangerine
        case .poppy: return poppy
        case .plum: return plum
        case .lagoon: return lagoon
        }
    }

    /// Optional stripe/surface parameters default to nil and then fall back: meadow/marigold/poppy/lagoon take the
    /// static status colours (not the dynamic `UI.Status` ones, which resolve through the registry), plum the accent,
    /// tangerine is warning blended 40% toward danger, rim the border, fill the hover colour, mutedText the secondary
    /// text blended 25% toward the panel.
    init(isDark: Bool, panel: NSColor, editor: NSColor, border: NSColor, hover: NSColor, selected: NSColor,
         treeSelection: NSColor, accent: NSColor, text: NSColor, secondaryText: NSColor,
         meadow: NSColor? = nil, marigold: NSColor? = nil, tangerine: NSColor? = nil, poppy: NSColor? = nil,
         plum: NSColor? = nil, lagoon: NSColor? = nil, rim: NSColor? = nil, fill: NSColor? = nil,
         mutedText: NSColor? = nil, composer: NSColor? = nil, document: NSColor? = nil, action: NSColor? = nil,
         actionText: NSColor? = nil, wash: NSColor? = nil, enamels: [Stripe: NSColor]? = nil) {
        self.isDark = isDark; self.panel = panel; self.editor = editor; self.border = border; self.hover = hover
        self.selected = selected; self.treeSelection = treeSelection; self.accent = accent; self.text = text
        self.secondaryText = secondaryText
        let success = ChromeTheme.hex(isDark ? 0x5FB865 : 0x067D17), danger = ChromeTheme.hex(isDark ? 0xF75464 : 0xC7222D)
        let warning = ChromeTheme.hex(isDark ? 0xE5A04C : 0xB5651D), info = ChromeTheme.hex(isDark ? 0x548AF7 : 0x2B5FD9)
        self.meadow = meadow ?? success
        self.marigold = marigold ?? warning
        self.tangerine = tangerine ?? (warning.blended(withFraction: 0.4, of: danger) ?? warning)
        self.poppy = poppy ?? danger
        self.plum = plum ?? accent
        self.lagoon = lagoon ?? info
        self.rim = rim ?? border
        self.fill = fill ?? hover
        self.mutedText = mutedText ?? (secondaryText.blended(withFraction: 0.25, of: panel) ?? secondaryText)
        self.composer = composer ?? editor
        self.document = document ?? editor
        let action = action ?? accent
        self.action = action
        let white = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), ink = ChromeTheme.hex(0x251715)
        self.actionText = actionText ?? (ChromeTheme.contrast(white, action) >= ChromeTheme.contrast(ink, action) ? white : ink)
        self.wash = wash ?? (isDark ? ChromeTheme.hex(0xE89B40).withAlphaComponent(0.14) : ChromeTheme.hex(0xFFF1D9))
        self.enamels = enamels
    }

    /// Builds the chrome colours from a theme; missing or unparsable keys fall back to the matching built-in values.
    init(theme: Theme) {
        let fallback = theme.isDark ? ChromeTheme.dark : ChromeTheme.light
        func c(_ key: String, _ fb: NSColor) -> NSColor { theme.chrome[key].flatMap(ThemeColor.parse) ?? fb }
        func o(_ key: String) -> NSColor? { theme.chrome[key].flatMap(ThemeColor.parse) }
        let enamels: [Stripe: NSColor]? = nil   // Folio II: stripes are the palette's own colours, no separate enamel set
        // Surfaces the optional keys may be derived from must use the resolved values, so build the required ones first.
        let panel = c("panel", fallback.panel), border = c("border", fallback.border), hover = c("hover", fallback.hover)
        let accent = c("accent", fallback.accent), secondary = c("secondaryText", fallback.secondaryText)
        self.init(isDark: theme.isDark, panel: panel, editor: c("editor", fallback.editor),
                  border: border, hover: hover,
                  selected: c("selected", fallback.selected), treeSelection: c("treeSelection", fallback.treeSelection),
                  accent: accent, text: c("text", fallback.text), secondaryText: secondary,
                  meadow: o("meadow"), marigold: o("marigold"), tangerine: o("tangerine"), poppy: o("poppy"),
                  plum: o("plum"), lagoon: o("lagoon"), rim: o("rim"), fill: o("fill"), mutedText: o("mutedText"), composer: o("composer"),
                  document: o("document"), action: o("action"), actionText: o("actionText"), wash: o("wash"),
                  enamels: enamels)
    }

    /// Property name → hex, the form stored in a `Theme`.
    var dictionary: [String: String] {
        ["panel": ThemeColor.hex(panel), "editor": ThemeColor.hex(editor), "border": ThemeColor.hex(border),
         "hover": ThemeColor.hex(hover), "selected": ThemeColor.hex(selected), "treeSelection": ThemeColor.hex(treeSelection),
         "accent": ThemeColor.hex(accent), "text": ThemeColor.hex(text), "secondaryText": ThemeColor.hex(secondaryText),
         "meadow": ThemeColor.hex(meadow), "marigold": ThemeColor.hex(marigold), "tangerine": ThemeColor.hex(tangerine),
         "poppy": ThemeColor.hex(poppy), "plum": ThemeColor.hex(plum), "lagoon": ThemeColor.hex(lagoon),
         "rim": ThemeColor.hex(rim), "fill": ThemeColor.hex(fill), "mutedText": ThemeColor.hex(mutedText),
         "composer": ThemeColor.hex(composer), "document": ThemeColor.hex(document), "action": ThemeColor.hex(action),
         "actionText": ThemeColor.hex(actionText), "wash": ThemeColor.hex(wash)]
    }

    /// WCAG relative luminance of a colour.
    static func luminance(_ c: NSColor) -> CGFloat {
        let s = c.usingColorSpace(.sRGB) ?? c
        func lin(_ v: CGFloat) -> CGFloat { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(s.redComponent) + 0.7152 * lin(s.greenComponent) + 0.0722 * lin(s.blueComponent)
    }
    public static func contrast(_ a: NSColor, _ b: NSColor) -> CGFloat {
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }
    /// A copy whose secondary text reaches at least 4.5:1 against both the panel and the editor background (small
    /// 11-12pt captions), by blending toward the primary text colour. Themes that already pass are unchanged.
    public func withReadableSecondary(minimum: CGFloat = 4.5) -> ChromeTheme {
        var c = secondaryText
        var n = 0
        while min(ChromeTheme.contrast(c, panel), ChromeTheme.contrast(c, editor)) < minimum, n < 20 {
            c = c.blended(withFraction: 0.08, of: text) ?? c; n += 1
        }
        if n == 0 { return self }
        return ChromeTheme(isDark: isDark, panel: panel, editor: editor, border: border, hover: hover, selected: selected,
                           treeSelection: treeSelection, accent: accent, text: text, secondaryText: c,
                           meadow: meadow, marigold: marigold, tangerine: tangerine, poppy: poppy, plum: plum,
                           lagoon: lagoon, rim: rim, fill: fill, mutedText: mutedText, composer: composer,
                           document: document, action: action, actionText: actionText, wash: wash, enamels: enamels)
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
    /// Rounded corners (islands); 0 draws the plain opaque rectangle.
    public var cornerRadius: CGFloat = 0 {
        didSet {
            guard cornerRadius != oldValue else { return }
            if cornerRadius > 0 { wantsLayer = true }
            layer?.cornerRadius = cornerRadius
            layer?.cornerCurve = .continuous
            layer?.masksToBounds = cornerRadius > 0
            needsDisplay = true
        }
    }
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
    /// Opacity of the fill (vibrancy); below 1 the view is non-opaque so what is behind it shows through.
    public var fillAlpha: CGFloat = 1 { didSet { if fillAlpha != oldValue { needsDisplay = true } } }
    /// Navigation containers share the window backdrop with their nested list and toolbar views.
    public var usesWindowBackdrop = false
    private var inheritsWindowBackdrop: Bool {
        var ancestor: NSView? = self
        while let view = ancestor {
            if (view as? ThemedView)?.usesWindowBackdrop == true { return true }
            ancestor = view.superview
        }
        return false
    }
    open override var isOpaque: Bool {
        cornerRadius == 0 && fillAlpha >= 1 && !inheritsWindowBackdrop && fill(ChromeTheme.current(for: self)).alphaComponent >= 1
    }
    open override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let f = fill(t)
        if !inheritsWindowBackdrop || f != t.panel {
            f.withAlphaComponent(f.alphaComponent * fillAlpha).setFill()
            bounds.fill(using: fillAlpha < 1 ? .copy : .sourceOver)
        }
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
    public override var dividerThickness: CGFloat { islandGap ?? 1 }
    /// Islands: the divider becomes an empty gap of this width (nil = today's 1px line).
    public var islandGap: CGFloat? {
        didSet {
            guard islandGap != oldValue else { return }
            // With arranged subviews NSSplitView bakes the divider thickness into its own constraints; changing the
            // style makes it rebuild them with the new thickness.
            let style = dividerStyle
            dividerStyle = style == .thin ? .thick : .thin
            dividerStyle = style
            adjustSubviews()
            needsDisplay = true
        }
    }
    public override func drawDivider(in rect: NSRect) { if islandGap == nil { super.drawDivider(in: rect) } }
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
        // Every list in an active window uses the same selection colour; grey only when the window is inactive.
        let focused = window?.isKeyWindow ?? true
        (focused ? t.treeSelection : t.hoverWash.blended(withFraction: 0.5, of: t.selected) ?? t.selected).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 1), xRadius: UI.Radius.medium, yRadius: UI.Radius.medium).fill()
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
        image = FolioIcons.image(forSymbol: symbol, pointSize: UI.Icon.small)
            ?? NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?.withSymbolConfiguration(.init(pointSize: UI.Icon.small, weight: .regular))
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
        if hovering && isEnabled { t.hoverWash.setFill(); NSBezierPath(roundedRect: bounds, xRadius: UI.Radius.medium, yRadius: UI.Radius.medium).fill() }
        contentTintColor = isEnabled ? (hovering ? t.text : t.secondaryText) : t.mutedText
        super.draw(dirtyRect)
    }
}

/// Primary (filled accent) / secondary (outlined) buttons like New UI dialogs and the commit panel.
open class FlatButton: NSButton {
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
        font = UI.Font.ui(size.fontSize, style == .primary ? .semibold : .regular)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: size.height).isActive = true
    }
    public required init?(coder: NSCoder) { fatalError() }

    public override var intrinsicContentSize: NSSize {
        let w = (title as NSString).size(withAttributes: [.font: font ?? UI.Font.ui(size.fontSize)]).width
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
            // Folio II: the theme's action colour and its label colour.
            let action = t.action
            (isEnabled ? (hovering ? action.blended(withFraction: 0.08, of: t.text) ?? action : action) : action.withAlphaComponent(0.45)).setFill()
            path.fill()
            fg = isEnabled ? t.actionText : t.actionText.withAlphaComponent(0.7)
        case .secondary:
            (hovering ? t.document.blended(withFraction: 0.04, of: t.text) ?? t.document : t.document).setFill()
            path.fill()
            t.hairline.setStroke(); path.lineWidth = 1; path.stroke()
            fg = isEnabled ? t.text : t.secondaryText
        }
        let attrs: [NSAttributedString.Key: Any] = [.font: font ?? UI.Font.ui(size.fontSize), .foregroundColor: fg]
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
    /// Colour of a file's VCS status ("M", "A", "D", "?", "C", "R") from the theme's palette, so change lists match
    /// the theme instead of fixed IntelliJ colours: added meadow, modified lagoon, unversioned poppy, conflict
    /// tangerine, deleted secondary text.
    public static func statusColor(_ code: String, in t: ChromeTheme) -> NSColor {
        switch code {
        case "M", "R": return t.lagoon
        case "A": return t.meadow
        case "D": return t.secondaryText
        case "?": return t.poppy
        case "C": return t.tangerine
        default: return t.text
        }
    }

    /// Dynamic version of `statusColor` for views that must follow appearance and theme without refreshing.
    public static func dynamicStatusColor(_ code: String) -> NSColor {
        NSColor(name: nil) { ap in
            statusColor(code, in: ThemeRegistry.shared.resolvedChrome(dark: ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua))
        }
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

// MARK: - Flat menu button and toggle

/// Pop-up button without the system bezel: themed text, hover highlight and a chevron. API-compatible with
/// `NSPopUpButton` (items, selection, target/action) so it replaces it everywhere in the chrome.
open class FlatPopUpButton: NSPopUpButton {
    public enum Size { case small, regular }
    public var size: Size = .small { didSet { sizeChanged() } }
    /// Drawn as an input box (the theme's input fill and rim, an up-down chevron) instead of bare text: for forms,
    /// where the pop-up sits among text fields.
    public var boxed = false { didSet { sizeChanged() } }
    /// The height of the boxed form.
    public var boxedHeight: CGFloat = 30 { didSet { sizeChanged() } }
    private var heightConstraint: NSLayoutConstraint?
    private func sizeChanged() { heightConstraint?.constant = height; invalidateIntrinsicContentSize(); needsDisplay = true }
    /// Cap on the title width; longer titles truncate.
    public var maxTitleWidth: CGFloat = 220
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    public override init(frame: NSRect, pullsDown: Bool) {
        super.init(frame: frame, pullsDown: pullsDown)
        setup()
    }
    public convenience init(pullsDown: Bool = false) { self.init(frame: .zero, pullsDown: pullsDown) }
    public required init?(coder: NSCoder) { super.init(coder: coder); setup() }
    private func setup() {
        isBordered = false
        font = UI.Font.body()
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        heightConstraint = heightAnchor.constraint(equalToConstant: height)
        heightConstraint?.isActive = true
    }
    private var height: CGFloat { boxed ? boxedHeight : (size == .small ? UI.Control.small : UI.Control.regular) }
    private var shownTitle: String { titleOfSelectedItem ?? title }
    private var attrs: [NSAttributedString.Key: Any] {
        let p = NSMutableParagraphStyle(); p.lineBreakMode = .byTruncatingTail
        let t = ChromeTheme.current(for: self)
        return [.font: font ?? UI.Font.body(), .foregroundColor: isEnabled ? t.text : t.secondaryText, .paragraphStyle: p]
    }
    open override var intrinsicContentSize: NSSize {
        let w = (shownTitle as NSString).size(withAttributes: [.font: font ?? UI.Font.body()]).width
        if boxed { return NSSize(width: min(ceil(w), maxTitleWidth) + 10 + 30, height: height) }
        return NSSize(width: min(ceil(w), maxTitleWidth) + UI.Space.s + UI.Space.xl, height: height)
    }
    open override var alignmentRectInsets: NSEdgeInsets { boxed ? NSEdgeInsets() : super.alignmentRectInsets }
    private func drawBoxed() {
        let t = ChromeTheme.current(for: self)
        let box = bounds.insetBy(dx: 1.5, dy: 1.5)
        let path = NSBezierPath(roundedRect: box, xRadius: 7, yRadius: 7)
        let fill = hovering && isEnabled ? (t.inputFill.blended(withFraction: 0.04, of: t.text) ?? t.inputFill) : t.inputFill
        fill.withAlphaComponent(fill.alphaComponent * (isEnabled ? 1 : 0.5)).setFill()
        path.fill()
        t.inputRim.setStroke(); path.lineWidth = 1; path.stroke()
        let f = font ?? UI.Font.body()
        let h = ceil(f.ascender - f.descender)
        (shownTitle as NSString).draw(in: NSRect(x: 10, y: (bounds.height - h) / 2, width: max(0, bounds.width - 10 - 26), height: h), withAttributes: attrs)
        let name = pullsDown ? "chevron.down" : "chevron.up.chevron.down"
        if let chev = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 9, weight: .semibold)) {
            let tinted = NSImage(size: chev.size, flipped: false) { r in chev.draw(in: r); t.secondaryText.setFill(); r.fill(using: .sourceIn); return true }
            tinted.draw(in: NSRect(x: bounds.width - 10 - chev.size.width, y: (bounds.height - chev.size.height) / 2, width: chev.size.width, height: chev.size.height))
        }
    }
    open override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(tracking!)
    }
    open override func mouseEntered(with event: NSEvent) { hovering = true }
    open override func mouseExited(with event: NSEvent) { hovering = false }
    open override func draw(_ dirtyRect: NSRect) {
        if boxed { drawBoxed(); return }
        let t = ChromeTheme.current(for: self)
        if hovering && isEnabled { t.hover.setFill(); NSBezierPath(roundedRect: bounds, xRadius: UI.Radius.medium, yRadius: UI.Radius.medium).fill() }
        let h = (font ?? UI.Font.body()).boundingRectForFont.height
        (shownTitle as NSString).draw(in: NSRect(x: UI.Space.s, y: (bounds.height - h) / 2, width: max(0, bounds.width - UI.Space.s - UI.Space.xl + UI.Space.xs), height: h), withAttributes: attrs)
        if let chev = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 8, weight: .semibold)) {
            let tinted = NSImage(size: chev.size, flipped: false) { r in chev.draw(in: r); t.secondaryText.setFill(); r.fill(using: .sourceIn); return true }
            tinted.draw(in: NSRect(x: bounds.width - UI.Space.l - 2, y: (bounds.height - 8) / 2, width: 10, height: 8))
        }
    }
    open override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

/// Flat checkbox / toggle: rounded box that fills with the accent colour when on, themed label.
open class FlatToggleButton: NSButton {
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?
    public let isRadio: Bool
    public init(title: String, radio: Bool = false, target: AnyObject?, action: Selector?) {
        isRadio = radio
        super.init(frame: .zero)
        setButtonType(radio ? .radio : .toggle)
        isBordered = false
        self.title = title
        self.target = target; self.action = action
        font = UI.Font.body()
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: UI.Control.small).isActive = true
    }
    public required init?(coder: NSCoder) { fatalError() }
    open override var intrinsicContentSize: NSSize {
        let w = (title as NSString).size(withAttributes: [.font: font ?? UI.Font.body()]).width
        return NSSize(width: ceil(w) + UI.Icon.small + UI.Space.m + UI.Space.xs, height: UI.Control.small)
    }
    open override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(tracking!)
    }
    open override func mouseEntered(with event: NSEvent) { hovering = true }
    open override func mouseExited(with event: NSEvent) { hovering = false }
    /// The three points of the tick: left arm, the low corner, the high end. Buttons are flipped (y grows downwards), so
    /// "low" is a larger y there; drawing it with unflipped maths turned the tick upside down.
    /// A checkbox stays a rounded square: a theme's larger small radius would round it into a circle (a radio's shape).
    static var checkboxRadius: CGFloat { min(UI.Radius.small, 4) }
    static func tickPoints(in box: NSRect, flipped: Bool) -> [NSPoint] {
        let down: CGFloat = flipped ? 1 : -1
        return [NSPoint(x: box.minX + 3.5, y: box.midY),
                NSPoint(x: box.minX + 6, y: box.midY + 2.5 * down),
                NSPoint(x: box.maxX - 3.5, y: box.midY - 3 * down)]
    }
    open override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let on = state == .on
        let box = NSRect(x: UI.Space.xs, y: (bounds.height - UI.Icon.small) / 2, width: UI.Icon.small, height: UI.Icon.small)
        let path = isRadio ? NSBezierPath(ovalIn: box.insetBy(dx: 0.5, dy: 0.5)) : NSBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), xRadius: Self.checkboxRadius, yRadius: Self.checkboxRadius)
        if on && isRadio {
            t.accent.setFill(); path.fill()
            NSColor.white.setFill(); NSBezierPath(ovalIn: box.insetBy(dx: 4.5, dy: 4.5)).fill()
        } else if on { t.accent.setFill(); path.fill() } else { (hovering ? t.hover : NSColor.clear).setFill(); path.fill(); t.secondaryText.setStroke(); path.lineWidth = 1; path.stroke() }
        if on && !isRadio {
            let c = NSBezierPath()
            let p = Self.tickPoints(in: box, flipped: isFlipped)
            c.move(to: p[0]); c.line(to: p[1]); c.line(to: p[2])
            NSColor.white.setStroke(); c.lineWidth = 1.6; c.lineCapStyle = .round; c.lineJoinStyle = .round; c.stroke()
        }
        let h = (font ?? UI.Font.body()).boundingRectForFont.height
        (title as NSString).draw(at: NSPoint(x: box.maxX + UI.Space.s - 2, y: (bounds.height - h) / 2), withAttributes: [.font: font ?? UI.Font.body(), .foregroundColor: isEnabled ? t.text : t.secondaryText])
    }
}

/// Borderless text/icon button with the shared hover highlight (status-bar widgets, toolbar widgets, composer chips).
open class FlatChipButton: NSButton {
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?
    public override init(frame: NSRect) { super.init(frame: frame); setup() }
    public convenience init(title: String = "", target: AnyObject? = nil, action: Selector? = nil) {
        self.init(frame: .zero)
        self.title = title; self.target = target; self.action = action
    }
    public required init?(coder: NSCoder) { super.init(coder: coder); setup() }
    private func setup() { isBordered = false; font = UI.Font.body() }
    open override var title: String { didSet { invalidateIntrinsicContentSize() } }
    open override var attributedTitle: NSAttributedString { didSet { invalidateIntrinsicContentSize() } }
    open override var image: NSImage? { didSet { invalidateIntrinsicContentSize() } }
    open override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(tracking!)
    }
    open override func mouseEntered(with event: NSEvent) { hovering = true }
    open override func mouseExited(with event: NSEvent) { hovering = false }
    open override func draw(_ dirtyRect: NSRect) {
        if hovering && isEnabled {
            ChromeTheme.current(for: self).hover.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: UI.Radius.medium, yRadius: UI.Radius.medium).fill()
        }
        super.draw(dirtyRect)
    }
}

/// Scroll view for multi-line inputs: editor fill, 1px theme border and rounded corners (matches `FlatTextBox`).
open class FlatScrollView: NSScrollView {
    public override init(frame: NSRect) {
        super.init(frame: frame)
        borderType = .noBorder
        drawsBackground = false
        wantsLayer = true
        layer?.cornerRadius = UI.Radius.medium
        layer?.borderWidth = 1
        layer?.masksToBounds = true
        refresh()
    }
    public required init?(coder: NSCoder) { fatalError() }
    private func refresh() {
        let t = ChromeTheme.current(for: self)
        layer?.backgroundColor = t.inputFill.cgColor
        layer?.borderColor = t.inputRim.cgColor
    }
    open override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }
    open override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); refresh() }
}
