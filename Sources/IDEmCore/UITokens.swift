import AppKit

/// Per-theme UI tokens: the font families and corner radii `UI.Font` and `UI.Radius` draw from. A nil family means
/// the system font. Only the built-in Roast themes differ from the long-standing defaults.
public struct UITokens: Equatable, Sendable {
    public var headingFamily: String?
    public var uiFamily: String?
    public var monoFamily: String?
    public var radiusSmall: CGFloat
    public var radiusMedium: CGFloat
    public var radiusLarge: CGFloat
    /// The theme's default island radius, before Settings overrides.
    public var radiusIsland: CGFloat

    public static func tokens(for theme: Theme) -> UITokens {
        if let roast = RoastStyle.for(theme) {
            return UITokens(headingFamily: roast.fonts.heading, uiFamily: roast.fonts.ui, monoFamily: roast.fonts.mono,
                            radiusSmall: 6, radiusMedium: 10, radiusLarge: 16, radiusIsland: 22)
        }
        return UITokens(headingFamily: nil, uiFamily: nil, monoFamily: nil, radiusSmall: 4, radiusMedium: 6, radiusLarge: 10,
                        radiusIsland: CGFloat(theme.style.cornerRadius))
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
