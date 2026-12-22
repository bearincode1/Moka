import AppKit
import MokaCodeReview
import MokaCore

// The Workflows look, Folio II: one radius scale (controls 7, documents 12), Inter semibold headings, Inter
// labels, JetBrains Mono for keys and times, the selection wash with accent ink, documents on a raised card with a
// hairline. Every theme shares it; only the colours change.

/// Sizes, fonts and colours shared by the Workflows views. Fonts are read when a view is built, like the rest of the IDE.
@MainActor enum WF {
    // MARK: Radii and sizes

    /// Documents and cards inside the panel.
    static var cardRadius: CGFloat { UI.Radius.large }
    /// Buttons, fields, tabs and selected rows.
    static var controlRadius: CGFloat { UI.Radius.medium }
    /// Chips, tags and the status stamp.
    static var smallRadius: CGFloat { UI.Radius.small }
    static let controlHeight: CGFloat = 30
    static let fieldHeight: CGFloat = 30
    /// The primary and secondary actions of a document's footer.
    static let actionHeight: CGFloat = 36

    // MARK: Fonts

    /// Titles: Inter semibold.
    static func heading(_ size: CGFloat = 22) -> NSFont { UI.Font.heading(size) }
    /// Interface text; the family runs a little small, so it gets half a point more.
    static func text(_ size: CGFloat = 13, _ weight: NSFont.Weight = .regular) -> NSFont { UI.Font.ui(size + 0.5, weight) }
    /// Hashes, branches, counts and times.
    static func mono(_ size: CGFloat = 12, _ weight: NSFont.Weight = .regular) -> NSFont { UI.Font.monoUI(size, weight) }

    // MARK: Colours

    /// Faint filled controls (chips, the switch track).
    static let fill = UI.dynamic { $0.fill }
    /// The hovered row or control.
    static let fillStrong = UI.dynamic { $0.hoverWash }
    /// 1-px lines around cards and fields, and separators.
    static let rim = UI.dynamic { $0.hairline }
    /// The rim as a `ThemedView` fill (a concrete colour per theme).
    static var rimFill: (ChromeTheme) -> NSColor { { $0.hairline } }
    /// Field backgrounds.
    static let field = UI.dynamic { $0.inputFill }
    /// The selected row, tab or card.
    static let selection = UI.dynamic { $0.selectionWash }
    /// Text on a primary button.
    static let primaryText = UI.dynamic { $0.actionText }
    /// Fill of a primary button.
    static let primaryFill = UI.dynamic { $0.action }
    /// Timeline rails: between steps not reached yet, and behind the steps that are done.
    static let rail = UI.dynamic { $0.hairline }
    static let railDone = UI.dynamic { $0.meadow.withAlphaComponent(0.6) }

    /// A colour resolved for a view's appearance (layers and translucent copies need a concrete colour).
    static func resolve(_ color: NSColor, for view: NSView) -> NSColor {
        var resolved = color
        view.effectiveAppearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.sRGB) ?? color }
        return resolved
    }

    /// A Folio line icon (`FolioIcons`) or else an SF Symbol, tinted with `color` (resolved for `view`).
    static func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight = .semibold, color: NSColor,
                       for view: NSView) -> NSImage? {
        let tint = resolve(color, for: view)
        if let folio = FolioIcons.image(name, size: size + 3) { return tinted(folio, tint) }
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
            .applying(.init(paletteColors: [tint]))
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
    }

    /// A template image filled with `color` (Folio icons are masks).
    static func tinted(_ image: NSImage, _ color: NSColor) -> NSImage {
        image.tinted(color)
    }
}

// MARK: - Status badge

/// A round, tinted badge: a symbol on a soft disc of its colour; a dashed ring for "not yet"; a turning arc while the
/// work runs (still under Reduce Motion).
@MainActor final class StateBadge: NSView {
    struct Look: Equatable {
        var symbol: String?
        var tint: NSColor
        var spinning = false
        /// A pending node: a quiet ring with nothing inside.
        var ring = false
    }

