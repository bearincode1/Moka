import AppKit

extension IconCatalog {
    /// The enamel icon when the theme in effect for `view` (its `effectiveAppearance`) is a Roast theme; otherwise the
    /// SF Symbol configured at `pointSize`, regular weight, exactly as the rails and toolbar drew it before.
    @MainActor public static func image(_ icon: ToolIcon, fallbackSymbol: String, for view: NSView, pointSize: CGFloat) -> NSImage? {
        let dark = view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let theme = ThemeRegistry.shared.resolvedTheme(dark: dark)
        if let enamel = image(icon, for: theme) { return enamel }
        return NSImage(systemSymbolName: fallbackSymbol, accessibilityDescription: icon.rawValue)?
            .withSymbolConfiguration(.init(pointSize: pointSize, weight: .regular))
    }

    /// True when the theme in effect for `view` is a Roast theme.
    @MainActor public static func isRoast(for view: NSView) -> Bool {
        let dark = view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return RoastStyle.for(ThemeRegistry.shared.resolvedTheme(dark: dark)) != nil
    }
}
