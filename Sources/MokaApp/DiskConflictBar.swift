import AppKit
import MokaCore

/// Above an editor whose file an agent rewrote while it had unsaved edits: who changed it, and Reload / Keep Mine /
/// Compare. Nothing is overwritten until the user picks.
@MainActor final class DiskConflictBar: ThemedView {
    var onReload: (() -> Void)?
    var onKeepMine: (() -> Void)?
    var onCompare: (() -> Void)?
    static let height: CGFloat = 34

    private let label = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        fill = { _ in UI.Status.warning.withAlphaComponent(0.14) }
        bottomBorder = true
        let icon = NSImageView(image: FolioIconButton.glyph("exclamationmark.triangle", size: UI.Icon.small) ?? NSImage())
        icon.contentTintColor = UI.Status.warning
        label.font = UI.Font.ui(UI.Font.base)
        label.textColor = UI.text
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        let reload = FlatButton(title: "Reload", style: .primary, size: .small, target: self, action: #selector(reloadTapped))
        let keep = FlatButton(title: "Keep Mine", style: .secondary, size: .small, target: self, action: #selector(keepTapped))
        let compare = FlatButton(title: "Compare", style: .secondary, size: .small, target: self, action: #selector(compareTapped))
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [icon, label, spacer, compare, keep, reload])
        row.spacing = 8
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(sessionTitle: String) {
        label.stringValue = "Changed on disk by \(sessionTitle)."
        label.toolTip = "\(label.stringValue) Your unsaved edits are kept until you choose."
        setAccessibilityLabel(label.stringValue)
    }

    var message: String { label.stringValue }

    @objc private func reloadTapped() { onReload?() }
    @objc private func keepTapped() { onKeepMine?() }
    @objc private func compareTapped() { onCompare?() }
}