    var look: Look { didSet { if look != oldValue { refresh() } } }
    let diameter: CGFloat
    private let arc = CAShapeLayer()

    init(diameter: CGFloat = 26, look: Look = Look(symbol: nil, tint: RV.dim, ring: true)) {
        self.diameter = diameter
        self.look = look
        super.init(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        widthAnchor.constraint(equalToConstant: diameter).isActive = true
        heightAnchor.constraint(equalToConstant: diameter).isActive = true
        arc.fillColor = nil
        arc.lineWidth = max(1.8, diameter / 13)
        arc.lineCap = .round
        layer?.addSublayer(arc)
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: diameter, height: diameter) }

    override func layout() {
        super.layout()
        arc.frame = bounds
        let inset = diameter * 0.27
        let r = bounds.insetBy(dx: inset, dy: inset)
        arc.path = CGPath(ellipseIn: r, transform: nil)
        arc.strokeEnd = 0.7
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); refresh() }

    private func refresh() {
        arc.strokeColor = WF.resolve(look.tint, for: self).cgColor
        arc.isHidden = !look.spinning
        let animate = look.spinning && window != nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animate, arc.animation(forKey: "spin") == nil {
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 0
            spin.toValue = -2 * Double.pi
            spin.duration = 1.1
            spin.repeatCount = .infinity
            arc.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            arc.add(spin, forKey: "spin")
        } else if !animate {
            arc.removeAnimation(forKey: "spin")
        }
        needsLayout = true
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let disc = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5))
        let tint = WF.resolve(look.tint, for: self)
        if look.ring {
            WF.resolve(WF.fill, for: self).setFill()
            disc.fill()
            let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: diameter * 0.3, dy: diameter * 0.3))
            tint.withAlphaComponent(0.8).setStroke()
            ring.lineWidth = 1.5
            ring.stroke()
            return
        }
        tint.withAlphaComponent(tint.alphaComponent * 0.2).setFill()
        disc.fill()
        guard let name = look.symbol, let image = WF.symbol(name, size: diameter * 0.46, color: tint, for: self) else { return }
        let size = image.size
        image.draw(in: NSRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                              width: size.width, height: size.height))
    }
}

// MARK: - Tabs

/// Tabs as Folio pills: the chosen one on the selection wash in accent ink, the others quiet, a hover wash under the
/// pointer. Each tab may lead with an icon (a Folio icon name, else an SF Symbol).
@MainActor final class PillTabBar: NSView {
    var onSelect: ((Int) -> Void)?
    private(set) var selectedIndex = 0
    private var segments: [PillSegment] = []
    private let stack = NSStackView()
    static let height: CGFloat = 32

    init(titles: [String], symbols: [String?] = []) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(equalToConstant: Self.height),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setAccessibilityRole(.tabGroup)
        for (i, title) in titles.enumerated() {
            let segment = PillSegment(title: title, symbol: i < symbols.count ? symbols[i] : nil)
            segment.target = self
            segment.action = #selector(tapped(_:))
            segment.tag = i
            segments.append(segment)
            stack.addArrangedSubview(segment)
        }
        select(0, notify: false)
    }
    required init?(coder: NSCoder) { fatalError() }

    var titles: [String] { segments.map(\.label) }

    func select(_ i: Int, notify: Bool = true) {
        selectedIndex = i
        for (j, s) in segments.enumerated() { s.isChosen = j == i }
        if notify { onSelect?(i) }
    }

    /// Renames a tab ("Files · 3").
    func setTitle(_ title: String, at i: Int) {
        guard segments.indices.contains(i) else { return }
        segments[i].label = title
    }

    @objc private func tapped(_ sender: NSButton) { select(sender.tag) }
}

