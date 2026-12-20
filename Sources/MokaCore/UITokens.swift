import AppKit

/// Per-theme UI tokens: the font families and corner radii `UI.Font` and `UI.Radius` draw from. A nil family means
/// the system font. Folio II gives every theme the same set: Inter for headings and interface text, JetBrains Mono
/// for code and technical names, with 4 / 7 / 12 / 17 pt radii. The Typography setting (`interface`) replaces the
/// heading and interface family together.
public struct UITokens: Equatable, Sendable {
    /// The bundled code typeface: the editor default and the monospaced chrome (paths, hashes, stamps).
    public static let appFamily = "JetBrains Mono"
    /// The default interface typeface: Inter, bundled (SIL OFL).
    public static let interfaceDefaultFamily = "Inter Variable"
    /// Headings use the interface face, semibold (no editorial serif).
    public static let headingFamily = interfaceDefaultFamily
    /// Monospaced face for code, paths, hashes and stamps.
    public static let monoFamily = appFamily
    /// The editorial display face of the Folio kit. Bundled and selectable, but no longer a default.
    public static let editorialFamily = "Fraunces"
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
    /// Nil until the app applies the Typography setting: then every theme's interface text and headings use its
    /// family, and every `UI.Font` (monospaced chrome included) and `UI.Control` height is multiplied by its scale.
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
        let fonts = RoastFonts()
        var tokens = UITokens(headingFamily: fonts.heading, uiFamily: fonts.ui, monoFamily: fonts.mono,
                              radiusSmall: 4, radiusMedium: 7, radiusLarge: 12, radiusIsland: 17)
        if let interface { tokens.uiFamily = interface.family; tokens.headingFamily = interface.family }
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
