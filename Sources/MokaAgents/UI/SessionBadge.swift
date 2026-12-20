import AppKit
import MokaCore

/// The "faded print" colours of the session badge: the agent's enamel washed halfway toward the theme's paper
/// (`document`) for the disc, toward its ink (`text`) for the symbol. Every theme brings its own paper and ink.
enum BadgeColours {
    static func disc(_ enamel: NSColor, _ chrome: ChromeTheme) -> NSColor { mix(enamel, toward: chrome.document) }
    static func symbol(_ enamel: NSColor, _ chrome: ChromeTheme) -> NSColor { mix(enamel, toward: chrome.text) }

    static func mix(_ c: NSColor, toward target: NSColor) -> NSColor {
        let a = c.usingColorSpace(.sRGB) ?? c
        let t = target.usingColorSpace(.sRGB) ?? target
        func m(_ x: CGFloat, _ y: CGFloat) -> CGFloat { (x + y) / 2 }
        return NSColor(srgbRed: m(a.redComponent, t.redComponent), green: m(a.greenComponent, t.greenComponent),
                       blue: m(a.blueComponent, t.blueComponent), alpha: a.alphaComponent)
    }
}

/// An agent's badge as an image, for menus and pop-up fields outside this module (e.g. Settings › Workflows).
public enum AgentBadgeImage {
    /// `muted` dims it, for an agent that is not installed.
    @MainActor public static func image(for profile: AgentProfile, diameter: CGFloat = 20, muted: Bool = false) -> NSImage {
        SessionBadgeView.image(provider: profile.id, symbol: profile.icon, diameter: diameter, muted: muted)
    }
}

/// The agent's stripe: Claude Tangerine, Codex Meadow, Copilot Plum, anything else Lagoon.
func stripe(forProvider id: String) -> ChromeTheme.Stripe {
    switch id {
    case "claude": return .tangerine
    case "codex": return .meadow
    case "copilot": return .plum
    default: return .lagoon
    }
}

/// The small status dot on the badge; nil for statuses that show none (idle, done, and any added later).
struct StatusDot: Equatable {
    let stripe: ChromeTheme.Stripe
    let glow: Bool

    static func dot(for status: SessionStatus) -> StatusDot? {
        switch status {
        case .working: return StatusDot(stripe: .tangerine, glow: true)
        case .starting: return StatusDot(stripe: .tangerine, glow: false)
        case .needsApproval, .asking, .needsInput: return StatusDot(stripe: .marigold, glow: true)
        case .doneUnreviewed: return StatusDot(stripe: .meadow, glow: false)
        case .failed: return StatusDot(stripe: .poppy, glow: false)
        default: return nil
        }
    }

    /// Draws the dot (with its glow when it has one) centred on `centre`. The badge and the Details inspector share it.
    @MainActor func draw(at centre: NSPoint, radius: CGFloat, chrome: ChromeTheme) {
        let colour = chrome.enamel(stripe)
        NSGraphicsContext.saveGraphicsState()
        if glow {
            let shadow = NSShadow()
            shadow.shadowBlurRadius = 6
            shadow.shadowOffset = .zero
            shadow.shadowColor = colour.withAlphaComponent(0.55)
            shadow.set()
        }
        colour.setFill()
        NSBezierPath(ovalIn: NSRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2)).fill()
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// A session's agent icon. Under a Roast theme: a faded-print disc, the agent's glyph and the status dot. Under any
/// other theme: today's rounded tile (`ProviderBadge`), unchanged and without a dot.
@MainActor final class SessionBadgeView: NSView {
    let provider: String
    var status: SessionStatus { didSet { if status != oldValue { needsDisplay = true } } }
    let diameter: CGFloat
    /// The profile's SF Symbol (today's row passes `profile.icon`), used by today's tile and as the roast glyph fallback.
    let symbol: String
    /// Transparent margin around the disc so the dot's glow is not clipped. The alignment rect is the disc alone, so
    /// Auto Layout positions and sizes the badge exactly as a `diameter`-square view; only the frame is larger.
    static let glowPad: CGFloat = 8
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets(top: Self.glowPad, left: Self.glowPad, bottom: Self.glowPad, right: Self.glowPad) }
    private var discRect: NSRect { bounds.insetBy(dx: Self.glowPad, dy: Self.glowPad) }
    private var observer: NSObjectProtocol?

