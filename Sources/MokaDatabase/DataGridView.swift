import AppKit
import MokaCore

/// One cell as the grid draws it.
struct GridCell {
    enum Look { case normal, modified, added, deleted }
    var text: String
    /// NULL, DEFAULT: drawn quieter and slanted, so they are not taken for text.
    var dim = false
    var look = Look.normal
}

/// A table of text cells with a header and a row gutter, drawn by hand: only the cells on screen cost anything, so a
/// result with hundreds of columns scrolls like one with three. (`NSTableView` makes a view for every column of a row.)
///
/// It knows nothing about results: `ResultsGridView` says what is in each cell and what a click means.
@MainActor
final class DataGridView: NSView {
    struct Column: Equatable {
        var id: String
        var title: String
        var detail: String?
        var width: CGFloat
        /// The field of the result it shows (or the record, transposed).
        var source: Int
        var alignsRight = false
    }

    // Content
    private(set) var columns: [Column] = []
    private(set) var rowCount = 0
    var cell: (Int, Int) -> GridCell = { _, _ in GridCell(text: "") }
    var rowLabel: (Int) -> GridCell = { GridCell(text: String($0 + 1)) }
    /// The arrow in a header, and its place when several columns sort.
    var sortMark: (Int) -> (ascending: Bool, place: Int?)? = { _ in nil }
    var font: NSFont = UI.Font.monoUI(12) { didSet { body.lines = [:]; metricsChanged() } }
    var gutterTitle = "" { didSet { header.needsDisplay = true } }
    var gutterWidth: CGFloat = 44 { didSet { if gutterWidth != oldValue { needsLayout = true } } }
    var gutterAlignsRight = true

    // What the user does
    var onSort: ((_ col: Int, _ adding: Bool) -> Void)?
    /// The user resized or moved columns.
    var onColumnsArranged: (() -> Void)?
    var onSelectionChange: (() -> Void)?
    /// Enter, a double-click, or typing on a cell (then `typed` is the first character).
    var onOpen: ((GridCellID, _ typed: String?) -> Void)?
    var onCommit: ((GridCellID, _ text: String, _ initial: String, _ touched: Bool) -> Void)?
    var onCopy: (() -> Void)?
    var onPaste: (() -> Void)?
    /// Keys with a command (⌘N, ⌘⌫, ⌘D); true when used.
    var onCommandKey: ((NSEvent) -> Bool)?
    var onCommandClick: ((GridCellID) -> Bool)?
    var cellMenu: ((GridCellID?) -> NSMenu?)?
    var headerMenu: ((Int) -> NSMenu?)?
    var bestWidth: ((Int) -> CGFloat)?

    private(set) var selection = GridSelection()
    fileprivate(set) var rowHeight: CGFloat = 24
    static let headerHeight: CGFloat = 26
    /// Where each column starts, and the end of the last one.
    fileprivate private(set) var edges: [CGFloat] = [0]

    private let scroll = NSScrollView()
    fileprivate let body = GridBody()
    private let header = GridHeader()
    private let gutter = GridGutter()

    override init(frame: NSRect) {
        super.init(frame: frame)
        body.grid = self; header.grid = self; gutter.grid = self
        // Views draw outside their bounds unless told otherwise, and the area to redraw may be larger than the view.
        for v in [body, header, gutter] as [NSView] { v.clipsToBounds = true }
        scroll.documentView = body
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = DBChrome.editor
        addSubview(scroll); addSubview(gutter); addSubview(header)
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(themeChanged), name: ThemeRegistry.didChange, object: nil)
        metricsChanged()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    // MARK: Content

    func show(columns new: [Column], rows: Int) {
        columns = new
        rowCount = rows
        rebuildEdges()
        selection.clip(to: size)
        reload()
    }

    func setRowCount(_ n: Int) {
        rowCount = n
        selection.clip(to: size)
        sizeBody()
        reload()
    }

