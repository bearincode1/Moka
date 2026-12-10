import AppKit

/// Per-theme UI tokens: the font families and corner radii `UI.Font` and `UI.Radius` draw from. A nil family means
/// the system font. Every theme draws in one typeface, `appFamily`, unless `interface` (the Typography setting) names
/// another for headings and interface text; the radii differ between the Roast themes and the rest.
public struct UITokens: Equatable, Sendable {
    /// The themes' typeface (headings, interface text, monospaced chrome), bundled in Resources/Fonts.
    public static let appFamily = "JetBrains Mono"
    /// The default interface typeface: Inter, bundled (SIL OFL). Its variable font registers as "Inter Variable".
    public static let interfaceDefaultFamily = "Inter Variable"
    /// The Settings value that means the system font (SF Pro).
    public static let systemFamily = "System"
    /// The interface size `UI.Font` is drawn at when the scale is 1 (`UI.Font.base`).
    public static let interfaceBaseSize: Double = 13

    /// The interface typeface and scale chosen in Settings, applied once at launch. `family` nil means the system font.
    public struct Interface: Equatable, Sendable {
        public var family: String?
        public var scale: CGFloat
        public init(family: String?, scale: CGFloat) { self.family = family; self.scale = scale }

        /// From the settings values; the size is clamped to `UITokens.interfaceSizes`.
        public init(settingsFamily: String, size: Double) {
            let name = settingsFamily.trimmingCharacters(in: .whitespaces)
            family = name.isEmpty || name == UITokens.systemFamily ? nil : name
            let clamped = min(max(size, Double(UITokens.interfaceSizes.lowerBound)), Double(UITokens.interfaceSizes.upperBound))
            scale = CGFloat(clamped / UITokens.interfaceBaseSize)
        }
    }
    /// Interface sizes Settings offers. Rows and toolbars are laid out for this range.
    public static let interfaceSizes: ClosedRange<Int> = 11...16
    /// Nil until the app applies the Typography setting: then every theme's headings and interface text use its family,
    /// and every `UI.Font` (monospaced chrome included) and `UI.Control` height is multiplied by its scale.
    nonisolated(unsafe) public static var interface: Interface?

    public var headingFamily: String?
    public var uiFamily: String?
    public var monoFamily: String?
    public var radiusSmall: CGFloat
    public var radiusMedium: CGFloat
    public var radiusLarge: CGFloat
    /// The theme's default island radius, before Settings overrides.
    public var radiusIsland: CGFloat

    public static func tokens(for theme: Theme) -> UITokens {
        var tokens: UITokens
        if let roast = RoastStyle.for(theme) {
            tokens = UITokens(headingFamily: roast.fonts.heading, uiFamily: roast.fonts.ui, monoFamily: roast.fonts.mono,
                              radiusSmall: 6, radiusMedium: 10, radiusLarge: 16, radiusIsland: 22)
        } else {
            tokens = UITokens(headingFamily: appFamily, uiFamily: appFamily, monoFamily: appFamily, radiusSmall: 4, radiusMedium: 6,
                              radiusLarge: 10, radiusIsland: CGFloat(theme.style.cornerRadius))
        }
        if let interface {
            tokens.headingFamily = interface.family
            tokens.uiFamily = interface.family
        }
        return tokens
    }

    /// The tokens of the theme in effect. On the main thread this follows `NSApp.effectiveAppearance`; off the main
    /// thread, or with no NSApp, it uses the light theme.
    public static var current: UITokens {
        var dark = false
        if Thread.isMainThread {
            dark = MainActor.assumeIsolated {
                guard let app = NSApp else { return false }
                return app.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            }
        }
        return tokens(for: ThemeRegistry.shared.resolvedTheme(dark: dark))
    }
}