/// One tab of a `PillTabBar`.
@MainActor final class PillSegment: NSButton {
    var label: String { didSet { invalidateIntrinsicContentSize(); setAccessibilityLabel(label); needsDisplay = true } }
    var isChosen = false { didSet { setAccessibilityValue(isChosen ? 1 : 0); needsDisplay = true } }
    private let symbol: String?
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?
    private static let iconSize: CGFloat = 13

    init(title: String, symbol: String?) {
        label = title
        self.symbol = symbol
        super.init(frame: .zero)
        isBordered = false
        self.title = ""
        setButtonType(.momentaryChange)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(title)
        // Below a split view's holding priority: a narrow pane shortens its tabs rather than squeezing its neighbour.
        setContentCompressionResistancePriority(.init(230), for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError() }

    private var iconWidth: CGFloat {
        guard let symbol, let image = WF.symbol(symbol, size: Self.iconSize, weight: .medium, color: UI.text, for: self)
        else { return 0 }
        return ceil(image.size.width) + 7
    }

    private var labelFont: NSFont { UI.Font.ui(14, isChosen ? .semibold : .medium) }

    override var intrinsicContentSize: NSSize {
        let w = (label as NSString).size(withAttributes: [.font: UI.Font.ui(14, .semibold)]).width
        return NSSize(width: ceil(w) + 26 + iconWidth, height: PillTabBar.height)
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
        let path = NSBezierPath(roundedRect: bounds, xRadius: WF.controlRadius, yRadius: WF.controlRadius)
        if isChosen {
            t.selectionWash.setFill()
            path.fill()
        } else if hovering {
            t.hoverWash.setFill()
            path.fill()
        }
        let color = isChosen ? t.accent : t.secondaryText
        let attrs: [NSAttributedString.Key: Any] = [.font: labelFont, .foregroundColor: color]
        let size = (label as NSString).size(withAttributes: attrs)
        let image = symbol.flatMap { WF.symbol($0, size: Self.iconSize, weight: .medium, color: color, for: self) }
        // Too narrow for the icon and the label: the label alone.
        let showIcon = image != nil && bounds.width >= size.width + 16 + ceil(image!.size.width) + 7
        let iconWidth = showIcon ? ceil(image!.size.width) + 7 : 0
        var x = max(8, (bounds.width - size.width - iconWidth) / 2)
        if showIcon, let image {
            image.draw(in: NSRect(x: x, y: (bounds.height - image.size.height) / 2, width: image.size.width, height: image.size.height))
            x += iconWidth
        }
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        var clipped = attrs
        clipped[.paragraphStyle] = p
        (label as NSString).draw(in: NSRect(x: x, y: (bounds.height - size.height) / 2, width: bounds.width - x - 6, height: size.height),
                                 withAttributes: clipped)
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

// MARK: - Card

/// A rounded surface with a 1-px rim: the step detail, input rows, waiting notes.
@MainActor final class WFCard: ThemedView {
    init(fill: @escaping (ChromeTheme) -> NSColor = { $0.editor }, radius: CGFloat? = nil) {
        super.init(frame: .zero)
        self.fill = fill
        cornerRadius = radius ?? WF.cardRadius
        layer?.borderWidth = 1
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        layer?.borderColor = WF.resolve(WF.rim, for: self).cgColor
    }
}

// MARK: - Chip

/// Metadata on a soft rounded fill, with an optional leading symbol: "4 steps", "⎇ branch @ base".
@MainActor final class ChipView: NSView {
    let label: NSTextField
    private let icon = NSImageView()
    private let symbol: String?

    init(_ label: NSTextField, symbol: String? = nil) {
        self.label = label
        self.symbol = symbol
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        let views: [NSView] = symbol == nil ? [label] : [icon, label]
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.spacing = 5
        stack.alignment = .centerY
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 9, bottom: 4, right: 9)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }

    private func refresh() {
        if let symbol { icon.image = WF.symbol(symbol, size: 10.5, weight: .medium, color: RV.secondary, for: self) }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        WF.resolve(WF.fill, for: self).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: WF.smallRadius, yRadius: WF.smallRadius).fill()
    }
}

// MARK: - Button

/// The Workflows button, Folio II: primary is the theme's action fill with its label colour; secondary is the document
/// fill with a hairline rim and ink text. Radius 7, an optional leading icon (Folio name or SF Symbol), 30 pt high
/// (26 small, or `height` when given: 36 for a document's actions). Takes `FlatButton`'s arguments.
@MainActor final class WorkflowButton: NSButton {
    typealias Style = FlatButton.Style
    typealias Size = FlatButton.Size

