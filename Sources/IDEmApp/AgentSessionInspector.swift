import AppKit
import IDEmAgents
import IDEmCore

/// Read-only session facts; review decisions stay in the Changes pane.
@MainActor final class AgentSessionInspector: NSView {
    private let details = NSStackView()
    private let branch = NSTextField(labelWithString: "")
    private let folder = NSTextField(labelWithString: "")
    private let provider = NSTextField(labelWithString: "")
    private let changes = NSButton(title: "Changes", target: nil, action: nil)
    var onChanges: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        details.orientation = .vertical; details.alignment = .leading; details.spacing = 12
        func heading(_ title: String) -> NSTextField {
            let label = NSTextField(labelWithString: title); label.font = .systemFont(ofSize: UI.Font.body, weight: .semibold); label.textColor = .secondaryLabelColor; return label
        }
        details.addArrangedSubview(heading("Environment"))
        for (symbol, text) in [("desktopcomputer", NSTextField(labelWithString: "This computer")), ("folder", folder), ("arrow.triangle.branch", branch), ("sparkles", provider)] {
            let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage()); icon.contentTintColor = .secondaryLabelColor
            text.lineBreakMode = .byTruncatingMiddle
            let row = NSStackView(views: [icon, text]); row.spacing = 8; details.addArrangedSubview(row)
            row.widthAnchor.constraint(lessThanOrEqualTo: details.widthAnchor).isActive = true
        }
        let divider = NSBox(); divider.boxType = .separator; details.addArrangedSubview(divider); divider.widthAnchor.constraint(equalTo: details.widthAnchor).isActive = true
        details.addArrangedSubview(heading("Changes")); details.addArrangedSubview(changes)
        changes.target = self; changes.action = #selector(open); changes.isBordered = false; changes.contentTintColor = .controlAccentColor
        details.translatesAutoresizingMaskIntoConstraints = false; addSubview(details)
        NSLayoutConstraint.activate([details.topAnchor.constraint(equalTo: topAnchor, constant: 18), details.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14), details.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14)])
    }
    required init?(coder: NSCoder) { fatalError() }
    func update(_ record: AgentSessionRecord, project: String, agent: String, pending: Int) {
        folder.stringValue = project; folder.toolTip = record.worktreePath
        branch.stringValue = record.branch; branch.toolTip = record.worktreePath
        provider.stringValue = agent
        changes.title = "\(pending) pending" + (record.diffStat.map { "    +\($0.added)  −\($0.removed)" } ?? "") + "   ›"
        changes.isEnabled = !record.worktreeRemoved
    }
    @objc private func open() { onChanges?() }
}
