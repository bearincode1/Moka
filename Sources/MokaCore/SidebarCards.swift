import AppKit

/// The sidebar list look shared by the Agents, Review and Workflows tools.
/// Under a Roast theme a row is a card: radius 16, a quiet fill on hover, and the fill plus a 1-px rim when selected.
/// Other themes keep today's rounded pill with the accent stripe on the selected row.
public enum SidebarCard {
    public static let radius: CGFloat = 16
    public static let discDiameter: CGFloat = 28
    public static let paddingV: CGFloat = 10
    public static let paddingH: CGFloat = 12
    /// How far the card sits inside its row.
    public static let inset = NSSize(width: 2, height: 3)

    /// The card's rectangle inside a row's bounds.
    public static func cardRect(in bounds: NSRect, roast: Bool) -> NSRect {
        roast ? bounds.insetBy(dx: inset.width, dy: inset.height) : bounds
    }

    @MainActor public static func drawBackground(in bounds: NSRect, for view: NSView, selected: Bool, hovering: Bool) {
        let t = ChromeTheme.current(for: view)
        guard IconCatalog.isRoast(for: view) else {
            guard selected || hovering else { return }
            (selected ? t.selected : t.hover).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
            if selected {
                t.accent.setFill()
                NSBezierPath(roundedRect: NSRect(x: 0, y: 6, width: 3, height: bounds.height - 12), xRadius: 1.5, yRadius: 1.5).fill()
            }
            return
        }
        let card = cardRect(in: bounds, roast: true)
        if selected {
            let path = NSBezierPath(roundedRect: card.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
            t.fill.setFill(); path.fill()
            t.rim.setStroke(); path.lineWidth = 1; path.stroke()
        } else if hovering {
            t.hover.setFill()
            NSBezierPath(roundedRect: card, xRadius: radius, yRadius: radius).fill()
        }
    }
}

/// A faded-print enamel disc with a symbol, like the agents' badges: the disc is the enamel mixed halfway toward cream,
/// the symbol halfway toward espresso.
public enum EnamelDisc {
    public static func discColour(_ enamel: NSColor) -> NSColor { mix(enamel, toward: 0xF3EADB) }
    public static func symbolColour(_ enamel: NSColor) -> NSColor { mix(enamel, toward: 0x2A1E16) }

    private static func mix(_ c: NSColor, toward hex: UInt32) -> NSColor {
        let a = c.usingColorSpace(.sRGB) ?? c
        let t = ChromeTheme.hex(hex).usingColorSpace(.sRGB)!
        func m(_ x: CGFloat, _ y: CGFloat) -> CGFloat { (x + y) / 2 }
        return NSColor(srgbRed: m(a.redComponent, t.redComponent), green: m(a.greenComponent, t.greenComponent),
                       blue: m(a.blueComponent, t.blueComponent), alpha: a.alphaComponent)
    }

    @MainActor public static func draw(in disc: NSRect, stripe: ChromeTheme.Stripe, symbol: String, chrome: ChromeTheme) {
        let enamel = chrome.enamel(stripe)
        discColour(enamel).setFill()
        NSBezierPath(ovalIn: disc).fill()
        let config = NSImage.SymbolConfiguration(pointSize: disc.width * 0.42, weight: .semibold)
        guard let glyph = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config) else { return }
        let colour = symbolColour(enamel)
        let tinted = NSImage(size: glyph.size, flipped: false) { r in
            glyph.draw(in: r); colour.setFill(); r.fill(using: .sourceIn); return true
        }
        tinted.draw(in: NSRect(x: disc.midX - glyph.size.width / 2, y: disc.midY - glyph.size.height / 2,
                               width: glyph.size.width, height: glyph.size.height))
    }
}

/// A view drawing an `EnamelDisc`.
@MainActor public final class EnamelDiscView: NSView {
    public var stripe: ChromeTheme.Stripe { didSet { needsDisplay = true } }
    public var symbol: String { didSet { needsDisplay = true } }
    /// Faded, e.g. for finished items.
    public var muted = false { didSet { alphaValue = muted ? 0.55 : 1 } }
    public let diameter: CGFloat

    public init(stripe: ChromeTheme.Stripe, symbol: String, diameter: CGFloat = SidebarCard.discDiameter) {
        self.stripe = stripe; self.symbol = symbol; self.diameter = diameter
        super.init(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: diameter), heightAnchor.constraint(equalToConstant: diameter)])
        setAccessibilityElement(false)
    }
    @available(*, unavailable) public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    public override var intrinsicContentSize: NSSize { NSSize(width: diameter, height: diameter) }
    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    public override func draw(_ dirtyRect: NSRect) {
        EnamelDisc.draw(in: bounds, stripe: stripe, symbol: symbol, chrome: ChromeTheme.current(for: self))
    }
}

/// The Roast sidebar header: the tool's name in the heading face, a mono count line after it, and accessories on the right.
@MainActor public final class SidebarHeader: NSView {
    public static let height: CGFloat = 44
    public let titleLabel = NSTextField(labelWithString: "")
    public let countsLabel = NSTextField(labelWithString: "")
    private let accessories: NSStackView

    public init(title: String, accessories: [NSView] = []) {
        self.accessories = NSStackView(views: accessories)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        titleLabel.stringValue = title
        titleLabel.font = UI.Font.heading(19)
        titleLabel.setContentCompressionResistancePriority(.init(900), for: .horizontal)
        titleLabel.setContentHuggingPriority(.init(900), for: .horizontal)
        countsLabel.font = UI.Font.monoUI(11)
        countsLabel.lineBreakMode = .byTruncatingTail
        countsLabel.setContentCompressionResistancePriority(.init(200), for: .horizontal)
        self.accessories.orientation = .horizontal
        self.accessories.spacing = 4
        self.accessories.alignment = .centerY
        self.accessories.setContentHuggingPriority(.required, for: .horizontal)
        for v in [titleLabel, countsLabel, self.accessories] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            titleLabel.firstBaselineAnchor.constraint(equalTo: countsLabel.firstBaselineAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            countsLabel.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 8),
            countsLabel.trailingAnchor.constraint(lessThanOrEqualTo: self.accessories.leadingAnchor, constant: -6),
            self.accessories.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            self.accessories.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        refreshColours()
    }
    @available(*, unavailable) public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public var counts: String {
        get { countsLabel.stringValue }
        set { countsLabel.stringValue = newValue }
    }

    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refreshColours() }
    private func refreshColours() {
        let t = ChromeTheme.current(for: self)
        titleLabel.textColor = t.text
        countsLabel.textColor = t.secondaryText
    }
}
