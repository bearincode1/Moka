import AppKit
import MokaCore

// Folio II window chrome: the 49 pt top bar (panel toggle, history, breadcrumb, search, run and panel toggles) and
// the navigation panel's project header and branch footer. Colours come from the theme in effect, so every palette
// shares one layout.

/// A quiet icon button of the top bar and panel headers: a Folio line icon (or SF Symbol) in the quiet ink, the 4 %
/// hover wash, ink on hover. `tint` overrides the resting colour (run green, stop red).
final class FolioBarButton: NSButton {
    private let source: () -> NSImage?
    private let tint: ((ChromeTheme) -> NSColor)?
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?
    var side: CGFloat

    init(icon: ToolIcon, tip: String, side: CGFloat = 28, iconSize: CGFloat = 18, tint: ((ChromeTheme) -> NSColor)? = nil) {
        source = { IconCatalog.image(icon, size: iconSize) }
        self.tint = tint; self.side = side
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        configure(tip: tip)
    }

    init(folio name: String, tip: String, side: CGFloat = 28, iconSize: CGFloat = 18) {
        source = { FolioIcons.image(name, size: iconSize) }
        tint = nil; self.side = side
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        configure(tip: tip)
    }

    init(symbol: String, tip: String, side: CGFloat = 28, pointSize: CGFloat = 14, tint: ((ChromeTheme) -> NSColor)? = nil) {
        source = {
            let img = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?
                .withSymbolConfiguration(.init(pointSize: pointSize, weight: .regular))
            img?.isTemplate = true
            return img
        }
        self.tint = tint; self.side = side
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        configure(tip: tip)
    }
    required init?(coder: NSCoder) { fatalError() }

    private func configure(tip: String) {
        isBordered = false; title = ""; imagePosition = .imageOnly; imageScaling = .scaleNone
        image = source()
        toolTip = tip
        setAccessibilityLabel(tip)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: side).isActive = true
        heightAnchor.constraint(equalToConstant: side).isActive = true
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); image = source(); needsDisplay = true }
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
            NSBezierPath(roundedRect: bounds, xRadius: UI.Radius.medium, yRadius: UI.Radius.medium).fill()
        }
        let rest = tint?(t) ?? t.secondaryText
        contentTintColor = !isEnabled ? t.mutedText.withAlphaComponent(0.6) : (hovering && tint == nil ? t.text : rest)
        super.draw(dirtyRect)
    }
}

/// The top bar's search field: a rounded pill on the paper colour with a hairline, a magnifier, "Search" and the
/// shortcut. Clicking it opens Search Everywhere.
final class FolioSearchPill: NSControl {
    private let shortcut: String
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(shortcut: String, target: AnyObject?, action: Selector) {
        self.shortcut = shortcut
        super.init(frame: NSRect(x: 0, y: 0, width: 142, height: 26))
        self.target = target; self.action = action
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 142).isActive = true
        heightAnchor.constraint(equalToConstant: 26).isActive = true
        toolTip = "Search Everywhere (\(shortcut))"
        setAccessibilityRole(.button)
        setAccessibilityLabel("Search Everywhere")
    }
    required init?(coder: NSCoder) { fatalError() }

    override func accessibilityPerformPress() -> Bool { sendAction(action, to: target) }
    override func mouseDown(with event: NSEvent) { sendAction(action, to: target) }
    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(tracking!)
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: r, xRadius: UI.Radius.medium, yRadius: UI.Radius.medium)
        (hovering ? t.document : t.editor).setFill(); path.fill()
        t.hairline.setStroke(); path.lineWidth = 1; path.stroke()
        if let icon = FolioIcons.image("search", size: 15) {
            let tinted = NSImage(size: icon.size, flipped: false) { rect in
                icon.draw(in: rect); t.secondaryText.set(); rect.fill(using: .sourceAtop); return true
            }
            tinted.draw(in: NSRect(x: 9, y: (bounds.height - 15) / 2, width: 15, height: 15))
        }
        let label = NSAttributedString(string: "Search", attributes: [.font: UI.Font.ui(13), .foregroundColor: t.secondaryText])
        label.draw(at: NSPoint(x: 31, y: (bounds.height - label.size().height) / 2))
        let key = NSAttributedString(string: shortcut, attributes: [.font: UI.Font.ui(12, .medium), .foregroundColor: t.mutedText])
        key.draw(at: NSPoint(x: bounds.width - key.size().width - 10, y: (bounds.height - key.size().height) / 2))
    }
}

