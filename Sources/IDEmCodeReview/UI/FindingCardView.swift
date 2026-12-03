import AppKit

/// One finding shown under its anchored diff line, with the decisions the reviewer can take.
@MainActor final class FindingCardView: NSTableCellView {
    var onStatus: ((FindingStatus) -> Void)?
    var onEdit: (() -> Void)?

    private let severity = NSTextField(labelWithString: "")
    private let title = NSTextField(wrappingLabelWithString: "")
    private let comment = NSTextField(wrappingLabelWithString: "")
    private let nextAction = NSTextField(wrappingLabelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let accept = NSButton(title: "Accept", target: nil, action: nil)
    private let edit = NSButton(title: "Edit…", target: nil, action: nil)
    private let reject = NSButton(title: "Reject", target: nil, action: nil)
    private let unanchored = NSTextField(labelWithString: "Not anchored to a changed line — cannot be posted")

    static let bodyFont = NSFont.systemFont(ofSize: 12)
    static let titleFont = NSFont.systemFont(ofSize: 12, weight: .semibold)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        severity.font = .systemFont(ofSize: 10, weight: .bold)
        title.font = Self.titleFont
        comment.font = Self.bodyFont
        nextAction.font = Self.bodyFont
        nextAction.textColor = .secondaryLabelColor
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        unanchored.font = .systemFont(ofSize: 11)
        unanchored.textColor = .systemOrange
        for b in [accept, edit, reject] {
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.font = .systemFont(ofSize: 11)
            b.target = self
        }
        accept.action = #selector(acceptTapped)
        edit.action = #selector(editTapped)
        reject.action = #selector(rejectTapped)

        let header = NSStackView(views: [severity, status])
        header.orientation = .horizontal
        header.spacing = 8
        let buttons = NSStackView(views: [accept, edit, reject])
        buttons.orientation = .horizontal
        buttons.spacing = 6
        let stack = NSStackView(views: [header, title, comment, nextAction, unanchored, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    func configure(_ finding: ReviewFinding, readOnly: Bool) {
        severity.stringValue = finding.severity.displayName.uppercased()
        severity.textColor = Self.color(for: finding.severity)
        title.stringValue = finding.title
        title.isHidden = finding.title.isEmpty
        comment.stringValue = finding.comment
        nextAction.stringValue = finding.nextAction.isEmpty ? "" : "Next step: " + finding.nextAction
        nextAction.isHidden = finding.nextAction.isEmpty
        unanchored.isHidden = finding.anchored
        var statusText = finding.status.displayName
        if let error = finding.postError, !error.isEmpty { statusText += " — \(error)" }
        status.stringValue = statusText
        let decided = finding.status == .posted
        accept.isEnabled = !readOnly && !decided && finding.status != .accepted
        edit.isEnabled = !readOnly && !decided
        reject.isEnabled = !readOnly && !decided && finding.status != .rejected
    }

    /// Height for a card of this width, so the table can size the row.
    static func height(for finding: ReviewFinding, width: CGFloat) -> CGFloat {
        let textWidth = max(80, width - 24)
        var total: CGFloat = 12 + 16          // insets + header row
        if !finding.title.isEmpty { total += textHeight(finding.title, font: titleFont, width: textWidth) + 4 }
        total += textHeight(finding.comment, font: bodyFont, width: textWidth) + 4
        if !finding.nextAction.isEmpty {
            total += textHeight("Next step: " + finding.nextAction, font: bodyFont, width: textWidth) + 4
        }
        if !finding.anchored { total += 16 + 4 }
        total += 24                         // buttons
        return ceil(total)
    }

    static func textHeight(_ text: String, font: NSFont, width: CGFloat) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let rect = (text as NSString).boundingRect(
            with: NSSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font])
        return ceil(rect.height)
    }

    static func color(for severity: FindingSeverity) -> NSColor {
        switch severity {
        case .critical, .high: return .systemRed
        case .medium: return .systemOrange
        case .low: return .systemYellow
        case .info: return .secondaryLabelColor
        case .unknown: return .tertiaryLabelColor
        }
    }

    @objc private func acceptTapped() { onStatus?(.accepted) }
    @objc private func editTapped() { onEdit?() }
    @objc private func rejectTapped() { onStatus?(.rejected) }
}
