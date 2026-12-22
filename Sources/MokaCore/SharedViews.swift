import AppKit

// The pieces every tool window shares, so that a toolbar, a link, a list with nothing in it, a table's header or a
// floating card is the same thing everywhere.

/// Row holding toolbar items (left) and trailing items (right); a hairline below when `border`.
public final class ToolbarRow: ThemedView {
    private let hairline: Bool
    /// Lists the buttons the row has no room for; hidden while they all fit.
    private var more: FolioIconButton?
    private var tools: [NSView] = []
    private var overflowed = 0
    private let rightGroup: NSStackView

    /// `overflows`: the last buttons on the left go into a "More" menu, under their tips, while the row is too narrow.
    public init(left: [NSView], right: [NSView] = [], height: CGFloat = 36, border: Bool = false, overflows: Bool = false) {
        hairline = border
        rightGroup = NSStackView(views: right)
        super.init(frame: .zero)
        var left = left
        if overflows {
            tools = left
            let button = FolioIconButton(symbol: "ellipsis", tip: "More", target: self, action: #selector(showOverflow(_:)))
            button.isHidden = true
            more = button
            left.append(button)
        }
        let l = NSStackView(views: left), r = rightGroup
        for s in [l, r] { s.orientation = .horizontal; s.spacing = 2; s.alignment = .centerY; s.translatesAutoresizingMaskIntoConstraints = false; addSubview(s) }
        r.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: height),
            l.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            l.centerYAnchor.constraint(equalTo: centerYAnchor),
            r.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            r.centerYAnchor.constraint(equalTo: centerYAnchor),
            r.leadingAnchor.constraint(greaterThanOrEqualTo: l.trailingAnchor, constant: 8),
        ])
    }
    public required init?(coder: NSCoder) { fatalError() }

    /// The tips of the buttons that are in the "More" menu now.
    public var overflowTitles: [String] { tools.suffix(overflowed).compactMap { ($0 as? NSButton)?.toolTip } }

    public override func layout() {
        fitTools()
        super.layout()
    }

    private func fitTools() {
        guard let more else { return }
        let spacing: CGFloat = 2, room = bounds.width - 8 - 18   // the insets and the gap before the right-hand group
        let widths = tools.map(\.fittingSize.width)
        var shown = tools.count
        if widths.reduce(0, +) + spacing * CGFloat(max(0, widths.count - 1)) > room {
            var used = more.side
            shown = widths.firstIndex { used += $0 + spacing; return used > room } ?? tools.count
            // No separator right before the menu.
            while shown > 0, !(tools[shown - 1] is NSControl) { shown -= 1 }
        }
        guard tools.count - shown != overflowed else { return }
        overflowed = tools.count - shown
        for (i, tool) in tools.enumerated() { tool.isHidden = i >= shown }
        more.isHidden = overflowed == 0
        rightGroup.isHidden = overflowed > 0   // it would have no room either
    }

    @objc private func showOverflow(_ sender: NSButton) {
        let menu = NSMenu()
        for tool in tools.suffix(overflowed) {
            guard let button = tool as? NSButton else {
                if menu.numberOfItems > 0 { menu.addItem(.separator()) }
                continue
            }
            let item = NSMenuItem(title: button.toolTip ?? button.title, action: button.action, keyEquivalent: "")
            item.target = button.target
            item.image = button.image
            item.isEnabled = button.isEnabled
            menu.addItem(item)
        }
        menu.autoenablesItems = false
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 4), in: sender)
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard hairline else { return }
        ChromeTheme.current(for: self).hairline.setFill()
        NSRect(x: 0, y: isFlipped ? bounds.maxY - 1 : 0, width: bounds.width, height: 1).fill(using: .sourceOver)
    }
}

/// Space of a fixed width between two groups of a toolbar.
public final class FolioGap: NSView {
    public init(_ width: CGFloat) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: width).isActive = true
    }
    public required init?(coder: NSCoder) { fatalError() }
}

/// Plain clickable text ("Details…") in the accent colour, underlined.
public final class LinkButton: NSButton {
    private let size: CGFloat
    public init(title: String, size: CGFloat = 13, target: AnyObject?, action: Selector?) {
        self.size = size
        super.init(frame: .zero)
        isBordered = false
        self.title = title; self.target = target; self.action = action
        translatesAutoresizingMaskIntoConstraints = false
        applyStyle()
    }
    public required init?(coder: NSCoder) { fatalError() }
    public override var title: String { didSet { applyStyle() } }
    public override var isEnabled: Bool { didSet { applyStyle() } }
    private func applyStyle() {
        let t = ChromeTheme.current(for: self)
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: UI.Font.ui(size), .foregroundColor: isEnabled ? t.accent : t.mutedText,
            .underlineStyle: NSUnderlineStyle.single.rawValue])
    }
    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); applyStyle() }
    public override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); applyStyle() }
    public override func resetCursorRects() { if isEnabled { addCursorRect(bounds, cursor: .pointingHand) } }
}

