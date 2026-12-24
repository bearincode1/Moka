import AppKit
import MokaCore

/// A line above an editor about its file: what is the matter, and buttons to do something about it.
@MainActor class EditorNoticeBar: ThemedView {
    static let height: CGFloat = 34
    let label = NSTextField(labelWithString: "")
    var message: String { label.stringValue }

    init(symbol: String, tint: NSColor, buttons: [FlatButton]) {
        super.init(frame: .zero)
        fill = { _ in tint.withAlphaComponent(0.14) }
        bottomBorder = true
        let icon = NSImageView(image: FolioIconButton.glyph(symbol, size: UI.Icon.small) ?? NSImage())
        icon.contentTintColor = tint
        label.font = UI.Font.ui(UI.Font.base)
        label.textColor = UI.text
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [icon, label, spacer] + buttons)
        row.spacing = 8
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        for b in buttons { b.target = self }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }
    required init?(coder: NSCoder) { fatalError() }

    func say(_ text: String, more: String = "") {
        label.stringValue = text
        label.toolTip = more.isEmpty ? text : text + " " + more
        setAccessibilityLabel(text)
    }
}

/// Above an editor whose file an agent rewrote while it had unsaved edits: who changed it, and Reload / Keep Mine /
/// Compare. Nothing is overwritten until the user picks.
@MainActor final class DiskConflictBar: EditorNoticeBar {
    var onReload: (() -> Void)?
    var onKeepMine: (() -> Void)?
    var onCompare: (() -> Void)?

    init() {
        super.init(symbol: "exclamationmark.triangle", tint: UI.Status.warning, buttons: [
            FlatButton(title: "Compare", style: .secondary, size: .small, target: nil, action: #selector(compareTapped)),
            FlatButton(title: "Keep Mine", style: .secondary, size: .small, target: nil, action: #selector(keepTapped)),
            FlatButton(title: "Reload", style: .primary, size: .small, target: nil, action: #selector(reloadTapped)),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(sessionTitle: String) {
        say("Changed on disk by \(sessionTitle).", more: "Your unsaved edits are kept until you choose.")
    }

    @objc private func reloadTapped() { onReload?() }
    @objc private func keepTapped() { onKeepMine?() }
    @objc private func compareTapped() { onCompare?() }
}
