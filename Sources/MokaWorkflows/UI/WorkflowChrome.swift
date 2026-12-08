import AppKit
import MokaCodeReview
import MokaCore

// The Workflows look: one radius scale, larger type, round status badges, segmented tabs, cards with a hairline rim,
// filled buttons and rounded fields. Under a Roast theme it follows the Agents screen (Fraunces headings, the
// interface family, the Roast fills); other themes get the same shapes in their own colours.

/// Sizes, fonts and colours shared by the Workflows views. Fonts are read when a view is built, like the rest of the IDE.
@MainActor enum WF {
    static var roast: Bool { RV.isRoast }

    // MARK: Radii and sizes

    /// Cards and islands inside the panel.
    static var cardRadius: CGFloat { roast ? 16 : 12 }
    /// Buttons, fields and segmented controls.
    static var controlRadius: CGFloat { roast ? 10 : 8 }
    /// Chips and the selected segment.
    static var smallRadius: CGFloat { roast ? 8 : 6 }
    static let controlHeight: CGFloat = 30
    static let fieldHeight: CGFloat = 30

    // MARK: Fonts

    /// Titles: Fraunces under a Roast, system semibold otherwise.
    static func heading(_ size: CGFloat = 22) -> NSFont {
        roast ? UI.Font.heading(size) : UI.Font.ui(size - 3, .semibold)
    }
    /// Interface text; the Roast family runs a little small, so it gets half a point more.
    static func text(_ size: CGFloat = 13, _ weight: NSFont.Weight = .regular) -> NSFont {
        UI.Font.ui(roast ? size + 0.5 : size, weight)
    }
    /// Hashes, branches, counts and times.
    static func mono(_ size: CGFloat = 12, _ weight: NSFont.Weight = .regular) -> NSFont { UI.Font.monoUI(size, weight) }

    // MARK: Colours

    /// A colour that follows the appearance, with its own pick under a Roast theme.
    static func themed(roast: @escaping (ChromeTheme) -> NSColor, plain: @escaping (ChromeTheme) -> NSColor) -> NSColor {
        NSColor(name: nil) { ap in
            let dark = ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let chrome = ThemeRegistry.shared.resolvedChrome(dark: dark)
            return RoastStyle.for(ThemeRegistry.shared.resolvedTheme(dark: dark)) != nil ? roast(chrome) : plain(chrome)
        }
    }

    /// Faint filled controls (secondary buttons, chips, the segmented track).
    static let fill = themed(roast: { $0.fill }, plain: { $0.hover.withAlphaComponent($0.isDark ? 0.75 : 0.85) })
    /// The hovered fill.
    static let fillStrong = themed(roast: { $0.fill.withAlphaComponent(min(1, $0.fill.alphaComponent * 2.2)) },
                                   plain: { $0.selected })
    /// 1-px rims around cards and fields.
    static let rim = themed(roast: { $0.rim }, plain: { $0.isDark ? $0.selected : $0.border.blended(withFraction: 0.25, of: .black) ?? $0.border })
    /// The rim as a `ThemedView` fill (a concrete colour per theme).
    static var rimFill: (ChromeTheme) -> NSColor {
        let roast = self.roast
        return { roast ? $0.rim : ($0.isDark ? $0.selected : $0.border) }
    }
    /// Field backgrounds.
    static let field = themed(roast: { $0.composer }, plain: { $0.editor })
    /// The selected row or card.
    static let selection = themed(roast: { $0.isDark ? NSColor(white: 1, alpha: 0.075) : NSColor(white: 1, alpha: 0.9) },
                                  plain: { $0.treeSelection })
    /// Text on a primary button.
    static let primaryText = themed(roast: { $0.panel }, plain: { _ in .white })
    /// Fill of a primary button.
    static let primaryFill = themed(roast: { $0.text }, plain: { $0.accent })
    /// Timeline rails: between steps not reached yet, and behind the steps that are done.
    static let rail = themed(roast: { $0.text.withAlphaComponent(0.13) }, plain: { $0.secondaryText.withAlphaComponent(0.28) })
    static let railDone = themed(roast: { $0.enamel(.meadow).withAlphaComponent(0.6) }, plain: { $0.meadow.withAlphaComponent(0.55) })