/// What a list shows while it has nothing: a quiet icon, what is (not) there and what to do about it.
public final class EmptyState: NSStackView {
    private let icon = NSImageView()
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let hintLabel = NSTextField(wrappingLabelWithString: "")

    public init(symbol: String, title: String, hint: String = "", action: NSButton? = nil) {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .centerX
        spacing = 6
        translatesAutoresizingMaskIntoConstraints = false
        icon.image = FolioIconButton.glyph(symbol, size: 23)
        icon.contentTintColor = UI.dynamic { $0.mutedText }
        icon.setAccessibilityElement(false)
        titleLabel.font = UI.Font.ui(13, .medium)
        titleLabel.textColor = UI.dynamic { $0.secondaryText }
        hintLabel.font = UI.Font.ui(12)
        hintLabel.textColor = UI.dynamic { $0.mutedText }
        for l in [titleLabel, hintLabel] { l.alignment = .center; l.isSelectable = false }
        for v in [icon, titleLabel, hintLabel] + (action.map { [$0] } ?? []) as [NSView] { addArrangedSubview(v) }
        setCustomSpacing(10, after: icon)
        if action != nil { setCustomSpacing(12, after: hintLabel) }
        set(title: title, hint: hint)
    }
    public required init?(coder: NSCoder) { fatalError() }

    public var title: String { titleLabel.stringValue }
    public func set(title: String, hint: String = "") {
        titleLabel.stringValue = title
        hintLabel.stringValue = hint
        hintLabel.isHidden = hint.isEmpty
    }

    /// Puts it in the middle of `area` (a list's scroll view), inside `host`.
    public func center(in area: NSView, of host: NSView) {
        host.addSubview(self)
        NSLayoutConstraint.activate([
            centerXAnchor.constraint(equalTo: area.centerXAnchor), centerYAnchor.constraint(equalTo: area.centerYAnchor),
            widthAnchor.constraint(lessThanOrEqualTo: area.widthAnchor, constant: -32), widthAnchor.constraint(lessThanOrEqualToConstant: 360),
        ])
        // A dock dragged small clips the text instead of refusing to shrink.
        for l in [titleLabel, hintLabel] { l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
    }
    /// The list below still takes the clicks (its context menu, a drop).
    public override func hitTest(_ point: NSPoint) -> NSView? {
        let v = super.hitTest(point)
        return v is NSButton ? v : nil
    }
}

/// The card of something that floats over the window (completion, a hover, a value): the panel's colour, a hairline
/// and the large radius, with its content clipped to them.
public final class FloatingCard: NSView {
    public init(content: NSView? = nil) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = UI.Radius.large
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        layer?.masksToBounds = true
        guard let content else { return }
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        addSubview(content)
    }
    public required init?(coder: NSCoder) { fatalError() }
    public override var wantsUpdateLayer: Bool { true }
    public override func updateLayer() {
        let t = ChromeTheme.current(for: self)
        layer?.backgroundColor = t.panel.cgColor
        layer?.borderColor = t.hairline.cgColor
    }
    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

/// A table's header in the theme: the panel's colour, hairlines and quiet names.
public final class ThemedHeaderCell: NSTableHeaderCell {
    public override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        let t = ChromeTheme.current(for: controlView)
        let p = NSMutableParagraphStyle(); p.lineBreakMode = .byTruncatingTail; p.alignment = alignment
        let font = UI.Font.ui(11, .medium)
        let h = ceil(font.ascender - font.descender)
        (stringValue as NSString).draw(in: NSRect(x: cellFrame.minX + 6, y: cellFrame.minY + (cellFrame.height - h) / 2,
                                                  width: max(0, cellFrame.width - 12), height: h),
                                       withAttributes: [.font: font, .foregroundColor: t.secondaryText, .paragraphStyle: p])
        t.hairline.setFill()
        NSRect(x: cellFrame.maxX - 1, y: cellFrame.minY + 5, width: 1, height: max(0, cellFrame.height - 10)).fill(using: .sourceOver)
    }
}

public final class ThemedTableHeader: NSTableHeaderView {
    private var fill: (ChromeTheme) -> NSColor = { $0.panel }

