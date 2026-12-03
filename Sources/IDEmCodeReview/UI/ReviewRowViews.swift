import AppKit
import IDEmCore

/// A selectable card row used by the review lists.
@MainActor class ReviewRowView: NSView {
    var onClick: (() -> Void)?
    var isSelected = false { didSet { applyAppearance() } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); applyAppearance() }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    func applyAppearance() {
        let t = ChromeTheme.current(for: self)
        layer?.backgroundColor = (isSelected ? t.hover : t.panel).cgColor
        layer?.borderColor = (isSelected ? NSColor.controlAccentColor : t.border).cgColor
    }

    override func mouseDown(with event: NSEvent) { onClick?() }
}

/// Severity as a small tinted chip.
@MainActor func severityChip(_ severity: FindingSeverity) -> NSTextField {
    let l = NSTextField(labelWithString: "  \(severity.displayName.uppercased())  ")
    l.font = .systemFont(ofSize: 9, weight: .bold)
    l.textColor = ReviewColors.severity(severity)
    l.wantsLayer = true
    l.layer?.cornerRadius = 3
    l.layer?.backgroundColor = ReviewColors.severity(severity).withAlphaComponent(0.16).cgColor
    l.drawsBackground = false
    return l
}

@MainActor final class FindingRowView: ReviewRowView {
    init(finding: ReviewFinding) {
        super.init(frame: .zero)
        let title = NSTextField(wrappingLabelWithString: finding.heading)
        title.font = .systemFont(ofSize: 12, weight: .medium)
        title.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        let location = NSTextField(labelWithString: finding.anchored ? finding.locationLabel
                                                                     : finding.locationLabel + " · not anchored")
        location.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        location.textColor = finding.anchored ? .secondaryLabelColor : .systemOrange
        let status = NSTextField(labelWithString: finding.status.displayName)
        status.font = .systemFont(ofSize: 10)
        status.textColor = .secondaryLabelColor
        let top = NSStackView(views: [severityChip(finding.severity), title])
        top.orientation = .horizontal
        top.alignment = .firstBaseline
        top.spacing = 6
        let bottom = NSStackView(views: [location, status])
        bottom.orientation = .horizontal
        bottom.spacing = 8
        let stack = NSStackView(views: [top, bottom])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}

@MainActor final class FileRowView: ReviewRowView {
    init(file: ReviewDiffFile, findings: Int) {
        super.init(frame: .zero)
        let path = NSTextField(labelWithString: file.path)
        path.font = .systemFont(ofSize: 12)
        path.lineBreakMode = .byTruncatingMiddle
        path.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        let added = NSTextField(labelWithString: "+\(file.additions)")
        added.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        added.textColor = .systemGreen
        let removed = NSTextField(labelWithString: "−\(file.deletions)")
        removed.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        removed.textColor = .systemRed
        let counts = NSStackView(views: [added, removed])
        counts.orientation = .horizontal
        counts.spacing = 6
        let badge = NSTextField(labelWithString: findings == 0 ? "" : "  \(findings)  ")
        badge.font = .systemFont(ofSize: 10, weight: .bold)
        badge.textColor = findings == 0 ? .tertiaryLabelColor : .systemOrange
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 8
        badge.layer?.backgroundColor = (findings == 0 ? NSColor.clear : NSColor.systemOrange)
            .withAlphaComponent(findings == 0 ? 0 : 0.16).cgColor
        badge.drawsBackground = false
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [path, spacer, counts, badge])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 5, left: 8, bottom: 5, right: 8)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}

private final class FlippedView: NSView { override var isFlipped: Bool { true } }

/// A vertical list of card rows in a scroll view, with single selection.
@MainActor final class ReviewRowsList: NSView {
    var onSelect: ((Int?) -> Void)?
    private let scroll = NSScrollView()
    private let document = FlippedView()
    private let stack = NSStackView()
    private var rows: [ReviewRowView] = []
    private var selected: Int?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 2),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -2),
        ])
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    var rowCount: Int { rows.count }

    func setRows(_ newRows: [ReviewRowView]) {
        rows = newRows
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (index, row) in newRows.enumerated() {
            row.onClick = { [weak self] in self?.select(index) }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        selected = nil
    }

    func select(_ index: Int?) {
        selected = index
        for (i, row) in rows.enumerated() { row.isSelected = i == index }
        onSelect?(index)
    }
}