    /// Draws the cells again (their values changed).
    func reload() {
        body.needsDisplay = true
        header.needsDisplay = true
        gutter.needsDisplay = true
    }

    var size: (rows: Int, cols: Int) { (rowCount, columns.count) }

    private func rebuildEdges() {
        edges = [0]
        edges.reserveCapacity(columns.count + 1)
        for c in columns { edges.append(edges[edges.count - 1] + c.width) }
        sizeBody()
    }

    private func sizeBody() {
        header.isHidden = columns.isEmpty
        gutter.isHidden = columns.isEmpty
        let room = scroll.contentSize
        body.setFrameSize(NSSize(width: max(edges[edges.count - 1], room.width), height: max(CGFloat(rowCount) * rowHeight, room.height)))
    }

    private func metricsChanged() {
        rowHeight = max(24, ceil(font.ascender - font.descender + font.leading) + 8)
        sizeBody()
        reload()
    }

    @objc private func themeChanged() { body.lines = [:]; reload() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); themeChanged() }

    override func layout() {
        super.layout()
        let h = columns.isEmpty ? 0 : Self.headerHeight, g = columns.isEmpty ? 0 : gutterWidth
        header.frame = NSRect(x: 0, y: 0, width: bounds.width, height: h)
        gutter.frame = NSRect(x: 0, y: h, width: g, height: max(0, bounds.height - h))
        scroll.frame = NSRect(x: g, y: h, width: max(0, bounds.width - g), height: max(0, bounds.height - h))
        sizeBody()
    }

    @objc private func scrolled() { header.needsDisplay = true; gutter.needsDisplay = true }

    var scrollOffset: NSPoint {
        get { scroll.contentView.bounds.origin }
        set {
            layoutSubtreeIfNeeded()
            let far = NSPoint(x: max(0, body.frame.width - scroll.contentSize.width), y: max(0, body.frame.height - scroll.contentSize.height))
            scroll.contentView.scroll(to: NSPoint(x: min(max(0, newValue.x), far.x), y: min(max(0, newValue.y), far.y)))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    // MARK: Geometry

    /// The column at `x` (in the body), or nil past the last one.
    func column(at x: CGFloat) -> Int? {
        guard x >= 0, let last = edges.last, x < last else { return nil }
        var lo = 0, hi = columns.count
        while lo + 1 < hi { let mid = (lo + hi) / 2; if edges[mid] <= x { lo = mid } else { hi = mid } }
        return lo
    }
    func columnRange(in r: NSRect) -> Range<Int> {
        guard !columns.isEmpty, let first = column(at: max(0, r.minX)) else { return 0..<0 }
        return first..<((column(at: r.maxX) ?? columns.count - 1) + 1)
    }
    func rowRange(in r: NSRect) -> Range<Int> {
        let first = max(0, Int(r.minY / rowHeight))
        return first..<max(first, min(rowCount, Int(ceil(r.maxY / rowHeight))))
    }
    func frame(of c: GridCellID) -> NSRect {
        guard columns.indices.contains(c.col) else { return .zero }
        return NSRect(x: edges[c.col], y: CGFloat(c.row) * rowHeight, width: columns[c.col].width, height: rowHeight)
    }
    func cell(at p: NSPoint) -> GridCellID? {
        let row = Int(p.y / rowHeight)
        guard p.y >= 0, row < rowCount, let col = column(at: p.x) else { return nil }
        return GridCellID(row: row, col: col)
    }
    /// The nearest cell, for a drag that left the grid.
    fileprivate func nearestCell(to p: NSPoint) -> GridCellID? {
        guard rowCount > 0, !columns.isEmpty else { return nil }
        return GridCellID(row: min(max(Int(p.y / rowHeight), 0), rowCount - 1), col: p.x < 0 ? 0 : column(at: p.x) ?? columns.count - 1)
    }
    fileprivate var offset: NSPoint { scroll.contentView.bounds.origin }

    // MARK: Selection

    func select(_ change: (inout GridSelection) -> Void, reveal: Bool = true) {
        let before = selection
        change(&selection)
        selection.clip(to: size)
        guard selection != before else { return }
        if reveal, let f = selection.focus { scrollToCell(f) }
        reload()
        onSelectionChange?()
        NSAccessibility.post(element: body, notification: .selectedCellsChanged)
    }
    func scrollToCell(_ c: GridCellID) {
        layoutSubtreeIfNeeded()
        body.scrollToVisible(frame(of: c))
    }
    func focusBody() { window?.makeFirstResponder(body) }
    var bodyHasFocus: Bool { window?.firstResponder === body }
    var bodyForTesting: NSView { body }
    var headerForTesting: NSView { header }

    // MARK: Typing in a cell

    private var field: NSTextField?
    private(set) var editing: GridCellID?
    private var initial = ""
    private var touched = false
    private var ending = false
    var isEditing: Bool { editing != nil }
    var editorForTesting: NSTextField? { field }

    /// Opens a cell for typing. `typed` replaces the text, as in a spreadsheet.
    func beginEditing(_ c: GridCellID, text: String, typed: String? = nil) {
        endEditing(keep: true)
        select { $0.select(c) }
        scrollToCell(c)
        let f = NSTextField(frame: frame(of: c))
        f.isBordered = false
        f.focusRingType = .none
        f.drawsBackground = true
        f.backgroundColor = DBChrome.editor
        f.textColor = DBChrome.text
        f.font = font
        f.cell?.usesSingleLineMode = true
        f.cell?.isScrollable = true
        f.stringValue = text
        f.delegate = self
        f.wantsLayer = true
        f.layer?.borderWidth = 1.5
        f.layer?.borderColor = ChromeTheme.current(for: self).accent.cgColor
        f.setAccessibilityLabel(columns[c.col].title)
        body.addSubview(f)
        field = f
        editing = c
        initial = text
        touched = false
        window?.makeFirstResponder(f)
        if let typed, let editor = f.currentEditor() {
            editor.string = typed
            editor.selectedRange = NSRange(location: (typed as NSString).length, length: 0)
            touched = true
        } else { f.currentEditor()?.selectAll(nil) }
    }

    /// Closes the open cell, taking or dropping what was typed.
    func endEditing(keep: Bool) {
        guard let c = editing, let f = field, !ending else { return }
        ending = true
        defer { ending = false }
        let hadFocus = f.currentEditor() != nil
        if hadFocus { f.validateEditing() }
        let text = f.stringValue
        editing = nil
        field = nil
        if hadFocus { focusBody() }
        f.removeFromSuperview()
        if keep { onCommit?(c, text, initial, touched) }
        reload()
    }

    // MARK: Columns

    fileprivate func resize(_ col: Int, to width: CGFloat) {
        guard columns.indices.contains(col) else { return }
        columns[col].width = min(max(width, 36), 2000)
        rebuildEdges()
        reload()
    }
    func fit(_ col: Int) {
        guard let w = bestWidth?(col) else { return }
        resize(col, to: w)
        onColumnsArranged?()
    }
    func moveColumn(_ from: Int, to gap: Int) {
        guard columns.indices.contains(from), gap != from, gap != from + 1 else { return }
        endEditing(keep: true)
        let c = columns.remove(at: from)
        columns.insert(c, at: min(gap > from ? gap - 1 : gap, columns.count))
        rebuildEdges()
        select({ $0.clear() }, reveal: false)
        reload()
        onColumnsArranged?()
    }
    func resizeForTesting(_ col: Int, to width: CGFloat) { resize(col, to: width); onColumnsArranged?() }
}

extension DataGridView: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) { touched = true }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.cancelOperation(_:)): endEditing(keep: false)
        case #selector(NSResponder.insertNewline(_:)): endEditing(keep: true)
        case #selector(NSResponder.insertTab(_:)): endEditing(keep: true); select { $0.step(backwards: false, in: size) }
        case #selector(NSResponder.insertBacktab(_:)): endEditing(keep: true); select { $0.step(backwards: true, in: size) }
        default: return false
        }
        return true
    }
    /// The focus went elsewhere: what was typed is kept.
    func controlTextDidEndEditing(_ obj: Notification) { endEditing(keep: true) }
}