    /// Gives `table` a themed header; its columns must have been added.
    public static func install(on table: NSTableView, fill: @escaping (ChromeTheme) -> NSColor = { $0.panel }) {
        for c in table.tableColumns where !(c.headerCell is ThemedHeaderCell) {
            let cell = ThemedHeaderCell(textCell: c.title)
            cell.alignment = c.headerCell.alignment
            c.headerCell = cell
        }
        let header = ThemedTableHeader(frame: NSRect(x: 0, y: 0, width: table.frame.width, height: UI.Control.small))
        header.fill = fill
        table.headerView = header
        table.cornerView = nil
    }
    public override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        fill(t).setFill(); bounds.fill()
        // The cells only: the system's header paints its own grey under them.
        if let table = tableView {
            for (i, column) in table.tableColumns.enumerated() where !column.isHidden {
                let r = headerRect(ofColumn: i)
                if r.intersects(dirtyRect) { column.headerCell.draw(withFrame: r, in: self) }
            }
        }
        t.hairline.setFill(); NSRect(x: 0, y: isFlipped ? bounds.maxY - 1 : 0, width: bounds.width, height: 1).fill(using: .sourceOver)
    }
    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

/// A window that shows text to read and copy (an HTTP response, a branch comparison), in the theme's document colours.
@MainActor public final class ReadingWindow: NSWindow {
    public let textView = NSTextView()

    public init(title: String, text: String, font: NSFont, size: NSSize) {
        super.init(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable, .miniaturizable],
                   backing: .buffered, defer: false)
        self.title = title
        isReleasedWhenClosed = false
        titlebarAppearsTransparent = true
        backgroundColor = UI.dynamic { $0.panel }
        minSize = NSSize(width: 360, height: 220)
        textView.isEditable = false
        textView.drawsBackground = false
        textView.font = font
        textView.textColor = UI.text
        textView.string = text
        textView.textContainerInset = NSSize(width: 12, height: 12)
        textView.autoresizingMask = [.width]
        textView.isVerticallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = textView
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let root = ThemedView()
        root.fill = { $0.document }
        root.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.topAnchor), scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
        ])
        contentView = root
    }
}

/// Views side by side at their own sizes, going on to the next line when they don't fit; hidden ones take no room.
@MainActor public final class FlowRow: NSView {
    private let spacing: CGFloat
    private var views: [NSView] = []
    private var laidOutWidth: CGFloat = 0

    public init(spacing: CGFloat) {
        self.spacing = spacing
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
    }
    public required init?(coder: NSCoder) { fatalError() }

    public func setViews(_ new: [NSView]) {
        views.forEach { $0.removeFromSuperview() }
        views = new
        for v in new { v.translatesAutoresizingMaskIntoConstraints = true; addSubview(v) }
        invalidateIntrinsicContentSize()
    }

    public override var isFlipped: Bool { true }
    public override func layout() {
        super.layout()
        place(width: bounds.width) { $0.frame = $1 }
        if laidOutWidth != bounds.width { laidOutWidth = bounds.width; invalidateIntrinsicContentSize() }
    }
    public override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: place(width: laidOutWidth > 0 ? laidOutWidth : .greatestFiniteMagnitude) { _, _ in })
    }

    /// To call after a view was shown, hidden or changed its size.
    public func refresh() { needsLayout = true; invalidateIntrinsicContentSize() }

    /// Hands every visible view its frame, centred in its line, and returns the height they take.
    @discardableResult private func place(width: CGFloat, _ body: (NSView, NSRect) -> Void) -> CGFloat {
        var x: CGFloat = 0, y: CGFloat = 0, line: [(view: NSView, x: CGFloat, size: NSSize)] = []
        func endLine() -> CGFloat {
            let height = line.map(\.size.height).max() ?? 0
            for v in line { body(v.view, NSRect(origin: NSPoint(x: v.x, y: y + ((height - v.size.height) / 2).rounded()), size: v.size)) }
            line = []
            return height
        }
        for v in views where !v.isHidden {
            let size = v.fittingSize
            if x > 0, x + size.width > width { y += endLine() + spacing; x = 0 }
            line.append((v, x, size))
            x += size.width + spacing
        }
        return y + endLine()
    }
}

public extension NSImage {
    /// A copy of a mask (a Folio icon, a template symbol) filled with `color`.
    func tinted(_ color: NSColor) -> NSImage {
        NSImage(size: size, flipped: false) { r in
            self.draw(in: r)
            color.setFill()
            r.fill(using: .sourceIn)
            return true
        }
    }
}