    init(provider: String, status: SessionStatus, diameter: CGFloat = 28, symbol: String = "sparkles") {
        self.provider = provider
        self.symbol = symbol
        self.status = status
        self.diameter = diameter
        super.init(frame: NSRect(x: 0, y: 0, width: diameter + 2 * Self.glowPad, height: diameter + 2 * Self.glowPad))
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: diameter).isActive = true
        heightAnchor.constraint(equalToConstant: diameter).isActive = true
        observer = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.needsDisplay = true }
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    /// Under a roast the transparent glow margin is not part of the badge: clicks there reach what is under it (the row).
    override func hitTest(_ point: NSPoint) -> NSView? {
        let p = convert(point, from: superview)
        guard roastStyleInEffect != nil else { return bounds.contains(p) ? self : nil }
        let disc = discRect
        guard disc.contains(p), hypot(p.x - disc.midX, p.y - disc.midY) <= disc.width / 2 else { return nil }
        return self
    }

    var stripe: ChromeTheme.Stripe { MokaAgents.stripe(forProvider: provider) }
    /// The glyph drawn in the disc: the provider's template mark, else the profile's SF Symbol.
    var glyph: NSImage? { ProviderArtwork.image(profileID: provider, symbol: symbol) }

    private var isDark: Bool { effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
    var roastStyleInEffect: RoastStyle? { RoastStyle.for(ThemeRegistry.shared.resolvedTheme(dark: isDark)) }

    override func accessibilityLabel() -> String? {
        "\(Self.providerName(provider)), \(SessionFormat.statusText(status))"
    }
    private static func providerName(_ id: String) -> String {
        switch id {
        case "claude": return "Claude"
        case "codex": return "Codex"
        case "copilot": return "Copilot"
        default: return id
        }
    }

    /// The faded-print disc and the agent's glyph, without a status dot.
    static func drawRoastDisc(in disc: NSRect, provider: String, symbol: String, chrome: ChromeTheme) {
        let enamel = chrome.enamel(MokaAgents.stripe(forProvider: provider))
        BadgeColours.disc(enamel, chrome).setFill()
        NSBezierPath(ovalIn: disc).fill()
        guard let glyph = ProviderArtwork.image(profileID: provider, symbol: symbol) else { return }
        let side = disc.width * 0.54
        var rect = NSRect(x: disc.midX - side / 2, y: disc.midY - side / 2, width: side, height: side)
        let aspect = glyph.size.width / max(1, glyph.size.height)
        if aspect > 1 { rect.size.height = side / aspect; rect.origin.y = disc.midY - rect.height / 2 }
        else if aspect < 1 { rect.size.width = side * aspect; rect.origin.x = disc.midX - rect.width / 2 }
        glyph.tinted(BadgeColours.symbol(enamel, chrome)).draw(in: rect)
    }

    /// The agent's badge as an image (for menus and pop-up fields). It draws for the appearance it is drawn under:
    /// the faded-print disc under a Roast theme, today's tile otherwise; `muted` dims it (agent not installed).
    static func image(provider: String, symbol: String, diameter: CGFloat = 22, muted: Bool = false) -> NSImage {
        let img = NSImage(size: NSSize(width: diameter, height: diameter), flipped: false) { rect in
            let dark = NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let chrome = ThemeRegistry.shared.resolvedChrome(dark: dark)
            if RoastStyle.for(ThemeRegistry.shared.resolvedTheme(dark: dark)) != nil {
                if muted { NSGraphicsContext.current?.cgContext.setAlpha(0.45) }
                drawRoastDisc(in: rect, provider: provider, symbol: symbol, chrome: chrome)
            } else {
                ProviderBadge.drawToday(in: rect, profileID: provider, symbol: symbol, muted: muted, theme: chrome)
            }
            return true
        }
        img.accessibilityDescription = providerName(provider)
        return img
    }

    override func draw(_ dirtyRect: NSRect) {
        let disc = discRect
        guard roastStyleInEffect != nil else {
            ProviderBadge.drawToday(in: disc, profileID: provider, symbol: symbol, muted: status == .done,
                                    theme: ChromeTheme.current(for: self))
            return
        }
        let chrome = ChromeTheme.current(for: self)
        Self.drawRoastDisc(in: disc, provider: provider, symbol: symbol, chrome: chrome)
        guard let dot = StatusDot.dot(for: status) else { return }
        let dotRadius: CGFloat = 3.75, ring: CGFloat = 2.5
        let centre = NSPoint(x: disc.maxX - dotRadius - ring, y: disc.minY + dotRadius + ring)
        let outer = dotRadius + ring
        chrome.panel.setFill()
        NSBezierPath(ovalIn: NSRect(x: centre.x - outer, y: centre.y - outer, width: outer * 2, height: outer * 2)).fill()
        dot.draw(at: centre, radius: dotRadius, chrome: chrome)
    }
}

/// An agent profile's badge for the host's menus (the toolbar's New Session ▾).
@MainActor public func agentBadgeImage(provider: String, symbol: String, diameter: CGFloat = 16, muted: Bool = false) -> NSImage {
    SessionBadgeView.image(provider: provider, symbol: symbol, diameter: diameter, muted: muted)
}