// MARK: - Body

@MainActor
fileprivate final class GridBody: NSView, NSMenuItemValidation {
    weak var grid: DataGridView!
    /// Text already laid out, by what it says and how it looks.
    struct LineKey: Hashable { var text: String; var style: Int; var width: Int }
    var lines: [LineKey: CTLine] = [:]

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }

    // MARK: Drawing

    private func line(_ c: GridCell, width: CGFloat, _ t: ChromeTheme) -> CTLine {
        // No more text than can fit is ever looked at, however long the value is.
        let most = max(4, Int(width / max(3, grid.font.pointSize * 0.45)) + 2)
        var shown = String(c.text.prefix(most))
        let cut = shown.utf8.count < c.text.utf8.count
        if shown.utf8.contains(where: { $0 < 32 }) {
            shown = String(shown.map { $0.isNewline ? "⏎" : $0 == "\t" ? "⇥" : $0 })
        }
        if cut { shown += "…" }
        let style: Int
        switch c.look { case .normal: style = 0; case .modified: style = 2; case .added: style = 4; case .deleted: style = 6 }
        let key = LineKey(text: shown, style: style + (c.dim ? 1 : 0), width: Int(width))
        if let l = lines[key] { return l }
        var ink = c.dim ? t.mutedText : t.text
        switch c.look {
        case .normal: break
        case .modified: ink = t.lagoon
        case .added: ink = t.meadow
        case .deleted: ink = t.poppy
        }
        var attrs: [NSAttributedString.Key: Any] = [.font: grid.font, .foregroundColor: ink.usingColorSpace(.sRGB)?.cgColor ?? ink.cgColor]
        attrs[NSAttributedString.Key(kCTForegroundColorAttributeName as String)] = attrs.removeValue(forKey: .foregroundColor)
        let full = CTLineCreateWithAttributedString(NSAttributedString(string: shown, attributes: attrs))
        let dots = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attrs))
        let l = CTLineCreateTruncatedLine(full, Double(width), .end, dots) ?? full
        if lines.count > 6000 { lines.removeAll(keepingCapacity: true) }
        lines[key] = l
        return l
    }

    func drawText(_ c: GridCell, in r: NSRect, right: Bool, _ t: ChromeTheme, in ctx: CGContext) {
        guard !c.text.isEmpty else { return }
        let room = r.insetBy(dx: 6, dy: 0)
        guard room.width > 4 else { return }
        let l = line(c, width: room.width, t)
        let w = right || c.look == .deleted ? CGFloat(CTLineGetTypographicBounds(l, nil, nil, nil)) : 0
        let x = right ? max(room.minX, room.maxX - w) : room.minX
        let base = r.minY + (r.height + grid.font.capHeight) / 2
        ctx.saveGState()
        // Text is drawn upwards; NULL and DEFAULT are slanted.
        ctx.textMatrix = CGAffineTransform(a: 1, b: 0, c: c.dim ? 0.2 : 0, d: -1, tx: 0, ty: 0)
        ctx.textPosition = CGPoint(x: x, y: base)
        CTLineDraw(l, ctx)
        ctx.restoreGState()
        if c.look == .deleted {
            t.poppy.setFill()
            NSRect(x: x, y: (r.midY).rounded(), width: w, height: 1).fill()
        }
    }

    static func wash(_ look: GridCell.Look, _ t: ChromeTheme) -> NSColor? {
        switch look {
        case .normal: return nil
        case .modified: return t.lagoon.withAlphaComponent(0.10)
        case .added: return t.meadow.withAlphaComponent(0.12)
        case .deleted: return t.poppy.withAlphaComponent(0.12)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self), dirtyRect = dirtyRect.intersection(bounds)
        t.editor.setFill(); dirtyRect.fill()
        guard let ctx = NSGraphicsContext.current?.cgContext, !grid.columns.isEmpty else { return }
        let rows = grid.rowRange(in: dirtyRect), cols = grid.columnRange(in: dirtyRect)
        let selection = grid.selection
        for row in rows {
            for col in cols {
                let id = GridCellID(row: row, col: col), r = grid.frame(of: id)
                let c = grid.cell(row, col)
                if let w = Self.wash(c.look, t) { w.setFill(); r.fill(using: .sourceOver) }
                if selection.contains(id) { t.selectionWash.setFill(); r.fill(using: .sourceOver) }
                if grid.editing != id { drawText(c, in: r, right: grid.columns[col].alignsRight, t, in: ctx) }
            }
        }
        t.hairline.setFill()
        for row in rows { NSRect(x: dirtyRect.minX, y: CGFloat(row + 1) * grid.rowHeight - 1, width: min(dirtyRect.maxX, grid.edges.last!) - dirtyRect.minX, height: 1).fill(using: .sourceOver) }
        let bottom = min(dirtyRect.maxY, CGFloat(grid.rowCount) * grid.rowHeight)
        for col in cols { NSRect(x: grid.edges[col + 1] - 1, y: dirtyRect.minY, width: 1, height: max(0, bottom - dirtyRect.minY)).fill(using: .sourceOver) }
        if let f = selection.focus, grid.editing == nil {
            let active = window?.firstResponder === self
            (active ? t.accent : t.secondaryText).setStroke()
            let p = NSBezierPath(rect: grid.frame(of: f).insetBy(dx: 0.75, dy: 0.75))
            p.lineWidth = active ? 1.5 : 1
            p.stroke()
        }
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let c = grid.cell(at: convert(event.locationInWindow, from: nil)) else { grid.select({ $0.clear() }, reveal: false); return }
        if event.clickCount == 2 { grid.onOpen?(c, nil); return }
        if event.modifierFlags.contains(.shift) { grid.select { $0.extend(to: c) } }
        else if event.modifierFlags.contains(.command) {
            if grid.onCommandClick?(c) == true { return }
            grid.select { $0.add(c) }
        } else { grid.select { $0.select(c) } }
    }
    override func mouseDragged(with event: NSEvent) {
        autoscroll(with: event)
        if let c = grid.nearestCell(to: convert(event.locationInWindow, from: nil)) { grid.select({ $0.extend(to: c) }, reveal: false) }
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        let c = grid.cell(at: convert(event.locationInWindow, from: nil))
        window?.makeFirstResponder(self)
        if let c, !grid.selection.contains(c) { grid.select { $0.select(c) } }
        return grid.cellMenu?(c)
    }

    // MARK: Keyboard

    private var page: Int { max(1, Int((enclosingScrollView?.contentSize.height ?? 0) / grid.rowHeight) - 1) }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let extending = mods.contains(.shift), far = mods.contains(.command)
        func move(_ dr: Int, _ dc: Int) { grid.select { $0.move(rows: dr, cols: dc, extending: extending, in: grid.size) } }
        if mods.isSubset(of: [.shift, .command]) {
            switch event.keyCode {
            case 126: return move(far ? -grid.rowCount : -1, 0)
            case 125: return move(far ? grid.rowCount : 1, 0)
            case 123: return move(0, far ? -grid.columns.count : -1)
            case 124: return move(0, far ? grid.columns.count : 1)
            case 116: return move(-page, 0)
            case 121: return move(page, 0)
            case 115: return move(far ? -grid.rowCount : 0, -grid.columns.count)
            case 119: return move(far ? grid.rowCount : 0, grid.columns.count)
            default: break
            }
        }
        if mods.isSubset(of: [.shift]) {
            switch event.keyCode {
            case 48: return grid.select { $0.step(backwards: extending, in: grid.size) }
            case 36, 76: if let f = grid.selection.focus { grid.onOpen?(f, nil) }; return
            case 53: return super.keyDown(with: event)
            default: break
            }
            if let s = event.characters, let u = s.unicodeScalars.first, u.value >= 32, u.value != 127, !(0xF700...0xF8FF).contains(u.value),
               let f = grid.selection.focus {
                grid.onOpen?(f, s)
                return
            }
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        return grid.onCommandKey?(event) == true || super.performKeyEquivalent(with: event)
    }

    @objc func copy(_ sender: Any?) { grid.onCopy?() }
    @objc func paste(_ sender: Any?) { grid.onPaste?() }
    override func selectAll(_ sender: Any?) {
        guard grid.rowCount > 0 else { return }
        grid.select({ $0.selectRows(0, grid.rowCount - 1, lastCol: grid.columns.count - 1) }, reveal: false)
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(copy(_:)) || item.action == #selector(selectAll(_:)) { return grid.rowCount > 0 }
        if item.action == #selector(paste(_:)) { return grid.onPaste != nil && grid.selection.focus != nil }
        return true
    }

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .table }
    override func accessibilityLabel() -> String? { "Results" }
    override func accessibilityRowCount() -> Int { grid.rowCount }
    override func accessibilityColumnCount() -> Int { grid.columns.count }
    private func element(_ c: GridCellID) -> NSAccessibilityElement {
        let e = NSAccessibilityElement()
        e.setAccessibilityRole(.cell)
        e.setAccessibilityParent(self)
        e.setAccessibilityLabel(grid.columns[c.col].title)
        e.setAccessibilityValue(String(grid.cell(c.row, c.col).text.prefix(1000)))
        e.setAccessibilityRowIndexRange(NSRange(location: c.row, length: 1))
        e.setAccessibilityColumnIndexRange(NSRange(location: c.col, length: 1))
        let r = grid.frame(of: c)
        e.setAccessibilityFrameInParentSpace(NSRect(x: r.minX, y: bounds.height - r.maxY, width: r.width, height: r.height))
        return e
    }
    override func accessibilityChildren() -> [Any]? {
        let r = visibleRect
        var out: [Any] = subviews
        for row in grid.rowRange(in: r) { for col in grid.columnRange(in: r) { out.append(element(GridCellID(row: row, col: col))) } }
        return out
    }
    override func accessibilitySelectedCells() -> [Any]? { grid.selection.focus.map { [element($0)] } }
    override var accessibilityFocusedUIElement: Any? { grid.selection.focus.map(element) ?? self }
}