/// "Recipes › OpenSpec change": the surface in ink, the context in the quiet ink, after a panel glyph.
final class FolioCrumb: NSView {
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var parts: [String] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        icon.isHidden = true   // the panel toggle beside it already draws the glyph
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for v in [icon, label] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 0),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.trailingAnchor.constraint(equalTo: trailingAnchor),
            heightAnchor.constraint(equalToConstant: 26),
            widthAnchor.constraint(lessThanOrEqualToConstant: 520),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }
    required init?(coder: NSCoder) { fatalError() }

    var stringValue: String { label.stringValue }

    func set(_ parts: [String]) {
        self.parts = parts
        render()
    }

    private func render() {
        let t = ChromeTheme.current(for: self)
        icon.contentTintColor = t.secondaryText
        let s = NSMutableAttributedString()
        for (i, p) in parts.enumerated() {
            if i > 0 { s.append(NSAttributedString(string: "   ›   ", attributes: [.font: UI.Font.ui(12), .foregroundColor: t.mutedText])) }
            s.append(NSAttributedString(string: p, attributes: [
                .font: UI.Font.ui(14, i == 0 ? .semibold : .regular), .foregroundColor: i == 0 ? t.text : t.secondaryText]))
        }
        label.attributedStringValue = s
        setAccessibilityLabel(parts.joined(separator: ", "))
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); render() }
}

/// Folio II project badge: the first letter in Inter semibold on the action colour, a 26 pt rounded square.
enum FolioBadge {
    static func image(_ name: String, side: CGFloat = 26, theme: ChromeTheme) -> NSImage {
        let letter = name.first(where: { $0.isLetter || $0.isNumber }).map { String($0).uppercased() } ?? "M"
        return NSImage(size: NSSize(width: side, height: side), flipped: false) { r in
            theme.action.setFill()
            NSBezierPath(roundedRect: r, xRadius: 7, yRadius: 7).fill()
            let s = NSAttributedString(string: letter, attributes: [.font: UI.Font.display(side * 0.6, weight: 640),
                                                                     .foregroundColor: theme.actionText])
            let sz = s.size()
            s.draw(at: NSPoint(x: (r.width - sz.width) / 2, y: (r.height - sz.height) / 2 + 0.5))
            return true
        }
    }
}

/// The navigation panel's project header: badge, project name in Inter semibold 19 and a chevron. Opens the project menu.
final class FolioProjectHeader: NSButton {
    private let name: String
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(name: String, target: AnyObject?, action: Selector) {
        self.name = name
        super.init(frame: .zero)
        self.target = target; self.action = action
        isBordered = false; title = ""
        toolTip = "Recent projects"
        setAccessibilityLabel("Project \(name)")
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 40).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(tracking!)
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        if hovering { t.hoverWash.setFill(); NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9).fill() }
        let badge = FolioBadge.image(name, theme: t)
        badge.draw(in: NSRect(x: 7, y: (bounds.height - 26) / 2, width: 26, height: 26))
        let title = NSAttributedString(string: name, attributes: [.font: UI.Font.heading(19), .foregroundColor: t.text])
        let chevronWidth: CGFloat = 26
        let maxWidth = bounds.width - 44 - chevronWidth
        title.draw(with: NSRect(x: 44, y: (bounds.height - title.size().height) / 2 + 2, width: max(0, maxWidth), height: title.size().height),
                   options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        if let chev = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .medium)) {
            let tinted = NSImage(size: chev.size, flipped: false) { rect in
                chev.draw(in: rect); t.secondaryText.set(); rect.fill(using: .sourceAtop); return true
            }
            tinted.draw(at: NSPoint(x: bounds.width - chevronWidth + (chevronWidth - chev.size.width) / 2 - 4,
                                    y: (bounds.height - chev.size.height) / 2), from: .zero, operation: .sourceOver, fraction: 1)
        }
    }
}

/// The Folio II top bar: on the window frame colour, after the traffic lights, a row of controls; empty space drags
/// the window. Items are (identifier, view); a nil view is a flexible space.
final class FolioTopBar: NSView {
    private let stack = NSStackView()
    private(set) var identifiers: [NSToolbarItem.Identifier] = []
    private(set) var views: [NSToolbarItem.Identifier: NSView] = [:]
    /// Room for the traffic lights.
    static let leadingInset: CGFloat = 88

    override init(frame: NSRect) {
        super.init(frame: frame)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.leadingInset),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(false)
        setAccessibilityRole(.toolbar)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { true }

    func setItems(_ items: [(NSToolbarItem.Identifier, NSView?)]) {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        identifiers = items.map(\.0)
        views = [:]
        for (id, view) in items {
            if let view {
                views[id] = view
                stack.addArrangedSubview(view)
            } else {
                let spacer = NSView()
                spacer.setContentHuggingPriority(.init(1), for: .horizontal)
                spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
                stack.addArrangedSubview(spacer)
            }
        }
    }

    func view(for id: NSToolbarItem.Identifier) -> NSView? { views[id] }
}
