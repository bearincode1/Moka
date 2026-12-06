import AppKit
import IDEmCore

extension NewSessionSheet {
    /// Shows the Roast buttons and heading under a Roast theme and today's otherwise. Both button sets exist, and only
    /// the showing one owns ⌘↩ / Escape.
    func refreshRoast() {
        guard let root = panel.contentView, let startTwin, let cancelTwin else { return }
        let isRoast = IconCatalog.isRoast(for: root)
        startTwin.apply(isRoast: isRoast)
        cancelTwin.apply(isRoast: isRoast)
        startTwin.roast.leadingImage = IconCatalog.image(.portafilter, fallbackSymbol: "cup.and.saucer", for: root, pointSize: 14)
        headingLabel.font = isRoast ? UI.Font.heading(17) : UI.Font.ui(15, .semibold)
        root.needsLayout = true
    }

    var headingFontForTesting: NSFont { headingLabel.font ?? .systemFont(ofSize: 12) }
    var visibleButtonsForTesting: [NSButton] { [cancelTwin.visible, startTwin.visible] }
    var startTwinForTesting: RoastButtonTwin { startTwin }
    /// How many showing buttons own Return (must be one) and Escape (must be one).
    var keyOwnersForTesting: (returnKey: Int, escape: Int) {
        let v = visibleButtonsForTesting
        return (v.filter { $0.keyEquivalent == "\r" }.count, v.filter { $0.keyEquivalent == "\u{1b}" }.count)
    }
}
