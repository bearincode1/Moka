import AppKit
import MokaCore

/// Local vector templates sized for the session row's 20-point icon slot.
@MainActor enum ProviderArtwork {
    static func image(profileID: String, symbol: String) -> NSImage? {
        images[profileID] ?? SessionFormat.symbol(symbol)
    }

    /// Providers that ship a full-colour mark of their own (drawn as is, instead of a white glyph on a tinted tile).
    static func brand(profileID: String) -> NSImage? { brands[profileID] }

    private static let images: [String: NSImage] = [
        // Copilot's helmet, split goggles and earpieces.
        "copilot": #"<path fill-rule="evenodd" d="M4 13V9C4 4 7 2 12 2s8 2 8 7v4h2v5l-3 2c-4 3-10 3-14 0l-3-2v-5zm2-6v3q0 2 2 2h1q2 0 2-3V6q-3-1-5 1zm7-1v3q0 3 2 3h1q2 0 2-2V7q-2-2-5-1zM7 14v4q5 4 10 0v-4q-5 2-10 0z"/>"#,
        // Claude's uneven, tapered sunburst.
        "claude": #"<path d="m11 10-1-9 2-.5 1 9 4-8 2 1-5 8 7-5 1 2-7 5 8-1v2l-8 1 7 4-1 2-7-5 4 7-2 1-4-8-1 8H9l2-9-6 7-1.5-1.5 6-7-8 4-.8-2 9-4-9-.5.3-2 9 1-7-5 1.4-1.7z"/>"#,
        // Codex CLI's terminal prompt in its faceted badge.
        "codex": #"<path fill="none" stroke="black" stroke-width="2" stroke-linejoin="round" d="m12 1.8 9 5.1v10.2l-9 5.1-9-5.1V6.9zM7 8.5l4 3.5-4 3.5m5 .2h5"/>"#,
    ].compactMapValues { body in
        let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"20\" height=\"20\" viewBox=\"0 0 24 24\">\(body)</svg>"
        let image = NSImage(data: Data(svg.utf8))
        image?.isTemplate = true
        return image
    }

    /// Xal's app icon, as published on https://xal.sh (`/icon-dark.svg`): the off-white X and its gold cursor bar on
    /// the near-black tile.
    private static let brands: [String: NSImage] = [
        "xal": ##"<svg xmlns="http://www.w3.org/2000/svg" width="160" height="160" viewBox="0 0 160 160"><rect width="160" height="160" rx="36" fill="#0D1117"/><path transform="translate(35.1 121) scale(0.088 0.088)" fill="#EDEAE0" d="M26 0 216 285 39 550H206L274 440A282 427 289.0 411.0Q296 395 300 385Q304 395 311.0 411.0Q318 427 326 440Q394 550H561Q385 285 574 0H407Q327 130Q319 144 311.5 159.5Q304 175 300 185Q296 175 289.0 159.5Q282 144 274 130L193 0Z"/><rect x="103" y="44" width="24" height="72" rx="4" fill="#F0B429"/></svg>"##,
    ].compactMapValues { svg in NSImage(data: Data(svg.utf8)) }
}

extension ProviderArtwork {
    /// The provider's glyph as a template image for the faded-print badge: the built-in marks, Xal's X and cursor bar
    /// redrawn as a template, else the profile's SF Symbol (or a generic one).
    static func glyph(profileID: String, symbol: String) -> NSImage? {
        if let xal = xalGlyph, profileID == "xal" { return xal }
        return image(profileID: profileID, symbol: symbol)
    }

    private static let xalGlyph: NSImage? = {
        let svg = ##"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="17" viewBox="31 40 100 85"><path transform="translate(35.1 121) scale(0.088 -0.088)" d="M26 0 216 285 39 550H206L274 440A282 427 289.0 411.0Q296 395 300 385Q304 395 311.0 411.0Q318 427 326 440Q394 550H561Q385 285 574 0H407Q327 130Q319 144 311.5 159.5Q304 175 300 185Q296 175 289.0 159.5Q282 144 274 130L193 0Z"/><rect x="103" y="44" width="24" height="72" rx="4"/></svg>"##
        let image = NSImage(data: Data(svg.utf8))
        image?.isTemplate = true
        return image
    }()

    /// Brand-ish tile colour per provider; other agents use the theme accent.
    static func tint(profileID: String, theme: ChromeTheme) -> NSColor {
        switch profileID {
        case "claude": return ChromeTheme.hex(0xD97757)
        case "codex": return theme.isDark ? ChromeTheme.hex(0x3C3F45) : ChromeTheme.hex(0x202123)
        case "copilot": return ChromeTheme.hex(0x8250DF)
        case "gemini": return ChromeTheme.hex(0x4C7DF0)
        default: return theme.accent
        }
    }
}

/// The provider's glyph in white on a rounded, softly shaded colour tile (like an app icon).
@MainActor final class ProviderBadge: NSView {
    var profileID = "" { didSet { needsDisplay = true } }
    var symbol = "sparkles" { didSet { needsDisplay = true } }
    /// Dimmed for finished sessions so live ones stand out in the list.
    var muted = false { didSet { needsDisplay = true } }
    init(size: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: size).isActive = true
        heightAnchor.constraint(equalToConstant: size).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        Self.drawToday(in: bounds, profileID: profileID, symbol: symbol, muted: muted, theme: ChromeTheme.current(for: self))
    }

    /// Today's tile, shared with `SessionBadgeView` for non-Roast themes.
    static func drawToday(in bounds: NSRect, profileID: String, symbol: String, muted: Bool, theme t: ChromeTheme) {
        if let brand = ProviderArtwork.brand(profileID: profileID) {
            // The provider's own app icon (tile included); dimmed like the tinted tiles of finished sessions.
            brand.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: muted ? 0.55 : 1)
            return
        }
        let base = ProviderArtwork.tint(profileID: profileID, theme: t)
        let r = bounds.width * 0.26
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: r, yRadius: r)
        let top = base.blended(withFraction: 0.18, of: .white) ?? base
        let bottom = base.blended(withFraction: 0.12, of: .black) ?? base
        NSGradient(starting: muted ? top.withAlphaComponent(0.55) : top, ending: muted ? bottom.withAlphaComponent(0.55) : bottom)?.draw(in: path, angle: -90)
        NSColor.white.withAlphaComponent(0.12).setStroke(); path.lineWidth = 1; path.stroke()
        guard let img = ProviderArtwork.image(profileID: profileID, symbol: symbol) else { return }
        let side = bounds.width * 0.62
        var rect = NSRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
        let aspect = img.size.width / max(1, img.size.height)
        if aspect > 1 { rect.size.height = side / aspect; rect.origin.y = bounds.midY - rect.height / 2 }
        else if aspect < 1 { rect.size.width = side * aspect; rect.origin.x = bounds.midX - rect.width / 2 }
        img.tinted(NSColor.white.withAlphaComponent(muted ? 0.75 : 1)).draw(in: rect)
    }
}
