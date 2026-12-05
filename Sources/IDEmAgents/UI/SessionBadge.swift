import AppKit
import IDEmCore

/// The "faded print" colours of the session badge: the agent's enamel washed toward cream for the disc, toward
/// espresso for the symbol.
enum BadgeColours {
    static func disc(_ enamel: NSColor) -> NSColor { mix(enamel, toward: 0xF3EADB) }
    static func symbol(_ enamel: NSColor) -> NSColor { mix(enamel, toward: 0x2A1E16) }

    private static func mix(_ c: NSColor, toward hex: UInt32) -> NSColor {
        let a = c.usingColorSpace(.sRGB) ?? c
        let t = ChromeTheme.hex(hex).usingColorSpace(.sRGB)!
        func m(_ x: CGFloat, _ y: CGFloat) -> CGFloat { (x + y) / 2 }
        return NSColor(srgbRed: m(a.redComponent, t.redComponent), green: m(a.greenComponent, t.greenComponent),
                       blue: m(a.blueComponent, t.blueComponent), alpha: a.alphaComponent)
    }
}

/// The agent's stripe: Claude Tangerine, Codex Meadow, Copilot Plum, Xal Marigold, anything else Lagoon.
func stripe(forProvider id: String) -> ChromeTheme.Stripe {
    switch id {
    case "claude": return .tangerine
    case "codex": return .meadow
    case "copilot": return .plum
    case "xal": return .marigold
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
        case .needsApproval, .needsInput: return StatusDot(stripe: .marigold, glow: true)
        case .doneUnreviewed: return StatusDot(stripe: .meadow, glow: false)
        case .failed: return StatusDot(stripe: .poppy, glow: false)
        default: return nil
        }
    }
}

/// A session's agent icon. Under a Roast theme: a faded-print disc, the agent's glyph and the status dot. Under any
/// other theme: today's rounded tile (`ProviderBadge`), unchanged and without a dot.
@MainActor final class SessionBadgeView: NSView {
    let provider: String
    var status: SessionStatus { didSet { if status != oldValue { needsDisplay = true } } }
    let diameter: CGFloat
    /// Test hook: draw today's tile even under a Roast theme.
    var forceToday = false { didSet { needsDisplay = true } }
    private var observer: NSObjectProtocol?

    init(provider: String, status: SessionStatus, diameter: CGFloat = 28) {
        self.provider = provider
        self.status = status
        self.diameter = diameter
        super.init(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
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

    var stripe: ChromeTheme.Stripe { IDEmAgents.stripe(forProvider: provider) }
    /// The glyph drawn in the disc: a template image (Xal's mark is redrawn as one), else the SF Symbol fallback.
    var glyph: NSImage? { ProviderArtwork.glyph(profileID: provider, symbol: "sparkles") }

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
        case "xal": return "Xal"
        default: return id
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !forceToday, roastStyleInEffect != nil else {
            ProviderBadge.drawToday(in: bounds, profileID: provider, symbol: "sparkles", muted: status == .done,
                                    theme: ChromeTheme.current(for: self))
            return
        }
        let chrome = ChromeTheme.current(for: self)
        let enamel = chrome.enamel(stripe)
        BadgeColours.disc(enamel).setFill()
        NSBezierPath(ovalIn: bounds).fill()
        if let glyph {
            let side = bounds.width * 0.54
            var rect = NSRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
            let aspect = glyph.size.width / max(1, glyph.size.height)
            if aspect > 1 { rect.size.height = side / aspect; rect.origin.y = bounds.midY - rect.height / 2 }
            else if aspect < 1 { rect.size.width = side * aspect; rect.origin.x = bounds.midX - rect.width / 2 }
            glyph.tinted(BadgeColours.symbol(enamel)).draw(in: rect)
        }
        guard let dot = StatusDot.dot(for: status) else { return }
        let dotRadius: CGFloat = 3.75, ring: CGFloat = 2.5
        let centre = NSPoint(x: bounds.maxX - dotRadius - ring, y: dotRadius + ring)
        let outer = dotRadius + ring
        chrome.panel.setFill()
        NSBezierPath(ovalIn: NSRect(x: centre.x - outer, y: centre.y - outer, width: outer * 2, height: outer * 2)).fill()
        let colour = chrome.enamel(dot.stripe)
        NSGraphicsContext.saveGraphicsState()
        if dot.glow {
            let shadow = NSShadow()
            shadow.shadowBlurRadius = 6
            shadow.shadowOffset = .zero
            shadow.shadowColor = colour.withAlphaComponent(0.55)
            shadow.set()
        }
        colour.setFill()
        NSBezierPath(ovalIn: NSRect(x: centre.x - dotRadius, y: centre.y - dotRadius, width: dotRadius * 2, height: dotRadius * 2)).fill()
        NSGraphicsContext.restoreGraphicsState()
    }
}
