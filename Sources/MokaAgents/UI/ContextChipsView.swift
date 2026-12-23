import AppKit
import MokaCore

/// The context going with the next message, as removable chips (`Cart.php:40–58`, `User.php`), followed by the
/// editor's suggestions (dashed, `+`), which go with the message only once clicked.
@MainActor final class ContextChipsView: NSView {
    var onRemove: ((Int) -> Void)?
    var onAddSuggestion: ((Int) -> Void)?
    private let stack = NSStackView()
    private var chips: [ContextChip] = []
    private var suggestionChips: [SuggestedContextChip] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        stack.orientation = .horizontal
        stack.spacing = 4
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
        ])
        setContentHuggingPriority(.init(200), for: .horizontal)
        setContentCompressionResistancePriority(.init(200), for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ names: [String], suggested: [String] = []) {
        guard names != chipTitles || suggested != suggestionTitles else { isHidden = names.isEmpty && suggested.isEmpty; return }
        chips.forEach { $0.removeFromSuperview() }
        suggestionChips.forEach { $0.removeFromSuperview() }
        chips = names.enumerated().map { i, name in
            let c = ContextChip(name: name)
            c.onRemove = { [weak self] in self?.onRemove?(i) }
            stack.addArrangedSubview(c)
            return c
        }
        suggestionChips = suggested.enumerated().map { i, name in
            let c = SuggestedContextChip(name: name)
            c.onAdd = { [weak self] in self?.onAddSuggestion?(i) }
            stack.addArrangedSubview(c)
            return c
        }
        isHidden = names.isEmpty && suggested.isEmpty
    }

    var chipTitles: [String] { chips.map(\.name) }
    var suggestionTitles: [String] { suggestionChips.map(\.name) }
    func clickRemoveForTesting(_ i: Int) { chips[i].removeButton.performClick(nil) }
    func clickSuggestionForTesting(_ i: Int) { suggestionChips[i].onAdd?() }
}

/// A suggestion from the editor: dashed outline, dimmed `+ name`, no fill. A click adds it as context.
@MainActor final class SuggestedContextChip: NSView {
    let name: String
    var onAdd: (() -> Void)?
    private let label: NSTextField

    init(name: String) {
        self.name = name
        label = NSTextField(labelWithString: "+ " + name)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        label.font = UI.Font.monoUI(11)
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.init(240), for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 20),
            widthAnchor.constraint(lessThanOrEqualToConstant: 220),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        toolTip = "Add as context"
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Add \(name) as context")
    }
    required init?(coder: NSCoder) { fatalError() }

    private var hovering = false { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        label.textColor = hovering ? t.secondaryText : t.mutedText
        if hovering { t.hover.setFill(); NSBezierPath(roundedRect: bounds, xRadius: UI.Radius.medium, yRadius: UI.Radius.medium).fill() }
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: UI.Radius.medium, yRadius: UI.Radius.medium)
        path.lineWidth = 1
        path.setLineDash([3, 2], count: 2, phase: 0)
        t.border.blended(withFraction: 0.35, of: t.mutedText)?.setStroke()
        path.stroke()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onAdd?() }
    }
    override func accessibilityPerformPress() -> Bool { onAdd?(); return true }
}

/// One chip: a file glyph, the name (middle-truncated) and ×.
@MainActor final class ContextChip: ThemedView {
    let name: String
    var onRemove: (() -> Void)?
    let removeButton: NSButton

    init(name: String) {
        self.name = name
        removeButton = NSButton(image: MokaCore.FolioIconButton.glyph("xmark", size: 9) ?? NSImage(), target: nil, action: nil)
        removeButton.setAccessibilityLabel("Remove \(name)")
        super.init(frame: .zero)
        fill = { $0.selected }
        cornerRadius = UI.Radius.medium
        translatesAutoresizingMaskIntoConstraints = false
        let icon = NSImageView(image: FileGlyph.file(size: 12) ?? NSImage())
        icon.contentTintColor = TX.secondary
        let label = NSTextField(labelWithString: name)
        label.font = UI.Font.monoUI(11)
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        removeButton.isBordered = false
        removeButton.target = self
        removeButton.action = #selector(removeTapped)
        removeButton.toolTip = "Remove"
        for v in [icon, label, removeButton] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 20),
            widthAnchor.constraint(lessThanOrEqualToConstant: 220),
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5), icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 12), icon.heightAnchor.constraint(equalToConstant: 12),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 4), label.centerYAnchor.constraint(equalTo: centerYAnchor),
            removeButton.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 2),
            removeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
            removeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            removeButton.widthAnchor.constraint(equalToConstant: 14), removeButton.heightAnchor.constraint(equalToConstant: 14),
        ])
        toolTip = name
        setAccessibilityElement(true)
        setAccessibilityLabel("Context: \(name)")
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func removeTapped() { onRemove?() }
}
