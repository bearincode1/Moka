import AppKit
import MokaCore

/// Small Folio II building blocks local to the Database tool.
enum DBChrome {
    /// A colour that follows light/dark appearance using the ChromeTheme palette.
    static func dynamic(_ pick: @escaping (ChromeTheme) -> NSColor) -> NSColor {
        NSColor(name: nil) { ap in pick(ThemeRegistry.shared.resolvedChrome(dark: ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)) }
    }
    static let editor = dynamic { $0.editor }
    static let panel = dynamic { $0.panel }
    static let border = dynamic { $0.hairline }
    static let hover = dynamic { $0.hoverWash }
    static let gridLine = dynamic { $0.hairline }
    static let text = dynamic { $0.text }
    static let secondary = dynamic { $0.secondaryText }
    /// Connected / key colours: the theme's meadow and marigold.
    static let green = dynamic { $0.meadow }
    static let gold = dynamic { $0.marigold }
    static let lagoon = dynamic { $0.lagoon }
    static let poppy = dynamic { $0.poppy }
    static let muted = dynamic { $0.mutedText }

    /// Palette-coloured (non-template) symbol, so the tint is not overridden by FolioIconButton.
    static func coloredSymbol(_ name: String, _ color: NSColor, tip: String, pointSize: CGFloat = 13) -> NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular).applying(.init(paletteColors: [color]))
        return NSImage(systemSymbolName: name, accessibilityDescription: tip)?.withSymbolConfiguration(cfg)
    }
}

/// Rounded text box (editor fill + 1px border) around a borderless text field.
final class FlatTextBox: NSView {
    let field = InkField()
    init(placeholder: String = "", symbol: String? = nil) {
        super.init(frame: .zero)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = UI.Font.ui(13)
        OneLine.set(field)
        field.placeholderString = placeholder
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)
        var leading = leadingAnchor
        var pad: CGFloat = 8
        if let symbol, let img = FolioIconButton.glyph(symbol, size: 14) {
            let iv = NSImageView(image: img)
            iv.contentTintColor = DBChrome.secondary
            iv.translatesAutoresizingMaskIntoConstraints = false
            addSubview(iv)
            NSLayoutConstraint.activate([iv.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8), iv.centerYAnchor.constraint(equalTo: centerYAnchor),
                                         iv.widthAnchor.constraint(equalToConstant: 14)])
            leading = iv.trailingAnchor; pad = 5
        }
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: leading, constant: pad),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: UI.Control.regular),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let focused = window?.firstResponder === field.currentEditor() && field.currentEditor() != nil
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: UI.Radius.medium, yRadius: UI.Radius.medium)
        t.inputFill.setFill(); path.fill()
        (focused ? t.accent : t.inputRim).setStroke(); path.lineWidth = 1; path.stroke()
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(field) }
}

/// Borderless "title + chevron" button that pops up a menu (flat replacement for NSPopUpButton).
final class FlatMenuButton: NSButton {
    private(set) var items: [(title: String, object: Any?)] = []
    private(set) var selectedIndex = -1
    var onSelect: ((Int) -> Void)?
    /// Extra items shown after a separator below the choices (for example a checkbox option).
    var footerItems: (() -> [NSMenuItem])?
    var maxTitleWidth: CGFloat = 200
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(tip: String) {
        super.init(frame: .zero)
        isBordered = false
        toolTip = tip
        title = ""
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: UI.Control.small).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    var numberOfItems: Int { items.count }
    var selectedObject: Any? { items.indices.contains(selectedIndex) ? items[selectedIndex].object : nil }

    func setItems(_ new: [(title: String, object: Any?)]) {
        items = new
        if !items.indices.contains(selectedIndex) { selectedIndex = items.isEmpty ? -1 : 0 }
        titleChanged()
    }
    func select(_ i: Int) {
        selectedIndex = items.indices.contains(i) ? i : (items.isEmpty ? -1 : 0)
        titleChanged()
    }
    private func titleChanged() {
        invalidateIntrinsicContentSize()
        (superview as? FlowRow)?.refresh()
        needsDisplay = true
    }

    private var shownTitle: String { items.indices.contains(selectedIndex) ? items[selectedIndex].title : "" }
    private var attrs: [NSAttributedString.Key: Any] {
        let p = NSMutableParagraphStyle(); p.lineBreakMode = .byTruncatingTail
        return [.font: UI.Font.monoUI(12), .foregroundColor: isEnabled ? DBChrome.text : DBChrome.secondary, .paragraphStyle: p]
    }
    override var intrinsicContentSize: NSSize {
        let w = (shownTitle as NSString).size(withAttributes: attrs).width
        return NSSize(width: min(ceil(w), maxTitleWidth) + 32, height: 26)
    }
    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(tracking!)
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        if hovering && isEnabled { t.hoverWash.setFill(); NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 1), xRadius: UI.Radius.medium, yRadius: UI.Radius.medium).fill() }
        let font = UI.Font.monoUI(12), height = ceil(font.ascender - font.descender)
        let textRect = NSRect(x: 8, y: (bounds.height - height) / 2, width: max(0, bounds.width - 28), height: height)
        (shownTitle as NSString).draw(in: textRect, withAttributes: attrs)
        FolioIcons.drawArrow("down", right: bounds.width - 6, midY: bounds.midY, size: 12, colour: t.secondaryText)
    }
    override func mouseDown(with event: NSEvent) {
        guard isEnabled, !items.isEmpty else { return }
        let menu = NSMenu()
        for (i, it) in items.enumerated() {
            let mi = NSMenuItem(title: it.title, action: #selector(picked(_:)), keyEquivalent: "")
            mi.target = self; mi.tag = i
            mi.state = i == selectedIndex ? .on : .off
            menu.addItem(mi)
        }
        if let footer = footerItems?(), !footer.isEmpty {
            menu.addItem(.separator())
            footer.forEach(menu.addItem)
        }
        menu.popUp(positioning: menu.item(at: max(0, selectedIndex)), at: NSPoint(x: 0, y: bounds.height + 2), in: self)
    }
    @objc private func picked(_ s: NSMenuItem) {
        select(s.tag)
        onSelect?(s.tag)
    }
}

/// Results grid header: the navigation panel colour, hairlines, column names in JetBrains Mono (they are SQL names).
final class FlatHeaderCell: NSTableHeaderCell {
    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        let t = ChromeTheme.current(for: controlView)
        t.panel.setFill(); cellFrame.fill()
        t.hairline.setFill()
        let bottomY = controlView.isFlipped ? cellFrame.maxY - 1 : cellFrame.minY
        NSRect(x: cellFrame.minX, y: bottomY, width: cellFrame.width, height: 1).fill(using: .sourceOver)
        NSRect(x: cellFrame.maxX - 1, y: cellFrame.minY + 4, width: 1, height: max(0, cellFrame.height - 8)).fill(using: .sourceOver)
        let p = NSMutableParagraphStyle(); p.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [.font: UI.Font.monoUI(11.5, .medium), .foregroundColor: t.secondaryText, .paragraphStyle: p]
        let h: CGFloat = 14
        (stringValue as NSString).draw(in: NSRect(x: cellFrame.minX + 6, y: cellFrame.minY + (cellFrame.height - h) / 2, width: max(0, cellFrame.width - 12), height: h), withAttributes: attrs)
    }
}

final class FlatHeaderView: NSTableHeaderView {
    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        t.panel.setFill(); bounds.fill()
        t.hairline.setFill(); NSRect(x: 0, y: isFlipped ? bounds.maxY - 1 : 0, width: bounds.width, height: 1).fill(using: .sourceOver)
        super.draw(dirtyRect)
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}
