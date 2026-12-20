import AppKit

extension IconCatalog {
    /// The Folio II template icon sized for `pointSize` (the SF Symbol size the call site was laid out for: the line
    /// icon is drawn a third larger, as its 24 pt canvas carries padding). Tinted by the view that shows it.
    @MainActor public static func image(_ icon: ToolIcon, fallbackSymbol: String, for view: NSView, pointSize: CGFloat) -> NSImage? {
        image(icon, size: (pointSize * 4 / 3).rounded()) ?? NSImage(systemSymbolName: fallbackSymbol, accessibilityDescription: icon.rawValue)?
            .withSymbolConfiguration(.init(pointSize: pointSize, weight: .regular))
    }

    /// True for every theme since Folio II: the single layout is the one these call sites named "Roast".
    @MainActor public static func isRoast(for view: NSView) -> Bool {
        let dark = view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return RoastStyle.for(ThemeRegistry.shared.resolvedTheme(dark: dark)) != nil
    }
}
