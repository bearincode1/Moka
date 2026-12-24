import AppKit
import MokaCore
import MokaEditor

/// The rows of one pane as they are drawn: every row has the same height, so where a row is follows from its number and
/// nothing has to be laid out to find it, however long the file.
struct DiffPaneContent {
    var lines: [DiffLine] = []
    /// Where each row starts in the pane's text.
    var starts: [Int] = []
    var tints: [NSColor?] = []
    var rowHeight: CGFloat = 16
    static let inset: CGFloat = 4

    func top(of row: Int) -> CGFloat { Self.inset + CGFloat(row) * rowHeight }
    var height: CGFloat { top(of: lines.count) + Self.inset }

    /// The row at a height, the first or last one beyond them. AppKit asks to draw unbounded areas too.
    func row(at y: CGFloat) -> Int { Int(max(0, min(CGFloat(lines.count - 1), floor((y - Self.inset) / rowHeight)))) }

    func rows(in rect: NSRect) -> Range<Int> {
        guard !lines.isEmpty, rect.maxY > Self.inset, rect.minY < height else { return 0..<0 }
        return row(at: rect.minY)..<row(at: rect.maxY) + 1
    }

    /// Index of the row whose start is the greatest one not after `char`.
    func row(containing char: Int) -> Int {
        var lo = 0, hi = starts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if starts[mid] <= char { lo = mid } else { hi = mid - 1 }
        }
        return max(0, lo)
    }
}

/// Text view that paints each line's diff tint across the full width (not just behind the glyphs), the band of a fold,
/// and what a line's end has to say.
final class DiffTextView: NSTextView {
    var content = DiffPaneContent() { didSet { needsDisplay = true; window?.invalidateCursorRects(for: self) } }
    /// As wide as the longest line; the view is never smaller than the visible area, so tints reach its edge.
    var contentWidth: CGFloat = 0
    /// The user opened the fold at a row.
    var onOpenFold: ((Int) -> Void)?
    var lineStarts: [Int] { content.starts }
    /// The host's items for the selected lines, on top of the text's own menu.
    var lineItems: (() -> [NSMenuItem])?

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event)
        guard let items = lineItems?(), !items.isEmpty else { return menu }
        // A copy: AppKit may hand out the same menu each time.
        let all = menu?.copy() as? NSMenu ?? NSMenu()
        for item in (items + [.separator()]).reversed() { all.insertItem(item, at: 0) }
        return all
    }

    override func setFrameSize(_ newSize: NSSize) {
        let visible = enclosingScrollView?.contentView.bounds.size ?? .zero
        super.setFrameSize(NSSize(width: max(contentWidth, visible.width), height: max(content.height, visible.height)))
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        let theme = ChromeTheme.current(for: self)
        for row in content.rows(in: rect) {
            let band = NSRect(x: rect.minX, y: content.top(of: row), width: rect.width, height: content.rowHeight)
            if let tint = content.tints[row] { tint.setFill(); band.fill(using: .sourceOver) }
            if content.lines[row].kind == .fold {
                theme.hairline.setFill()
                NSRect(x: rect.minX, y: band.minY, width: rect.width, height: 1).fill(using: .sourceOver)
                NSRect(x: rect.minX, y: band.maxY - 1, width: rect.width, height: 1).fill(using: .sourceOver)
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        for row in content.rows(in: dirtyRect) {
            guard let note = content.lines[row].note, let lm = layoutManager, let tc = textContainer else { continue }
            let range = NSRange(location: content.starts[row], length: (content.lines[row].text as NSString).length)
            let end = range.length == 0 ? tc.lineFragmentPadding : lm.boundingRect(forGlyphRange: lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil), in: tc).maxX
            let text = NSAttributedString(string: note, attributes: [.font: UI.Font.ui(11), .foregroundColor: ChromeTheme.current(for: self).mutedText])
            text.draw(at: NSPoint(x: end + 12, y: content.top(of: row) + (content.rowHeight - text.size().height) / 2))
        }
    }

    // MARK: Folds

    private func fold(at point: NSPoint) -> Int? {
        content.rows(in: NSRect(x: 0, y: point.y, width: 1, height: 0)).first.flatMap { content.lines[$0].kind == .fold ? $0 : nil }
    }

    override func mouseDown(with event: NSEvent) {
        if let row = fold(at: convert(event.locationInWindow, from: nil)) { onOpenFold?(row) } else { super.mouseDown(with: event) }
    }

    override func mouseMoved(with event: NSEvent) {
        if fold(at: convert(event.locationInWindow, from: nil)) != nil { NSCursor.pointingHand.set() } else { super.mouseMoved(with: event) }
    }

    /// Return or Space opens the fold the caret is on.
    override func keyDown(with event: NSEvent) {
        let row = content.row(containing: selectedRange().location)
        if [36, 49, 76].contains(event.keyCode), content.lines.indices.contains(row), content.lines[row].kind == .fold {
            onOpenFold?(row)
        } else { super.keyDown(with: event) }
    }
}

