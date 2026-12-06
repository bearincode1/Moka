import AppKit
import IDEmCore
import IDEmCodeReview

extension NewFlowSheet {
    /// Shows the Roast buttons and heading under a Roast theme and today's otherwise. Only the showing buttons own
    /// ⌘↩ and Escape.
    func refreshRoast() {
        guard let root = panel.contentView, let startTwin, let cancelTwin else { return }
        let isRoast = IconCatalog.isRoast(for: root)
        startTwin.apply(isRoast: isRoast)
        cancelTwin.apply(isRoast: isRoast)
        headingLabel.font = isRoast ? UI.Font.heading(17) : RV.sans(UI.Font.title, .semibold)
        root.needsLayout = true
    }

    var headingFontForTesting: NSFont { headingLabel.font ?? .systemFont(ofSize: 12) }
    var visibleButtonsForTesting: [NSButton] { [cancelTwin.visible, startTwin.visible] }
    var startTwinForTesting: RoastButtonTwin { startTwin }
    var returnOwnersForTesting: Int { visibleButtonsForTesting.filter { $0.keyEquivalent == "\r" }.count }
    var escapeOwnersForTesting: Int { visibleButtonsForTesting.filter { $0.keyEquivalent == "\u{1b}" }.count }
}
