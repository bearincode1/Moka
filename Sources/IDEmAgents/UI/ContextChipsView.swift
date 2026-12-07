import AppKit
import IDEmCore

/// The context going with the next message, as removable chips (`Cart.php:40–58`, `User.php`).
@MainActor final class ContextChipsView: NSView {
    var onRemove: ((Int) -> Void)?
    private let stack = NSStackView()
    private var chips: [ContextChip] = []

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

    func show(_ names: [String]) {
        chips.forEach { $0.removeFromSuperview() }
        chips = names.enumerated().map { i, name in
            let c = ContextChip(name: name)
            c.onRemove = { [weak self] in self?.onRemove?(i) }
            stack.addArrangedSubview(c)
            return c
        }
        isHidden = names.isEmpty
    }

    var chipTitles: [String] { chips.map(\.name) }
    func clickRemoveForTesting(_ i: Int) { chips[i].removeButton.performClick(nil) }
}

/// One chip: a file glyph, the name (middle-truncated) and ×.
@MainActor final class ContextChip: ThemedView {
    let name: String
    var onRemove: (() -> Void)?
    let removeButton: NSButton

    init(name: String) {
        self.name = name
        removeButton = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Remove \(name)")!
            .withSymbolConfiguration(.init(pointSize: 8, weight: .semibold))!, target: nil, action: nil)
        super.init(frame: .zero)
        fill = { $0.selected }
        cornerRadius = 5
        translatesAutoresizingMaskIntoConstraints = false
        let icon = NSImageView(image: FileIcons.icon(for: name.components(separatedBy: ":").first ?? name, size: 12))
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