    var style: Style { didSet { font = Self.font(style, size, height); needsDisplay = true } }
    let size: Size
    /// Icon drawn before the title (alone when the title is empty).
    var symbol: String? { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    override var title: String { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?
    private let height: CGFloat

    init(title: String, symbol: String? = nil, style: Style = .secondary, size: Size = .regular, height: CGFloat? = nil,
         target: AnyObject?, action: Selector?) {
        self.style = style
        self.size = size
        self.symbol = symbol
        self.height = height ?? (size == .small ? 26 : WF.controlHeight)
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        self.target = target
        self.action = action
        font = Self.font(style, size, self.height)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: self.height).isActive = true
        // Low: a button stretched to a column's width (Add input) must not pull the column, and its pane, narrow.
        setContentHuggingPriority(.init(200), for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError() }

    private static func font(_ style: Style, _ size: Size, _ height: CGFloat) -> NSFont {
        if height >= WF.actionHeight { return UI.Font.ui(14, .semibold) }
        return WF.text(size == .small ? 12 : 13, style == .primary ? .semibold : .medium)
    }

    private var iconSize: CGFloat { height >= WF.actionHeight ? 14 : size == .small ? 11 : 12.5 }

    override var intrinsicContentSize: NSSize {
        let textWidth = title.isEmpty ? 0 : ceil((title as NSString).size(withAttributes: [.font: font ?? WF.text()]).width)
        let iconWidth: CGFloat = symbol == nil ? 0 : iconSize + 3 + (title.isEmpty ? 0 : 7)
        if title.isEmpty { return NSSize(width: height, height: height) }
        return NSSize(width: textWidth + iconWidth + (size == .small ? 20 : 28), height: height)
    }
    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(tracking!)
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func resetCursorRects() { if isEnabled { addCursorRect(bounds, cursor: .pointingHand) } }

    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: WF.controlRadius, yRadius: WF.controlRadius)
        let fg: NSColor
        switch style {
        case .primary:
            let base = t.action
            (isEnabled ? (hovering ? base.withAlphaComponent(0.9) : base) : t.hoverWash).setFill()
            path.fill()
            if !isEnabled { t.hairline.setStroke(); path.lineWidth = 1; path.stroke() }
            fg = isEnabled ? t.actionText : t.secondaryText
        case .secondary:
            (hovering && isEnabled ? t.document.blended(withFraction: 0.04, of: t.text) ?? t.document : t.document).setFill()
            path.fill()
            t.hairline.setStroke()
            path.lineWidth = 1
            path.stroke()
            fg = isEnabled ? t.text : t.secondaryText.withAlphaComponent(0.7)
        }
        let attrs: [NSAttributedString.Key: Any] = [.font: font ?? WF.text(), .foregroundColor: fg]
        let textSize = title.isEmpty ? .zero : (title as NSString).size(withAttributes: attrs)
        let image = symbol.flatMap { WF.symbol($0, size: iconSize, weight: .semibold, color: fg, for: self) }
        let gap: CGFloat = image != nil && !title.isEmpty ? 7 : 0
        let total = (image?.size.width ?? 0) + gap + textSize.width
        var x = (bounds.width - total) / 2
        if let image {
            image.draw(in: NSRect(x: x, y: (bounds.height - image.size.height) / 2, width: image.size.width, height: image.size.height))
            x += image.size.width + gap
        }
        if !title.isEmpty {
            (title as NSString).draw(at: NSPoint(x: x, y: (bounds.height - textSize.height) / 2), withAttributes: attrs)
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

/// A borderless icon button for headers and document bars (open, more): quiet ink, a hover wash.
@MainActor final class WFIconButton: NSButton {
    var symbol: String { didSet { needsDisplay = true } }
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?
    private let side: CGFloat

    init(symbol: String, label: String, side: CGFloat = 28, target: AnyObject?, action: Selector?) {
        self.symbol = symbol
        self.side = side
        super.init(frame: .zero)
        isBordered = false
        title = ""
        self.target = target
        self.action = action
        toolTip = label
        setAccessibilityLabel(label)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: side).isActive = true
        heightAnchor.constraint(equalToConstant: side).isActive = true
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: side, height: side) }
    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(tracking!)
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        if hovering && isEnabled {
            t.hoverWash.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: WF.controlRadius, yRadius: WF.controlRadius).fill()
        }
        let color = isEnabled ? t.secondaryText : t.secondaryText.withAlphaComponent(0.5)
        guard let image = WF.symbol(symbol, size: 14, weight: .regular, color: color, for: self) else { return }
        image.draw(in: NSRect(x: (bounds.width - image.size.width) / 2, y: (bounds.height - image.size.height) / 2,
                              width: image.size.width, height: image.size.height))
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

// MARK: - Field

/// A single-line field drawn as a rounded box: the field fill, a 1-px rim, an accent rim and soft halo while typing.
@MainActor final class WorkflowField: NSTextField {
    override class var cellClass: AnyClass? {
        get { PaddedFieldCell.self }
        set {}
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setup()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func setup() {
        isBezeled = false
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        isEditable = true
        isSelectable = true
        textColor = RV.text
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: WF.fieldHeight).isActive = true
    }