// MARK: - Header and gutter

@MainActor
fileprivate final class GridHeader: NSView, NSViewToolTipOwner {
    weak var grid: DataGridView!
    override var isFlipped: Bool { true }
    private enum Drag { case resize(Int, from: CGFloat, width: CGFloat), press(Int, NSPoint), move(Int, gap: Int) }
    private var drag: Drag?
    private var tracking: NSTrackingArea?

    private func x(_ p: NSPoint) -> CGFloat { p.x - grid.gutterWidth + grid.offset.x }

    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        t.panel.setFill(); bounds.fill()
        let font = UI.Font.monoUI(11.5, .medium)
        let p = NSMutableParagraphStyle(); p.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: t.secondaryText, .paragraphStyle: p]
        let shift = grid.gutterWidth - grid.offset.x
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: NSRect(x: grid.gutterWidth, y: 0, width: max(0, bounds.width - grid.gutterWidth), height: bounds.height)).addClip()
        for col in grid.columnRange(in: NSRect(x: grid.offset.x, y: 0, width: bounds.width - grid.gutterWidth, height: 1)) {
            let r = NSRect(x: grid.edges[col] + shift, y: 0, width: grid.columns[col].width, height: bounds.height)
            if grid.selection.ranges.contains(where: { $0.cols.contains(col) && $0.rows.count == grid.rowCount }) {
                t.selectionWash.setFill(); r.fill(using: .sourceOver)
            }
            var room = r.insetBy(dx: 6, dy: 0)
            if let mark = grid.sortMark(col), let arrow = FolioIconButton.glyph(mark.ascending ? "chevron.up" : "chevron.down", size: 11)?.tinted(t.accent) {
                let place = mark.place.map { "\($0)" as NSString }
                let small: [NSAttributedString.Key: Any] = [.font: UI.Font.monoUI(9, .medium), .foregroundColor: t.accent]
                let w = arrow.size.width + (place?.size(withAttributes: small).width ?? 0)
                arrow.draw(in: NSRect(x: room.maxX - w, y: (bounds.height - arrow.size.height) / 2, width: arrow.size.width, height: arrow.size.height))
                place?.draw(at: NSPoint(x: room.maxX - w + arrow.size.width, y: (bounds.height - 11) / 2), withAttributes: small)
                room.size.width = max(0, room.width - w - 4)
            }
            (grid.columns[col].title as NSString).draw(in: NSRect(x: room.minX, y: (bounds.height - 15) / 2, width: room.width, height: 15), withAttributes: attrs)
            t.hairline.setFill()
            NSRect(x: r.maxX - 1, y: 5, width: 1, height: max(0, bounds.height - 10)).fill(using: .sourceOver)
        }
        if case .move(_, let gap)? = drag {
            t.accent.setFill()
            NSRect(x: grid.edges[min(gap, grid.edges.count - 1)] + shift - 1, y: 2, width: 2, height: bounds.height - 4).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        (grid.gutterTitle as NSString).draw(in: NSRect(x: 6, y: (bounds.height - 15) / 2, width: max(0, grid.gutterWidth - 12), height: 15), withAttributes: attrs)
        t.hairline.setFill()
        NSRect(x: grid.gutterWidth - 1, y: 0, width: 1, height: bounds.height).fill(using: .sourceOver)
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill(using: .sourceOver)
    }

    /// The column whose right edge is under `p`.
    private func edge(at p: NSPoint) -> Int? {
        guard p.x > grid.gutterWidth else { return nil }
        let at = x(p)
        let near = grid.column(at: at) ?? grid.columns.count - 1
        return [near, near - 1].first { grid.columns.indices.contains($0) && abs(grid.edges[$0 + 1] - at) <= 4 }
    }
    private func column(at p: NSPoint) -> Int? { p.x < grid.gutterWidth ? nil : grid.column(at: x(p)) }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseMoved, .cursorUpdate, .mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        addTrackingArea(tracking!)
        removeAllToolTips()
        addToolTip(bounds, owner: self, userData: nil)
    }
    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        guard let c = column(at: point) else { return "" }
        let col = grid.columns[c]
        return [col.title + (col.detail.map { "  \($0)" } ?? ""), grid.onSort == nil ? nil : "Click to sort, ⇧-click to add to the sort, ⌘-click to select"]
            .compactMap { $0 }.joined(separator: "\n")
    }
    override func mouseMoved(with event: NSEvent) {
        (edge(at: convert(event.locationInWindow, from: nil)) != nil ? NSCursor.resizeLeftRight : .arrow).set()
    }
    override func cursorUpdate(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) { NSCursor.arrow.set() }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let e = edge(at: p) {
            if event.clickCount == 2 { grid.fit(e); return }
            drag = .resize(e, from: p.x, width: grid.columns[e].width)
        } else if let c = column(at: p) { drag = .press(c, p) }
        else if p.x < grid.gutterWidth { grid.body.selectAll(nil) }
    }
    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        switch drag {
        case .resize(let c, let from, let width): grid.resize(c, to: width + p.x - from)
        case .press(let c, let from): if abs(p.x - from.x) > 5 { drag = .move(c, gap: c) }
        case .move(let c, _):
            let at = x(p), over = grid.column(at: max(0, at)) ?? grid.columns.count - 1
            drag = .move(c, gap: at > (grid.edges[over] + grid.edges[over + 1]) / 2 ? over + 1 : over)
            needsDisplay = true
        case nil: break
        }
    }
    override func mouseUp(with event: NSEvent) {
        defer { drag = nil; needsDisplay = true }
        switch drag {
        case .resize: grid.onColumnsArranged?()
        case .move(let c, let gap): grid.moveColumn(c, to: gap)
        case .press(let c, _):
            if event.modifierFlags.contains(.command) || grid.onSort == nil {
                grid.select({ $0.selectColumns(c, c, lastRow: grid.rowCount - 1) }, reveal: false)
                grid.focusBody()
            } else { grid.onSort?(c, event.modifierFlags.contains(.shift)) }
        case nil: break
        }
    }
    override func menu(for event: NSEvent) -> NSMenu? { column(at: convert(event.locationInWindow, from: nil)).flatMap { grid.headerMenu?($0) } }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    override func isAccessibilityElement() -> Bool { false }
}

