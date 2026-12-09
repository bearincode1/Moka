import AppKit
import MokaCodeReview
import MokaCore

/// The passage comments drafted at an approval gate: per comment the artifact and quoted passage, a "passage changed"
/// badge when the passage is no longer in the file, the comment, and Edit and Delete. Hidden when there are none.
@MainActor final class GateCommentList: NSView {
    struct Row: Equatable {
        var artifact: String
        var quote: String
        var text: String
        var changed: Bool
    }

    /// The tallest the list grows before it scrolls.
    static let maxHeight: CGFloat = 160

    var onEdit: ((Int) -> Void)?
    var onDelete: ((Int) -> Void)?
    private let stack = NSStackView()
    private(set) var rows: [Row] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        // Many comments scroll inside a capped height so the document above keeps its room.
        let content = FlippedView()
        content.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = content
        addSubview(scroll)
        let fit = heightAnchor.constraint(equalTo: stack.heightAnchor)
        fit.priority = .defaultHigh
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            content.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            content.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor), stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor), stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            fit, heightAnchor.constraint(lessThanOrEqualToConstant: Self.maxHeight),
        ])
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError() }

    /// A quote short enough for one line of the list (the feedback keeps up to 300 characters).
    static func displayQuote(_ q: String) -> String {
        let flat = q.split(whereSeparator: \.isNewline).joined(separator: " ")
        return flat.count > 80 ? String(flat.prefix(77)) + "…" : flat
    }

    func show(_ rows: [Row]) {
        guard rows != self.rows else { return }
        self.rows = rows
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (i, row) in rows.enumerated() {
            let head = lineLabel("\(row.artifact) · “\(Self.displayQuote(row.quote))”", font: RV.sans(UI.Font.body),
                                 color: RV.secondary)
            head.lineBreakMode = .byTruncatingTail
            head.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            var left: [NSView] = [head]
            if row.changed {
                left.append(lineLabel("passage changed", font: RV.sans(UI.Font.caption, .semibold), color: RV.orange))
            }
            let edit = WorkflowButton(title: "Edit", style: .secondary, size: .small, target: self, action: #selector(editTapped))
            edit.tag = i
            let delete = WorkflowButton(title: "Delete", style: .secondary, size: .small, target: self, action: #selector(deleteTapped))
            delete.tag = i
            let bar = detailBar(left, [edit, delete])
            bar.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
            let body = WrapLabel(row.text, font: RV.sans(UI.Font.base), color: RV.text)
            let item = NSStackView(views: [bar, body])
            item.orientation = .vertical
            item.alignment = .leading
            item.spacing = 2
            stack.addArrangedSubview(item)
            item.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            bar.widthAnchor.constraint(equalTo: item.widthAnchor).isActive = true
            body.widthAnchor.constraint(equalTo: item.widthAnchor).isActive = true
        }
        isHidden = rows.isEmpty
    }

    @objc private func editTapped(_ sender: NSButton) { onEdit?(sender.tag) }
    @objc private func deleteTapped(_ sender: NSButton) { onDelete?(sender.tag) }
}
