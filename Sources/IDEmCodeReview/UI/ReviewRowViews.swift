import AppKit
import IDEmCore

/// A selectable row of the review lists: drawn, with hover and selection fills that follow the theme.
@MainActor class ReviewRowView: NSView {
    var onClick: (() -> Void)?
    var isSelected = false { didSet { needsDisplay = true } }
    private var hovering = false { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        guard isSelected || hovering else { return }
        (isSelected ? t.selected : t.hover).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        if isSelected {
            t.accent.setFill()
            NSBezierPath(roundedRect: NSRect(x: 0, y: 6, width: 3, height: bounds.height - 12), xRadius: 1.5, yRadius: 1.5).fill()
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) { onClick?() }
}

final class FlippedView: NSView { override var isFlipped: Bool { true } }

/// One request in the review list: number and title, branches and author, and the score badge on the right.
@MainActor final class RequestRowView: ReviewRowView {
    init(title: NSAttributedString, subtitle: NSAttributedString, badge: NSView?) {
        super.init(frame: .zero)
        let titleLabel = NSTextField(labelWithString: "")
        titleLabel.attributedStringValue = title
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 2
        titleLabel.cell?.wraps = true
        titleLabel.cell?.truncatesLastVisibleLine = true
        titleLabel.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        let subtitleLabel = NSTextField(labelWithString: "")
        // An attributed value replaces the field's line break mode, so truncation goes in the string itself.
        let single = NSMutableAttributedString(attributedString: subtitle)
        let para = NSMutableParagraphStyle(); para.lineBreakMode = .byTruncatingTail
        single.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: single.length))
        subtitleLabel.attributedStringValue = single
        subtitleLabel.maximumNumberOfLines = 1
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        let text = NSStackView(views: [titleLabel, subtitleLabel])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3
        let row = NSStackView(views: [text] + (badge.map { [$0] } ?? []))
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 7, left: 10, bottom: 7, right: 8)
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

/// A vertical list of card rows in a scroll view, with single selection.
@MainActor final class ReviewRowsList: NSView {
    var onSelect: ((Int?) -> Void)?
    private let scroll = NSScrollView()
    private let document = FlippedView()
    private let stack = NSStackView()
    private var rows: [ReviewRowView] = []
    private var selected: Int?

    /// `scrolls == false` lays the rows out at their natural height, for use inside a scrolling column.
    init(scrolls: Bool = true) {
        super.init(frame: .zero)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 1
        stack.translatesAutoresizingMaskIntoConstraints = false
        if scrolls {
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
        } else {
            addSubview(stack)
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: topAnchor, constant: 2),
                stack.leadingAnchor.constraint(equalTo: leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: trailingAnchor),
                stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            ])
        }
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
