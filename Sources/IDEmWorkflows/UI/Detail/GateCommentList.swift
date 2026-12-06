import AppKit
import IDEmCodeReview
import IDEmCore

/// The passage comments drafted at an approval gate: per comment the artifact and quoted passage, a "passage changed"
/// badge when the passage is no longer in the file, the comment, and Edit and Delete. Hidden when there are none.
@MainActor final class GateCommentList: NSView {
    struct Row: Equatable {
        var artifact: String
        var quote: String
        var text: String
        var changed: Bool
    }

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
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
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
            let edit = FlatButton(title: "Edit", style: .secondary, size: .small, target: self, action: #selector(editTapped))
            edit.tag = i
            let delete = FlatButton(title: "Delete", style: .secondary, size: .small, target: self, action: #selector(deleteTapped))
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
