import AppKit
import IDEmCore

extension FinishSessionSheet {
    /// Shows the Roast buttons and heading under a Roast theme and today's otherwise. Neither Finish look binds Return
    /// (it would push and open a pull request from the title field); Escape belongs to the showing Cancel button.
    func refreshRoast() {
        guard let root = panel.contentView, let finishTwin, let cancelTwin else { return }
        let isRoast = IconCatalog.isRoast(for: root)
        finishTwin.apply(isRoast: isRoast)
        cancelTwin.apply(isRoast: isRoast)
        headingLabel.font = isRoast ? UI.Font.heading(17) : UI.Font.ui(21, .semibold)
        root.needsLayout = true
    }

    var headingFontForTesting: NSFont { headingLabel.font ?? .systemFont(ofSize: 12) }
    var visibleButtonsForTesting: [NSButton] { [cancelTwin.visible, finishTwin.visible] }
    var finishTwinForTesting: RoastButtonTwin { finishTwin }
    var returnOwnersForTesting: Int { visibleButtonsForTesting.filter { $0.keyEquivalent == "\r" }.count }
    var escapeOwnersForTesting: Int { visibleButtonsForTesting.filter { $0.keyEquivalent == "\u{1b}" }.count }
}