/// Line numbers beside a diff pane: the old number, the new one, or both (unified). A plain view next to the scroll
/// view (an NSRulerView paints over the document on recent macOS), redrawn as the pane scrolls.
final class DiffGutterView: NSView {
    enum Column { case old, new }
    var columns: [Column] = [.old] { didSet { update() } }
    var content = DiffPaneContent() { didSet { update() } }
    var font = UI.Font.monoUI(11)
    /// The row the reader is at (clicked, or taken to by a finding): a bar at its edge, so its colours stay readable.
    var markedRow: Int? { didSet { if markedRow != oldValue { needsDisplay = true } } }
    private weak var scroll: NSScrollView?
    private var width: NSLayoutConstraint!
    private var columnWidth: CGFloat = 0
    var onOpenFold: ((Int) -> Void)?

    /// A box beside a row: whether its change is in the commit. `stays`: it shows without the pointer over its row.
    struct Box: Equatable { var state: NSControl.StateValue, stays: Bool }
    /// The boxes of the rows; nil shows no column for them.
    var box: ((Int) -> Box?)? { didSet { if (box == nil) != (oldValue == nil) { update() } else { needsDisplay = true } } }
    /// A click on the box of a row. `lineOnly`: with Option, only that line of its change.
    var onToggleBox: ((_ row: Int, _ lineOnly: Bool) -> Void)?
    private var hoveredRow: Int? { didSet { if hoveredRow != oldValue { needsDisplay = true } } }
    private var boxColumn: CGFloat { box == nil ? 0 : UI.Icon.small + 8 }

    init(scroll: NSScrollView) {
        self.scroll = scroll
        super.init(frame: NSRect(x: 0, y: 0, width: 40, height: 100))
        clipsToBounds = true
        width = widthAnchor.constraint(equalToConstant: 40)
        width.isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    private func update() {
        let most = content.lines.reduce(0) { max($0, ($1.old ?? 0) + 1, ($1.new ?? 0) + 1, $1.hidden?.old.upperBound ?? 0, $1.hidden?.new.upperBound ?? 0) }
        columnWidth = ceil(CGFloat(max(2, String(most).count)) * ("0" as NSString).size(withAttributes: [.font: font]).width)
        width.constant = CGFloat(columns.count) * (columnWidth + 10) + 8 + boxColumn
        needsDisplay = true
    }

    private var offset: CGFloat { scroll?.contentView.bounds.minY ?? 0 }

    override func draw(_ dirtyRect: NSRect) {
        let theme = ChromeTheme.current(for: self)
        EditorTheme.current(for: effectiveAppearance).gutterBackground.setFill(); bounds.fill()
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: FolioTool.gutterText(theme)]
        for row in content.rows(in: NSRect(x: 0, y: offset, width: 1, height: bounds.height)) {
            let y = content.top(of: row) - offset, line = content.lines[row]
            if let tint = content.tints[row] { tint.setFill(); NSRect(x: 0, y: y, width: bounds.width, height: content.rowHeight).fill(using: .sourceOver) }
            if line.kind == .fold {
                theme.hairline.setFill()
                NSRect(x: 0, y: y, width: bounds.width, height: 1).fill(using: .sourceOver)
                NSRect(x: 0, y: y + content.rowHeight - 1, width: bounds.width, height: 1).fill(using: .sourceOver)
                if let icon = FolioIconButton.glyph("chevron.up.chevron.down", size: 11) {
                    let place = NSRect(x: bounds.maxX - 8 - icon.size.width, y: y + (content.rowHeight - icon.size.height) / 2, width: icon.size.width, height: icon.size.height)
                    icon.tinted(theme.secondaryText).draw(in: place, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                }
                continue
            }
            for (c, column) in columns.enumerated() {
                guard let n = column == .old ? line.old : line.new else { continue }
                let s = String(n + 1) as NSString
                let size = s.size(withAttributes: attrs)
                s.draw(at: NSPoint(x: CGFloat(c + 1) * (columnWidth + 10) - size.width, y: y + (content.rowHeight - size.height) / 2), withAttributes: attrs)
            }
            if let box = box?(row), box.stays || row == hoveredRow {
                let place = NSRect(x: bounds.maxX - boxColumn + 1, y: y + ((content.rowHeight - UI.Icon.small) / 2).rounded(), width: UI.Icon.small, height: UI.Icon.small)
                FlatToggleButton.drawCheckbox(box.state, in: place, flipped: true, hovering: row == hoveredRow, theme: theme)
            }
            if row == markedRow { theme.accent.setFill(); NSRect(x: 0, y: y, width: 2, height: content.rowHeight).fill() }
        }
    }

    private func row(at point: NSPoint) -> Int? { content.rows(in: NSRect(x: 0, y: point.y + offset, width: 1, height: 0)).first }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let row = row(at: point) else { return super.mouseDown(with: event) }
        if content.lines[row].kind == .fold { onOpenFold?(row) }
        else if point.x >= bounds.maxX - boxColumn, box?(row) != nil { onToggleBox?(row, event.modifierFlags.contains(.option)) }
        else { super.mouseDown(with: event) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseMoved(with event: NSEvent) { hoveredRow = box == nil ? nil : row(at: convert(event.locationInWindow, from: nil)) }
    override func mouseExited(with event: NSEvent) { hoveredRow = nil }
}
