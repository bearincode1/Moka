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
    let field = NSTextField()
    init(placeholder: String = "", symbol: String? = nil) {
        super.init(frame: .zero)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = UI.Font.ui(13)
        field.placeholderString = placeholder
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)
        var leading = leadingAnchor
        var pad: CGFloat = 8
        if let symbol, let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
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
        invalidateIntrinsicContentSize(); needsDisplay = true
    }
    func select(_ i: Int) {
        selectedIndex = items.indices.contains(i) ? i : (items.isEmpty ? -1 : 0)
        invalidateIntrinsicContentSize(); needsDisplay = true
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
        let textRect = NSRect(x: 8, y: (bounds.height - 16) / 2, width: max(0, bounds.width - 28), height: 16)
        (shownTitle as NSString).draw(in: textRect, withAttributes: attrs)
        if let chev = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 8, weight: .semibold)) {
            let tinted = chev.tinted(t.secondaryText)
            tinted.draw(in: NSRect(x: bounds.width - 18, y: (bounds.height - 8) / 2, width: 10, height: 8))
        }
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

extension NSImage {
    func tinted(_ color: NSColor) -> NSImage {
        let img = NSImage(size: size, flipped: false) { r in
            self.draw(in: r)
            color.set(); r.fill(using: .sourceAtop)
            return true
        }
        return img
    }
}

/// Results grid header: the navigation panel colour, hairlines, column names in IBM Plex Mono (they are SQL names).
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

/// Console tab strip with a close button per tab, like the editor's tabs: Instrument Sans 13, the selected tab a
/// selection-wash pill (radius 7) with ink text, the others quiet.
final class ConsoleTabBar: ThemedView {
    struct Tab { var id: UUID; var title: String }
    private(set) var tabs: [Tab] = []
    private(set) var selectedID: UUID?
    var onSelect: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?
    var onSplit: ((UUID, Bool, Bool) -> Void)?
    private var items: [UUID: TabItemView] = [:]
    var trailingView: NSView? { didSet { oldValue?.removeFromSuperview(); if let v = trailingView { addSubview(v) }; needsLayout = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        fill = { $0.editor }
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: FolioTool.tabHeaderHeight).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        ChromeTheme.current(for: self).hairline.setFill()
        NSRect(x: 0, y: isFlipped ? bounds.maxY - 1 : 0, width: bounds.width, height: 1).fill(using: .sourceOver)
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        items.values.forEach { $0.needsDisplay = true }
    }

    func tabFontForTesting(selected: Bool) -> NSFont { TabItemView.font(selected: selected) }
    var tabRadiusForTesting: CGFloat { TabItemView.radius }

    func add(_ tab: Tab) {
        tabs.append(tab)
        let v = TabItemView(title: tab.title)
        v.onSelect = { [weak self] in self?.select(tab.id, notify: true) }
        v.onClose = { [weak self] in self?.onClose?(tab.id) }
        v.onSplit = { [weak self] isVertical, move in self?.onSplit?(tab.id, isVertical, move) }
        items[tab.id] = v
        addSubview(v)
        select(tab.id, notify: false)
        needsLayout = true
    }
    func remove(_ id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs.remove(at: idx)
        items[id]?.removeFromSuperview(); items[id] = nil
        if selectedID == id { selectedID = tabs.isEmpty ? nil : tabs[min(idx, tabs.count - 1)].id }
        refreshSelection(); needsLayout = true
    }
    func setTitle(_ title: String, for id: UUID) {
        if let i = tabs.firstIndex(where: { $0.id == id }) { tabs[i].title = title }
        items[id]?.title = title; needsLayout = true
    }
    func select(_ id: UUID, notify: Bool) {
        selectedID = id
        refreshSelection()
        if notify { onSelect?(id) }
    }
    private func refreshSelection() {
        for (id, v) in items { v.isSelectedTab = id == selectedID }
        needsDisplay = true
    }
    override func layout() {
        super.layout()
        var x: CGFloat = 4
        let trailW = trailingView?.fittingSize.width ?? 0
        for tab in tabs {
            guard let v = items[tab.id] else { continue }
            let w = min(max(v.preferredWidth, 90), 220)
            v.frame = NSRect(x: x, y: 0, width: w, height: bounds.height)
            x += w
        }
        if let tv = trailingView { tv.frame = NSRect(x: bounds.width - trailW - 6, y: (bounds.height - 26) / 2, width: trailW, height: 26) }
    }
}

private final class TabItemView: NSView {
    var title: String { didSet { needsDisplay = true } }
    static var radius: CGFloat { UI.Radius.medium }
    static func font(selected: Bool) -> NSFont { UI.Font.ui(13, selected ? .semibold : .regular) }
    var isSelectedTab = false { didSet { needsDisplay = true } }
    var onSelect: (() -> Void)?
    var onClose: (() -> Void)?
    var onSplit: ((Bool, Bool) -> Void)?
    private var hovering = false { didSet { needsDisplay = true } }
    private var overClose = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(title: String) { self.title = title; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }

    var preferredWidth: CGFloat { ceil((title as NSString).size(withAttributes: [.font: Self.font(selected: true)]).width) + 52 }
    private var closeRect: NSRect { NSRect(x: bounds.width - 24, y: (bounds.height - 18) / 2, width: 18, height: 18) }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways], owner: self)
        addTrackingArea(tracking!)
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false; overClose = false }
    override func mouseMoved(with event: NSEvent) { overClose = closeRect.contains(convert(event.locationInWindow, from: nil)) }
    override func mouseDown(with event: NSEvent) {
        if closeRect.contains(convert(event.locationInWindow, from: nil)) { onClose?() } else { onSelect?() }
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        guard onSplit != nil else { return nil }
        let menu = NSMenu()
        for (index, title) in ["Split Right", "Split and Move Right", "Split Down", "Split and Move Down"].enumerated() {
            let item = menu.addItem(withTitle: title, action: #selector(splitTab(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
        }
        return menu
    }

    @objc private func splitTab(_ item: NSMenuItem) {
        onSplit?(item.tag < 2, !item.tag.isMultiple(of: 2))
    }

    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let pill = NSBezierPath(roundedRect: bounds.insetBy(dx: 2.5, dy: 5.5), xRadius: Self.radius, yRadius: Self.radius)
        if isSelectedTab { t.selectionWash.setFill(); pill.fill() }
        else if hovering { t.hoverWash.setFill(); pill.fill() }
        let p = NSMutableParagraphStyle(); p.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: Self.font(selected: isSelectedTab),
            .foregroundColor: isSelectedTab ? t.text : t.secondaryText, .paragraphStyle: p]
        (title as NSString).draw(in: NSRect(x: 12, y: (bounds.height - 15) / 2, width: max(0, bounds.width - 40), height: 15), withAttributes: attrs)
        if isSelectedTab || hovering {
            if overClose { t.hoverWash.setFill(); NSBezierPath(roundedRect: closeRect, xRadius: UI.Radius.small, yRadius: UI.Radius.small).fill() }
            if let x = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close")?.withSymbolConfiguration(.init(pointSize: 8, weight: .bold)) {
                let img = x.tinted(t.secondaryText)
                img.draw(in: NSRect(x: closeRect.midX - 4, y: closeRect.midY - 4, width: 8, height: 8))
            }
        }
    }
}
