import AppKit
import IDEmCore

@MainActor
final class GridTableView: NSTableView {
    var onCopy: (() -> Void)?
    @objc func copy(_ sender: Any?) { onCopy?() }
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) { return !selectedRowIndexes.isEmpty }
        return super.validateUserInterfaceItem(item)
    }
}

/// Results grid: dynamic columns, monospaced cells, dimmed NULLs, copy and export menus.
@MainActor
final class ResultsGridView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    private let scroll = NSScrollView()
    private let table = GridTableView()
    private(set) var result = QueryResult()
    var tableNameHint: String = "table_name"
    private var font: NSFont = .monospacedSystemFont(ofSize: 12, weight: .regular)
    private var popover: NSPopover?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.documentView = table
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        table.dataSource = self
        table.delegate = self
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = true
        table.allowsColumnResizing = true
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.gridStyleMask = [.solidVerticalGridLineMask]
        table.rowHeight = 18
        table.intercellSpacing = NSSize(width: 6, height: 1)
        table.target = self
        table.doubleAction = #selector(doubleClicked(_:))
        table.onCopy = { [weak self] in self?.copySelection(as: .tsv) }
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
    }
    required init?(coder: NSCoder) { fatalError() }

    func applySettings(_ s: AppSettings) {
        font = NSFont(name: s.fontName, size: max(10, s.fontSize - 1)) ?? .monospacedSystemFont(ofSize: max(10, s.fontSize - 1), weight: .regular)
        table.rowHeight = ceil(font.boundingRectForFont.height) + 2
        table.reloadData()
    }

    func show(_ r: QueryResult) {
        result = r
        while let c = table.tableColumns.last { table.removeTableColumn(c) }
        let numbered = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("#"))
        numbered.title = "#"; numbered.width = 44; numbered.minWidth = 30
        table.addTableColumn(numbered)
        let sample = r.rows.prefix(60)
        for (i, name) in r.columns.enumerated() {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c\(i)"))
            col.title = name
            col.minWidth = 40
            var w = CGFloat(name.count) * 8 + 20
            for row in sample where i < row.count {
                if let v = row[i] { w = max(w, CGFloat(min(v.prefix(60).count, 60)) * (font.maximumAdvancement.width) + 16) }
            }
            col.width = min(max(w, 60), 420)
            col.headerToolTip = i < r.columnTypes.count ? r.columnTypes[i] : nil
            table.addTableColumn(col)
        }
        table.reloadData()
        if table.numberOfRows > 0 { table.scrollRowToVisible(0) }
        table.scrollColumnToVisible(0)
    }

    // MARK: Data source

    func numberOfRows(in tableView: NSTableView) -> Int { result.rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn else { return nil }
        let id = tableColumn.identifier
        let cell: NSTextField
        if let c = tableView.makeView(withIdentifier: NSUserInterfaceItemIdentifier("cell"), owner: nil) as? NSTextField { cell = c }
        else {
            cell = NSTextField(labelWithString: "")
            cell.identifier = NSUserInterfaceItemIdentifier("cell")
            cell.lineBreakMode = .byTruncatingTail
            cell.cell?.usesSingleLineMode = true
        }
        cell.font = font
        if id.rawValue == "#" {
            cell.stringValue = String(row + 1)
            cell.textColor = .tertiaryLabelColor
            cell.alignment = .right
            return cell
        }
        cell.alignment = .left
        guard let idx = Int(id.rawValue.dropFirst()), row < result.rows.count, idx < result.rows[row].count else { return cell }
        if let v = result.rows[row][idx] {
            cell.stringValue = v.count > 2000 ? String(v.prefix(2000)) + "…" : v.replacingOccurrences(of: "\n", with: "⏎")
            cell.textColor = .labelColor
        } else {
            cell.stringValue = "NULL"
            cell.textColor = .tertiaryLabelColor
        }
        return cell
    }

    // MARK: Interaction

    @objc private func doubleClicked(_ sender: Any?) {
        let row = table.clickedRow, col = table.clickedColumn
        guard row >= 0, col > 0, let value = cellValue(row: row, tableColumn: col) else { return }
        showPopover(value, row: row, col: col)
    }

    private func cellValue(row: Int, tableColumn col: Int) -> String?? {
        guard col >= 1, col - 1 < result.columns.count, row >= 0, row < result.rows.count else { return nil }
        let r = result.rows[row]
        return col - 1 < r.count ? .some(r[col - 1]) : nil
    }

    private func showPopover(_ value: String?, row: Int, col: Int) {
        popover?.close()
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 460, height: 260))
        text.isEditable = false
        text.font = font
        var shown = value ?? "NULL"
        if let v = value, let d = v.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: d),
           obj is [Any] || obj is [String: Any],
           let pd = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
           let ps = String(data: pd, encoding: .utf8) { shown = ps }
        text.string = shown
        if value == nil { text.textColor = .tertiaryLabelColor }
        let sv = NSScrollView(frame: text.frame)
        sv.documentView = text
        sv.hasVerticalScroller = true
        text.autoresizingMask = [.width]
        let vc = NSViewController(); vc.view = sv
        let p = NSPopover()
        p.contentViewController = vc
        p.behavior = .transient
        let rect = table.frameOfCell(atColumn: col, row: row)
        p.show(relativeTo: rect, of: table, preferredEdge: .maxY)
        popover = p
    }

    enum Format { case tsv, csv, json, insert }

    private func selectedRowIndices() -> [Int] {
        let sel = table.selectedRowIndexes
        return sel.isEmpty ? [] : Array(sel)
    }

    func copySelection(as f: Format) {
        var idx = selectedRowIndices()
        if idx.isEmpty { idx = Array(0..<result.rows.count) }
        guard !idx.isEmpty else { return }
        let text: String
        switch f {
        case .tsv: text = ResultExport.tsv(result, rows: idx, header: false)
        case .csv: text = ResultExport.csv(result, rows: idx)
        case .json: text = ResultExport.json(result, rows: idx)
        case .insert: text = ResultExport.insertSQL(result, table: tableNameHint, rows: idx)
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func copyCell(_ sender: Any?) {
        guard let v = cellValue(row: table.clickedRow, tableColumn: table.clickedColumn) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(v ?? "", forType: .string)
    }
    @objc private func copyTSV(_ s: Any?) { copySelection(as: .tsv) }
    @objc private func copyTSVHeader(_ s: Any?) {
        var idx = selectedRowIndices(); if idx.isEmpty { idx = Array(0..<result.rows.count) }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ResultExport.tsv(result, rows: idx, header: true), forType: .string)
    }
    @objc private func copyCSV(_ s: Any?) { copySelection(as: .csv) }
    @objc private func copyJSON(_ s: Any?) { copySelection(as: .json) }
    @objc private func copyInsert(_ s: Any?) { copySelection(as: .insert) }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        // Right-click on an unselected row selects it.
        let r = table.clickedRow
        if r >= 0, !table.selectedRowIndexes.contains(r) { table.selectRowIndexes([r], byExtendingSelection: false) }
        let hasRows = !result.rows.isEmpty
        func item(_ t: String, _ a: Selector) {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: ""); i.target = self; i.isEnabled = hasRows; menu.addItem(i)
        }
        item("Copy Cell", #selector(copyCell(_:)))
        menu.addItem(.separator())
        item("Copy Rows (TSV)", #selector(copyTSV(_:)))
        item("Copy Rows with Header", #selector(copyTSVHeader(_:)))
        item("Copy as CSV", #selector(copyCSV(_:)))
        item("Copy as JSON", #selector(copyJSON(_:)))
        item("Copy as SQL INSERT", #selector(copyInsert(_:)))
    }
}