    /// A colour resolved for a view's appearance (layers and translucent copies need a concrete colour).
    static func resolve(_ color: NSColor, for view: NSView) -> NSColor {
        var resolved = color
        view.effectiveAppearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.sRGB) ?? color }
        return resolved
    }

    /// An SF Symbol tinted with `color` (resolved for `view`).
    static func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight = .semibold, color: NSColor,
                       for view: NSView) -> NSImage? {
        let tint = resolve(color, for: view)
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
            .applying(.init(paletteColors: [tint]))
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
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

// MARK: - Segmented tabs

/// Tabs as a segmented control: a soft track with the chosen segment raised on it. Same API as `FlatTabBar`.
@MainActor final class PillTabBar: NSView {
    var onSelect: ((Int) -> Void)?
    private(set) var selectedIndex = 0
    private var segments: [PillSegment] = []
    private let stack = NSStackView()

    init(titles: [String], symbols: [String?] = []) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 3, left: 3, bottom: 3, right: 3)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(equalToConstant: 32),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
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

    override func draw(_ dirtyRect: NSRect) {
        WF.resolve(WF.fill, for: self).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: WF.controlRadius + 1, yRadius: WF.controlRadius + 1).fill()
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

/// One segment of a `PillTabBar`.
@MainActor final class PillSegment: NSButton {
    var label: String { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    var isChosen = false { didSet { needsDisplay = true } }
    private let symbol: String?
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(title: String, symbol: String?) {
        label = title
        self.symbol = symbol
        super.init(frame: .zero)
        isBordered = false
        self.title = ""
        setButtonType(.momentaryChange)
        translatesAutoresizingMaskIntoConstraints = false
        // Below a split view's holding priority: a narrow pane shortens its tabs rather than squeezing its neighbour.
        setContentCompressionResistancePriority(.init(230), for: .horizontal)
    }

    private var iconWidth: CGFloat {
        guard let symbol, let image = WF.symbol(symbol, size: 11.5, weight: .medium, color: .labelColor, for: self) else { return 0 }
        return ceil(image.size.width) + 6
    }
    required init?(coder: NSCoder) { fatalError() }

    private var labelFont: NSFont { WF.text(13, isChosen ? .semibold : .medium) }

    override var intrinsicContentSize: NSSize {
        let w = (label as NSString).size(withAttributes: [.font: WF.text(13, .semibold)]).width
        return NSSize(width: ceil(w) + 22 + iconWidth, height: 26)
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
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: WF.smallRadius, yRadius: WF.smallRadius)
        if isChosen {
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(t.isDark ? 0.35 : 0.12)
            shadow.shadowBlurRadius = 2
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            shadow.set()
            t.editor.setFill()
            path.fill()
            NSGraphicsContext.restoreGraphicsState()
            WF.resolve(WF.rim, for: self).setStroke()
            path.lineWidth = 1
            path.stroke()
        } else if hovering {
            WF.resolve(WF.fill, for: self).setFill()
            path.fill()
        }
        let color = isChosen ? t.text : t.secondaryText
        let attrs: [NSAttributedString.Key: Any] = [.font: labelFont, .foregroundColor: color]
        let size = (label as NSString).size(withAttributes: attrs)
        let image = symbol.flatMap { WF.symbol($0, size: 11.5, weight: .medium, color: color, for: self) }
        // Too narrow for the symbol and the label: the label alone.
        let showIcon = image != nil && bounds.width >= size.width + 16 + ceil(image!.size.width) + 6
        let iconWidth = showIcon ? ceil(image!.size.width) + 6 : 0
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

/// The Workflows button: a filled rounded rectangle (secondary: a soft fill; primary: solid), an optional leading
/// symbol, 30 pt high (24 small). Takes `FlatButton`'s arguments so the two read the same.
@MainActor final class WorkflowButton: NSButton {
    typealias Style = FlatButton.Style
    typealias Size = FlatButton.Size

    var style: Style { didSet { needsDisplay = true } }
    let size: Size
    /// SF Symbol drawn before the title (alone when the title is empty).
    var symbol: String? { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    override var title: String { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(title: String, symbol: String? = nil, style: Style = .secondary, size: Size = .regular,
         target: AnyObject?, action: Selector?) {
        self.style = style
        self.size = size
        self.symbol = symbol
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        self.target = target
        self.action = action
        font = WF.text(size == .small ? 12 : 13, style == .primary ? .semibold : .medium)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: height).isActive = true
        // Low: a button stretched to a column's width (Add input) must not pull the column, and its pane, narrow.
        setContentHuggingPriority(.init(200), for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError() }

    private var height: CGFloat { size == .small ? 26 : WF.controlHeight }
    private var iconSize: CGFloat { size == .small ? 11 : 12.5 }

    override var intrinsicContentSize: NSSize {
        let textWidth = title.isEmpty ? 0 : ceil((title as NSString).size(withAttributes: [.font: font ?? WF.text()]).width)
        let iconWidth: CGFloat = symbol == nil ? 0 : iconSize + 2 + (title.isEmpty ? 0 : 6)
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
        let path = NSBezierPath(roundedRect: bounds, xRadius: WF.controlRadius, yRadius: WF.controlRadius)
        let fg: NSColor
        switch style {
        case .primary:
            let base = WF.resolve(WF.primaryFill, for: self)
            (isEnabled ? (hovering ? base.withAlphaComponent(0.88) : base) : t.selected).setFill()
            path.fill()
            fg = isEnabled ? WF.resolve(WF.primaryText, for: self) : t.secondaryText
        case .secondary:
            WF.resolve(hovering && isEnabled ? WF.fillStrong : WF.fill, for: self).setFill()
            path.fill()
            fg = isEnabled ? t.text : t.secondaryText.withAlphaComponent(0.7)
        }
        let attrs: [NSAttributedString.Key: Any] = [.font: font ?? WF.text(), .foregroundColor: fg]
        let textSize = title.isEmpty ? .zero : (title as NSString).size(withAttributes: attrs)
        let image = symbol.flatMap { WF.symbol($0, size: iconSize, weight: .semibold, color: fg, for: self) }
        let gap: CGFloat = image != nil && !title.isEmpty ? 6 : 0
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
        guard let chev = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold)) else { return }
        let colour = MainActor.assumeIsolated { ChromeTheme.current(for: controlView).secondaryText }
        let tinted = NSImage(size: chev.size, flipped: false) { r in chev.draw(in: r); colour.setFill(); r.fill(using: .sourceIn); return true }
        tinted.draw(in: NSRect(x: cellFrame.maxX - 10 - chev.size.width, y: cellFrame.midY - chev.size.height / 2,
                               width: chev.size.width, height: chev.size.height))
    }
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
        let onColor = WF.roast ? t.enamel(.meadow) : t.accent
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