@MainActor
fileprivate final class GridGutter: NSView {
    weak var grid: DataGridView!
    override var isFlipped: Bool { true }
    private var from: Int?

    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        t.panel.setFill(); bounds.fill()
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let y = grid.offset.y
        for row in grid.rowRange(in: NSRect(x: 0, y: y, width: 1, height: bounds.height)) {
            let r = NSRect(x: 0, y: CGFloat(row) * grid.rowHeight - y, width: bounds.width, height: grid.rowHeight)
            var c = grid.rowLabel(row)
            if let w = GridBody.wash(c.look, t) { w.setFill(); r.fill(using: .sourceOver) }
            if grid.selection.ranges.contains(where: { $0.rows.contains(row) }) { t.selectionWash.setFill(); r.fill(using: .sourceOver) }
            else if c.look == .normal { c.dim = grid.gutterAlignsRight }
            // Row numbers are quiet but not slanted.
            if c.dim {
                let attrs: [NSAttributedString.Key: Any] = [.font: UI.Font.monoUI(11), .foregroundColor: t.mutedText]
                let s = c.text as NSString, size = s.size(withAttributes: attrs)
                s.draw(at: NSPoint(x: bounds.width - 7 - size.width, y: r.minY + (r.height - size.height) / 2), withAttributes: attrs)
            } else { grid.body.drawText(c, in: r, right: grid.gutterAlignsRight, t, in: ctx) }
            t.hairline.setFill()
            NSRect(x: 0, y: r.maxY - 1, width: r.width, height: 1).fill(using: .sourceOver)
        }
        t.hairline.setFill()
        NSRect(x: bounds.width - 1, y: 0, width: 1, height: bounds.height).fill(using: .sourceOver)
    }

    private func row(_ event: NSEvent) -> Int? {
        guard grid.rowCount > 0 else { return nil }
        return min(max(Int((convert(event.locationInWindow, from: nil).y + grid.offset.y) / grid.rowHeight), 0), grid.rowCount - 1)
    }
    override func mouseDown(with event: NSEvent) {
        grid.focusBody()
        guard let r = row(event) else { return }
        if event.modifierFlags.contains(.shift), let a = grid.selection.anchor { from = a.row } else { from = r }
        grid.select({ $0.selectRows(from!, r, lastCol: grid.columns.count - 1, adding: event.modifierFlags.contains(.command)) }, reveal: false)
    }
    override func mouseDragged(with event: NSEvent) {
        guard let from, let r = row(event) else { return }
        grid.select({ $0.selectRows(from, r, lastCol: grid.columns.count - 1) }, reveal: false)
    }
    override func mouseUp(with event: NSEvent) { from = nil }
    override func scrollWheel(with event: NSEvent) { grid.body.enclosingScrollView?.scrollWheel(with: event) }
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let r = row(event) else { return nil }
        grid.focusBody()
        if !grid.selection.rows.contains(r) { grid.select({ $0.selectRows(r, r, lastCol: grid.columns.count - 1) }, reveal: false) }
        return grid.cellMenu?(nil)
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}
