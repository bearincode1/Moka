import AppKit

/// Minimal multi-column, attributed-text table used by the review panel.
@MainActor final class ReviewTextTable: NSScrollView, NSTableViewDataSource, NSTableViewDelegate {
    let table = NSTableView()
    var rows: [[NSAttributedString]] = [] { didSet { table.reloadData() } }
    var onSelect: ((Int?) -> Void)?
    var onDoubleClick: ((Int) -> Void)?

    init(columns: [(title: String, width: CGFloat)], rowHeight: CGFloat, header: Bool = true) {
        super.init(frame: .zero)
        for (i, c) in columns.enumerated() {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c\(i)"))
            col.title = c.title
            col.width = c.width
            col.resizingMask = i == columns.count - 1 ? .autoresizingMask : .userResizingMask
            table.addTableColumn(col)
        }
        table.headerView = header ? NSTableHeaderView() : nil
        table.rowHeight = rowHeight
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(doubleClicked)
        documentView = table
        hasVerticalScroller = true
        borderType = .bezelBorder
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.defaultLow, for: .vertical)
        setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    }
    required init?(coder: NSCoder) { fatalError() }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let idx = Int(tableColumn.identifier.rawValue.dropFirst()), row < rows.count,
              idx < rows[row].count else { return nil }
        let id = NSUserInterfaceItemIdentifier("cell")
        let f: NSTextField
        if let r = tableView.makeView(withIdentifier: id, owner: nil) as? NSTextField { f = r }
        else {
            f = NSTextField(labelWithString: "")
            f.identifier = id
            f.lineBreakMode = .byTruncatingTail
            f.maximumNumberOfLines = 0
            f.cell?.wraps = false
            f.cell?.truncatesLastVisibleLine = true
        }
        f.attributedStringValue = rows[row][idx]
        return f
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let r = table.selectedRow
        onSelect?(r >= 0 ? r : nil)
    }

    @objc private func doubleClicked() { if table.clickedRow >= 0 { onDoubleClick?(table.clickedRow) } }
}