    private var focused: Bool { currentEditor() != nil && window?.firstResponder === currentEditor() }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        needsDisplay = true
        return ok
    }
    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let box = bounds.insetBy(dx: 1.5, dy: 1.5)
        let path = NSBezierPath(roundedRect: box, xRadius: WF.controlRadius - 1, yRadius: WF.controlRadius - 1)
        WF.resolve(WF.field, for: self).withAlphaComponent(isEnabled ? 1 : 0.5).setFill()
        path.fill()
        if focused {
            t.accent.withAlphaComponent(0.25).setStroke()
            let halo = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: WF.controlRadius, yRadius: WF.controlRadius)
            halo.lineWidth = 3
            halo.stroke()
            t.accent.setStroke()
        } else {
            WF.resolve(WF.rim, for: self).setStroke()
        }
        path.lineWidth = 1
        path.stroke()
        super.draw(dirtyRect)
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

/// The field's text, inset from the rounded box and centred vertically, when shown and while editing.
final class PaddedFieldCell: NSTextFieldCell {
    private func inner(_ rect: NSRect) -> NSRect {
        // A field not laid out yet is too narrow to inset: insetting would give the null rect (an infinite origin).
        guard rect.width > 20, rect.height > 0 else { return rect }
        var r = rect.insetBy(dx: 10, dy: 0)
        let f = font ?? UI.Font.ui(13)
        let h = ceil(f.ascender - f.descender + f.leading)
        r.origin.y += max(0, (r.height - h) / 2)
        r.size.height = min(h, r.height)
        return r
    }
    override func drawingRect(forBounds rect: NSRect) -> NSRect { inner(rect) }
    override func titleRect(forBounds rect: NSRect) -> NSRect { inner(rect) }
    override func edit(withFrame rect: NSRect, in controlView: NSView, editor textObj: NSText, delegate: Any?, event: NSEvent?) {
        super.edit(withFrame: inner(rect), in: controlView, editor: textObj, delegate: delegate, event: event)
    }
    override func select(withFrame rect: NSRect, in controlView: NSView, editor textObj: NSText, delegate: Any?,
                         start selStart: Int, length selLength: Int) {
        super.select(withFrame: inner(rect), in: controlView, editor: textObj, delegate: delegate, start: selStart, length: selLength)
    }
}

// MARK: - Combo box

/// A combo box drawn as a `WorkflowField`: the same box, the list's arrow as a quiet chevron.
@MainActor final class WorkflowComboBox: NSComboBox {
    override class var cellClass: AnyClass? {
        get { PaddedComboCell.self }
        set {}
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        isBezeled = false
        isBordered = false
        drawsBackground = false
        isButtonBordered = false
        focusRingType = .none
        textColor = RV.text
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: WF.fieldHeight).isActive = true
        setContentHuggingPriority(.required, for: .vertical)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var intrinsicContentSize: NSSize { NSSize(width: super.intrinsicContentSize.width, height: WF.fieldHeight) }
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }

    private var focused: Bool { currentEditor() != nil && window?.firstResponder === currentEditor() }
    override func becomeFirstResponder() -> Bool { let ok = super.becomeFirstResponder(); needsDisplay = true; return ok }
    override func textDidEndEditing(_ notification: Notification) { super.textDidEndEditing(notification); needsDisplay = true }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), xRadius: WF.controlRadius - 1, yRadius: WF.controlRadius - 1)
        WF.resolve(WF.field, for: self).withAlphaComponent(isEnabled ? 1 : 0.5).setFill()
        path.fill()
        (focused ? t.accent : WF.resolve(WF.rim, for: self)).setStroke()
        path.lineWidth = 1
        path.stroke()
        super.draw(dirtyRect)
    }
}

/// The combo's text inset like `PaddedFieldCell`; its arrow drawn as a small themed chevron at the right edge.
final class PaddedComboCell: NSComboBoxCell {
    static let arrowWidth: CGFloat = 26
    private func inner(_ rect: NSRect) -> NSRect {
        guard rect.width > 50, rect.height > 0 else { return rect }
        var r = NSRect(x: rect.minX + 10, y: rect.minY, width: rect.width - 10 - Self.arrowWidth, height: rect.height)
        let f = font ?? UI.Font.ui(13)
        let h = ceil(f.ascender - f.descender + f.leading)
        r.origin.y += max(0, (r.height - h) / 2)
        r.size.height = min(h, r.height)
        return r
    }
    override func drawingRect(forBounds rect: NSRect) -> NSRect { inner(rect) }
    override func titleRect(forBounds rect: NSRect) -> NSRect { inner(rect) }
    override func edit(withFrame rect: NSRect, in controlView: NSView, editor textObj: NSText, delegate: Any?, event: NSEvent?) {
        super.edit(withFrame: inner(rect), in: controlView, editor: textObj, delegate: delegate, event: event)
    }
    override func select(withFrame rect: NSRect, in controlView: NSView, editor textObj: NSText, delegate: Any?,
                         start selStart: Int, length selLength: Int) {
        super.select(withFrame: inner(rect), in: controlView, editor: textObj, delegate: delegate, start: selStart, length: selLength)
    }
    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        // The system arrow is not drawn: only the text, then our chevron (the click area stays the system's).
        super.drawInterior(withFrame: inner(cellFrame), in: controlView)
        MainActor.assumeIsolated {
            FolioIcons.drawArrow(right: cellFrame.maxX - 9, midY: cellFrame.midY, colour: ChromeTheme.current(for: controlView).secondaryText)
        }
    }
}

// MARK: - Stepper

