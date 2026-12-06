import AppKit
import IDEmCodeReview
import IDEmCore

/// The recipe's problems, one clickable line each, under a hairline; hidden when there are none.
@MainActor final class IssuesFooter: ThemedView {
    struct Row {
        var text: String
        var color: NSColor
        var nodeID: String?
    }

    var onSelect: ((Row) -> Void)?
    private(set) var rows: [Row] = []
    private let stack = NSStackView()
    private let scroll = NSScrollView()
    private lazy var height = scroll.heightAnchor.constraint(equalToConstant: 0)
    private static let rowHeight: CGFloat = 20

    override init(frame: NSRect) {
        super.init(frame: frame)
        fill = { $0.editor }
        topBorder = true
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 12, bottom: 4, right: 12)
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor, constant: 1), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor), stack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            height,
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ new: [Row]) {
        rows = new
        stack.setViews(new.enumerated().map { i, row in
            let button = NSButton(title: "", target: self, action: #selector(rowTapped(_:)))
            button.isBordered = false
            button.tag = i
            button.alignment = .left
            button.lineBreakMode = .byTruncatingTail
            button.attributedTitle = NSAttributedString(string: row.text, attributes: [
                .font: RV.sans(UI.Font.body), .foregroundColor: row.color,
            ])
            button.toolTip = row.text
            button.heightAnchor.constraint(equalToConstant: Self.rowHeight).isActive = true
            button.setContentCompressionResistancePriority(.init(200), for: .horizontal)
            return button
        }, in: .top)
        isHidden = new.isEmpty
        height.constant = new.isEmpty ? 0 : CGFloat(min(new.count, 5)) * Self.rowHeight + 8
    }

    @objc private func rowTapped(_ sender: NSButton) {
        guard rows.indices.contains(sender.tag) else { return }
        onSelect?(rows[sender.tag])
    }
}

/// A document view laid out from the top.
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
