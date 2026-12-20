import AppKit
import MokaCore

/// The palette's backdrop: reports appearance changes so the Roast look follows light/dark.
final class PaletteBackdropView: NSVisualEffectView {
    var onAppearanceChange: (() -> Void)?
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); onAppearanceChange?() }
}

/// Folio II: the selected row sits on the accent wash, radius 7.
final class PaletteRoastRowView: NSTableRowView {
    override var isEmphasized: Bool { get { false } set {} }
    override func drawSelection(in dirtyRect: NSRect) {
        let c = ChromeTheme.current(for: self)
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 8, dy: 0), xRadius: UI.Radius.medium, yRadius: UI.Radius.medium)
        c.selectionWash.setFill(); path.fill()
    }
}

extension PaletteController {
    static let roastRadius: CGFloat = 17   // the Folio island radius

    /// Draws the panel on a 16-radius `panel` backdrop with Roast selected rows under a Roast theme, and today's
    /// translucent popover otherwise. Search, keys and the result list are the same either way.
    func refreshRoast() {
        let isRoast = IconCatalog.isRoast(for: effect)
        roastBackdrop.isHidden = !isRoast
        roastBackdrop.fill = { $0.panel }
        let chrome = ChromeTheme.current(for: effect)
        roastBackdrop.wantsLayer = true
        roastBackdrop.layer?.borderWidth = 1
        roastBackdrop.layer?.borderColor = chrome.hairline.cgColor
        hint.textColor = chrome.accent
        field.textColor = chrome.text
        field.placeholderAttributedString = NSAttributedString(string: field.placeholderString ?? "Search",
            attributes: [.font: UI.Font.ui(17), .foregroundColor: chrome.mutedText])
        roastBackdrop.cornerRadius = isRoast ? Self.roastRadius : 0
        effect.wantsLayer = true
        effect.layer?.cornerRadius = isRoast ? Self.roastRadius : 0
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = isRoast
        table.reloadData()   // rows pick their row view per look
        if !items.isEmpty, table.selectedRow < 0 { table.selectRowIndexes([0], byExtendingSelection: false) }
    }

    // MARK: Test hooks
    var isRoastBackdropVisibleForTesting: Bool { !roastBackdrop.isHidden }
    var backdropRadiusForTesting: CGFloat { effect.layer?.cornerRadius ?? 0 }
    func rowViewForTesting(_ row: Int) -> NSTableRowView? { table.rowView(atRow: row, makeIfNecessary: true) }
    var selectedRowForTesting: Int { table.selectedRow }
    func setItemsForTesting(_ new: [PaletteItem]) {
        items = new
        table.reloadData()
        if !items.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false) }
    }
    func sendCommandForTesting(_ sel: Selector) -> Bool { control(NSControl(), textView: NSTextView(), doCommandBy: sel) }
}