/// The system stepper's two halves, drawn as a field box with our arrows.
@MainActor final class FolioStepper: NSStepper {
    override var intrinsicContentSize: NSSize { NSSize(width: 22, height: 28) }
    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: UI.Radius.small, yRadius: UI.Radius.small)
        t.inputFill.setFill(); path.fill()
        t.inputRim.setStroke(); path.lineWidth = 1; path.stroke()
        let ink = t.secondaryText, top = isFlipped ? bounds.minY : bounds.maxY
        for (up, live) in [(true, doubleValue < maxValue), (false, doubleValue > minValue)] {
            let y = bounds.midY + (abs(top - bounds.midY) / 2 - 1) * ((up == isFlipped) ? -1 : 1)
            let arrow = NSBezierPath(), tip: CGFloat = up == isFlipped ? -1.75 : 1.75
            arrow.move(to: NSPoint(x: bounds.midX - 3.5, y: y - tip))
            arrow.line(to: NSPoint(x: bounds.midX, y: y + tip))
            arrow.line(to: NSPoint(x: bounds.midX + 3.5, y: y - tip))
            arrow.lineWidth = 1.4
            arrow.lineCapStyle = .round
            arrow.lineJoinStyle = .round
            ink.withAlphaComponent(live && isEnabled ? 1 : 0.4).setStroke()
            arrow.stroke()
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

// MARK: - Switch

/// An on/off switch with its label after it (in place of a checkbox).
@MainActor final class WorkflowSwitch: NSButton {
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(title: String, target: AnyObject?, action: Selector?) {
        super.init(frame: .zero)
        setButtonType(.toggle)
        isBordered = false
        self.title = title
        self.target = target
        self.action = action
        font = WF.text(13)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 26).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    private static let track = NSSize(width: 30, height: 18)

    override var intrinsicContentSize: NSSize {
        let w = title.isEmpty ? 0 : ceil((title as NSString).size(withAttributes: [.font: font ?? WF.text()]).width) + 8
        return NSSize(width: Self.track.width + w + 2, height: 26)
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
        let on = state == .on
        let s = Self.track
        let track = NSRect(x: 1, y: (bounds.height - s.height) / 2, width: s.width, height: s.height)
        let path = NSBezierPath(roundedRect: track, xRadius: s.height / 2, yRadius: s.height / 2)
        let onColor = t.meadow
        (on ? onColor : WF.resolve(hovering ? WF.fillStrong : WF.fill, for: self).blended(withFraction: 0.35, of: t.secondaryText.withAlphaComponent(0.4)) ?? t.selected)
            .withAlphaComponent(isEnabled ? 1 : 0.5).setFill()
        path.fill()
        let knob = NSRect(x: on ? track.maxX - s.height + 2 : track.minX + 2, y: track.minY + 2,
                          width: s.height - 4, height: s.height - 4)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
        shadow.shadowBlurRadius = 1.5
        shadow.shadowOffset = NSSize(width: 0, height: -0.5)
        shadow.set()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: knob).fill()
        NSGraphicsContext.restoreGraphicsState()
        guard !title.isEmpty else { return }
        let attrs: [NSAttributedString.Key: Any] = [.font: font ?? WF.text(), .foregroundColor: isEnabled ? t.text : t.secondaryText]
        let size = (title as NSString).size(withAttributes: attrs)
        (title as NSString).draw(at: NSPoint(x: track.maxX + 8, y: (bounds.height - size.height) / 2), withAttributes: attrs)
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

// MARK: - Section header

/// "Runs", "Recipes", "Steps": sentence case, semibold, secondary, with an optional count after it.
@MainActor func sectionTitle(_ text: String) -> NSTextField {
    lineLabel(text, font: WF.text(13, .semibold), color: RV.secondary)
}

// MARK: - Status stamp

/// A run's state as a rubber stamp (Folio II): JetBrains Mono 12 in capitals, its colour's ink and a 1 pt rim of it,
/// radius 4, tilted −3°, with the state's icon first. Read out as plain text.
@MainActor final class StatusStamp: NSView {
    var text = "" { didSet { if text != oldValue { changed() } } }
    var icon: String? { didSet { if icon != oldValue { changed() } } }
    var tint: NSColor = RV.accent { didSet { needsDisplay = true } }
    static let tilt: CGFloat = 3
    private static let font = UI.Font.monoUI(12)
    private static let padding = NSSize(width: 10, height: 6)

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }
    required init?(coder: NSCoder) { fatalError() }

    private func changed() {
        setAccessibilityValue(text)
        setAccessibilityLabel("Status")
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    private var label: String { text.uppercased() }
    private var box: NSSize {
        let size = (label as NSString).size(withAttributes: [.font: Self.font])
        let iconWidth: CGFloat = icon == nil ? 0 : 13 + 6
        return NSSize(width: ceil(size.width) + iconWidth + 2 * Self.padding.width, height: ceil(size.height) + 2 * Self.padding.height)
    }
    /// Room for the tilt.
    override var intrinsicContentSize: NSSize { NSSize(width: box.width + 4, height: box.height + 8) }

    override func draw(_ dirtyRect: NSRect) {
        guard !text.isEmpty else { return }
        let ink = WF.resolve(tint, for: self)
        NSGraphicsContext.saveGraphicsState()
        let transform = NSAffineTransform()
        transform.translateX(by: bounds.midX, yBy: bounds.midY)
        transform.rotate(byDegrees: isFlipped ? -Self.tilt : Self.tilt)
        transform.concat()
        let b = box
        let rect = NSRect(x: -b.width / 2, y: -b.height / 2, width: b.width, height: b.height)
        let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: UI.Radius.small, yRadius: UI.Radius.small)
        ink.withAlphaComponent(0.06).setFill()
        path.fill()
        ink.setStroke()
        path.lineWidth = 1
        path.stroke()
        var x = rect.minX + Self.padding.width
        let attrs: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: ink, .kern: 0.4]
        let size = (label as NSString).size(withAttributes: attrs)
        if let icon, let image = WF.symbol(icon, size: 10, weight: .regular, color: ink, for: self) {
            image.draw(in: NSRect(x: x, y: -image.size.height / 2, width: image.size.width, height: image.size.height))
            x += 13 + 6
        }
        (label as NSString).draw(at: NSPoint(x: x, y: -size.height / 2), withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

// MARK: - Header artwork

/// The moka pot that decorates the bottom-right of a run's header (Folio II): the light or dark picture for the
/// appearance, aspect-fit and anchored bottom-right. Decorative: no accessibility element, never takes the mouse.
@MainActor final class HeaderArtView: NSView {
    /// The pictures' box at 1×.
    static let maxSize = NSSize(width: 400, height: 170)
    private static func image(dark: Bool) -> NSImage? {
        let name = dark ? "moka-dark@2x" : "moka-light@2x"
        guard let url = Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "Resources/Folio"),
              let image = NSImage(contentsOf: url) else { return nil }
        image.size = maxSize
        return image
    }
    private static var cache: [Bool: NSImage] = [:]
    static func picture(dark: Bool) -> NSImage? {
        if let hit = cache[dark] { return hit }
        let made = image(dark: dark)
        cache[dark] = made
        return made
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(false)
        setAccessibilityHidden(true)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }

    var picture: NSImage? { Self.picture(dark: ChromeTheme.current(for: self).isDark) }

    override func draw(_ dirtyRect: NSRect) {
        guard let image = picture, bounds.width > 0, bounds.height > 0 else { return }
        let scale = min(bounds.width / Self.maxSize.width, bounds.height / Self.maxSize.height, 1)
        let size = NSSize(width: Self.maxSize.width * scale, height: Self.maxSize.height * scale)
        image.draw(in: NSRect(x: bounds.maxX - size.width, y: isFlipped ? bounds.maxY - size.height : 0,
                              width: size.width, height: size.height))
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}
