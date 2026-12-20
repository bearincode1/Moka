import AppKit
import MokaCore

/// The Folio II pieces the agent screens share: buttons, the icon button of the conversation header, the send
/// button and the line icons. Every colour comes from the theme's roles, so the six themes differ only in colour.
enum FolioAgent {
    /// Conversation header height (the document header of the reference).
    static let headerHeight: CGFloat = 47
    /// Width of the conversation when it sits beside the editor.
    static let besideWidth: CGFloat = 326
    /// Radius of controls (buttons, chips) and of documents and cards.
    static let controlRadius: CGFloat = UI.Radius.medium
    static let cardRadius: CGFloat = UI.Radius.large

    /// A Folio line icon (or an SF Symbol when Folio has none), as a template image `size` points square.
    @MainActor static func icon(_ name: String, size: CGFloat = 15) -> NSImage? {
        if let i = FolioIcons.image(name, size: size) { return i }
        let i = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size - 2, weight: .regular))
        i?.isTemplate = true
        return i
    }

    /// The icon tinted with `colour`, for places that draw it themselves or embed it in text.
    @MainActor static func tintedIcon(_ name: String, size: CGFloat, colour: NSColor) -> NSImage? {
        icon(name, size: size)?.tinted(colour)
    }
}

/// A Folio button: the primary action (action fill, its own label colour), a secondary one (document fill, hairline
/// rim, ink) or a quiet one (no fill until hovered). Radius 7, 14 pt semibold; `compact` is 13 pt and 28 high for
/// headers. An optional trailing chevron says it opens something.
@MainActor final class FolioButton: NSButton {
    enum Kind: Equatable { case primary, secondary, quiet }
    let kind: Kind
    var compact: Bool { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    var chevron: Bool { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    /// Fills the width it is given (a list's footer button) instead of hugging its title.
    var stretches = false { didSet { setContentHuggingPriority(stretches ? .init(1) : .required, for: .horizontal) } }
    /// A leading template icon, tinted with the label.
    var leadingIcon: NSImage? { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    private var hovering = false { didSet { needsDisplay = true } }

    init(_ kind: Kind, title: String, compact: Bool = false, chevron: Bool = false, target: AnyObject? = nil, action: Selector? = nil) {
        self.kind = kind
        self.compact = compact
        self.chevron = chevron
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        isBordered = false
        setButtonType(.momentaryChange)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.init(900), for: .horizontal)
        focusRingType = .exterior
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var title: String { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    override var isEnabled: Bool { didSet { needsDisplay = true } }
    override var isHighlighted: Bool { didSet { needsDisplay = true } }

    var font_: NSFont { compact ? UI.Font.ui(13, .semibold) : UI.Font.ui(14, .semibold) }
    var height: CGFloat { compact ? 28 : 32 }

    private var labelColour: NSColor {
        let t = ChromeTheme.current(for: self)
        let base = kind == .primary ? t.actionText : t.text
        return isEnabled ? base : base.withAlphaComponent(0.45)
    }

    override var intrinsicContentSize: NSSize {
        let w = (title as NSString).size(withAttributes: [.font: font_]).width
        let icon: CGFloat = leadingIcon == nil ? 0 : 18
        let chev: CGFloat = chevron ? 14 : 0
        return NSSize(width: ceil(w + icon + chev) + (compact ? 20 : 28), height: height)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func viewDidHide() { super.viewDidHide(); hovering = false }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func resetCursorRects() { if isEnabled { addCursorRect(bounds, cursor: .pointingHand) } }

    /// The fill under the label for the state it is in (tests read it too).
    var fillColour: NSColor {
        let t = ChromeTheme.current(for: self)
        switch kind {
        case .primary: return isEnabled ? (isHighlighted ? t.action.withAlphaComponent(0.85) : t.action) : t.action.withAlphaComponent(0.4)
        case .secondary: return isHighlighted || hovering ? t.document.blended(withFraction: 0.04, of: t.text) ?? t.document : t.document
        case .quiet: return isHighlighted || hovering ? t.hoverWash : .clear
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: r, xRadius: FolioAgent.controlRadius, yRadius: FolioAgent.controlRadius)
        fillColour.setFill(); path.fill()
        if kind == .secondary { t.hairline.setStroke(); path.lineWidth = 1; path.stroke() }
        let colour = labelColour
        let attrs: [NSAttributedString.Key: Any] = [.font: font_, .foregroundColor: colour]
        let size = (title as NSString).size(withAttributes: attrs)
        let icon: CGFloat = leadingIcon == nil ? 0 : 18
        let chev: CGFloat = chevron ? 14 : 0
        var x = (bounds.width - size.width - icon - chev) / 2
        if let img = leadingIcon {
            img.tinted(colour).draw(in: NSRect(x: x, y: (bounds.height - 14) / 2, width: 14, height: 14))
            x += icon
        }
        (title as NSString).draw(at: NSPoint(x: x, y: (bounds.height - size.height) / 2), withAttributes: attrs)
        if chevron, let c = FolioAgent.tintedIcon("next", size: 12, colour: colour) {
            c.draw(in: NSRect(x: x + size.width + 3, y: (bounds.height - 12) / 2, width: 12, height: 12))
        }
        if window?.firstResponder === self, window?.isKeyWindow == true {
            t.accent.setStroke()
            let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: FolioAgent.controlRadius, yRadius: FolioAgent.controlRadius)
            ring.lineWidth = 2; ring.stroke()
        }
    }
    override var acceptsFirstResponder: Bool { isEnabled }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return super.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return super.resignFirstResponder() }
}

/// A 28-pt square icon button of the conversation header and composer: quiet ink, a hover wash, and the accent
/// while `active` (a shown sidebar, the beside layout).
@MainActor final class FolioIconButton: NSButton {
    private let iconName: String
    private let side: CGFloat
    var active = false { didSet { needsDisplay = true } }
    private var hovering = false { didSet { needsDisplay = true } }

    init(icon: String, tip: String, side: CGFloat = 28, target: AnyObject? = nil, action: Selector? = nil) {
        iconName = icon
        self.side = side
        super.init(frame: .zero)
        self.target = target; self.action = action
        isBordered = false
        title = ""
        toolTip = tip
        setAccessibilityLabel(tip.components(separatedBy: " (").first ?? tip)
        image = FolioAgent.icon(icon, size: 16)
        imagePosition = .imageOnly
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: side).isActive = true
        heightAnchor.constraint(equalToConstant: side).isActive = true
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    var iconNameForTesting: String { iconName }

    override var isEnabled: Bool { didSet { needsDisplay = true } }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func viewDidHide() { super.viewDidHide(); hovering = false }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        if active || hovering || isHighlighted {
            (active ? t.selectionWash : t.hoverWash).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: FolioAgent.controlRadius, yRadius: FolioAgent.controlRadius).fill()
        }
        let colour = !isEnabled ? t.mutedText : active ? t.accent : t.secondaryText
        guard let img = image else { return }
        let s = img.size
        img.tinted(colour).draw(in: NSRect(x: (bounds.width - s.width) / 2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height))
    }
}

/// The composer's send button: a 28-pt square on the action fill with an up arrow in the action's label colour.
@MainActor final class SendButton: NSButton {
    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        imagePosition = .imageOnly
        title = ""
        image = FolioAgent.icon("arrow", size: 15)
        setAccessibilityLabel("Send")
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 28).isActive = true
        heightAnchor.constraint(equalToConstant: 28).isActive = true
        toolTip = "Send (Enter or ⌘↵)"
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isEnabled: Bool { didSet { needsDisplay = true } }
    override var isHighlighted: Bool { didSet { needsDisplay = true } }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    /// The fill it draws (tests).
    var fillColour: NSColor {
        let t = ChromeTheme.current(for: self)
        return isEnabled ? (isHighlighted ? t.action.withAlphaComponent(0.85) : t.action) : t.hairline
    }
    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        fillColour.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: FolioAgent.controlRadius, yRadius: FolioAgent.controlRadius).fill()
        guard let img = image else { return }
        let s = img.size
        img.tinted(isEnabled ? t.actionText : t.mutedText)
            .draw(in: NSRect(x: (bounds.width - s.width) / 2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height))
    }
}

/// A 1-pt hairline (separators between turn files, header rules).
@MainActor final class HairlineView: NSView {
    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 1).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) { ChromeTheme.current(for: self).hairline.setFill(); bounds.fill() }
}
