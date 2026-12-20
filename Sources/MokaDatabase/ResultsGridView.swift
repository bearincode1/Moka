import AppKit
import MokaCore
import UniformTypeIdentifiers

@MainActor
final class GridTableView: NSTableView {
    var onCopy: (() -> Void)?
    var onEnter: (() -> Bool)?
    var onAddRow: (() -> Bool)?
    var onDeleteRows: (() -> Bool)?
    @objc func copy(_ sender: Any?) { onCopy?() }
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) { return numberOfRows > 0 }
        return super.validateUserInterfaceItem(item)
    }
    override func keyDown(with event: NSEvent) {
        let plain = event.modifierFlags.intersection([.command, .control, .option]).isEmpty
        if plain, event.keyCode == 36 || event.keyCode == 76, onEnter?() == true { return }
        super.keyDown(with: event)
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let mods = event.modifierFlags.intersection([.command, .shift, .control, .option])
        if mods == .command {
            if event.charactersIgnoringModifiers == "n", onAddRow?() == true { return true }
            if event.keyCode == 51 || event.keyCode == 117, onDeleteRows?() == true { return true }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// What the grid may do with a result.
enum GridEditability {
    case none
    case readOnly(String)
    case editable(EditableTable)
}

/// Results grid: dynamic columns, monospaced cells, dimmed NULLs, copy and export menus,
/// and (for single-table MySQL results with a key) PhpStorm-style inline editing.
@MainActor
final class ResultsGridView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate, NSTextFieldDelegate {
    private var presentation = ResultPresentation()
    private let filter = ChromeSearchField()
    private let browseBar = NSStackView()
    private let countLabel = NSTextField(labelWithString: "")
    private lazy var transposeButton = NSButton(checkboxWithTitle: "Transpose", target: self, action: #selector(changeOrientation))
    private let copyFormatButton = FlatMenuButton(tip: "Format for copying rows (⌘C)")
    private lazy var exportButton = FolioIconButton(symbol: "square.and.arrow.down", tip: "Export matching query records…", target: self, action: #selector(chooseExport(_:)))
    private lazy var previous = FolioIconButton(symbol: "chevron.left", tip: "Previous records", target: self, action: #selector(previousPage))
    private lazy var next = FolioIconButton(symbol: "chevron.right", tip: "Next records", target: self, action: #selector(nextPage))
    private let scroll = NSScrollView()
    private let table = GridTableView()
    private(set) var result = QueryResult()
    var tableNameHint: String = "table_name"
    private var font: NSFont = UI.Font.monoUI(12)
    private var popover: NSPopover?

    // Editing
    private(set) var model: PendingChangeModel?
    private var readOnlyNote: String?
    /// Runs the statements in a transaction; set by the console.
    var submitHandler: (([EditStatement]) async throws -> SubmitReport)?
    /// Called after a successful submit (the console re-runs the query).
    var onSubmitted: ((SubmitReport) -> Void)?
    private var submitting = false
    private var editingCell: (row: Int, col: Int)?
    private var editInitial = ""
    private var editCancelled = false

    private let bar = NSStackView()
    private let noteLabel = NSTextField(labelWithString: "")
    private let barBox = ThemedView()
    private lazy var addButton = FolioIconButton(symbol: "plus", tip: "Add row (⌘N)", target: self, action: #selector(addRowAction))
    private lazy var deleteButton = FolioIconButton(symbol: "minus", tip: "Mark selected rows for deletion (⌘⌫)", target: self, action: #selector(deleteRowsAction))
    private lazy var submitButton = RoastButton.folio("Submit (⌘↩)", .primary, compact: true, target: self, action: #selector(submitAction))
    private lazy var revertButton = RoastButton.folio("Revert", .secondary, compact: true, target: self, action: #selector(revertAction))
    private lazy var previewButton = RoastButton.folio("Preview SQL…", .secondary, compact: true, target: self, action: #selector(previewAction))
    private var barHeight: NSLayoutConstraint!

    var isEditable: Bool { model != nil }
    var hasPendingChanges: Bool { model?.hasChanges ?? false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.documentView = table
        scroll.translatesAutoresizingMaskIntoConstraints = false
        bar.translatesAutoresizingMaskIntoConstraints = false
        barBox.bottomBorder = true
        barBox.translatesAutoresizingMaskIntoConstraints = false
        let bars = NSStackView(views: [browseBar, bar])
        bars.orientation = .vertical
        bars.alignment = .leading
        bars.spacing = 0
        bars.translatesAutoresizingMaskIntoConstraints = false
        barBox.addSubview(bars)
        addSubview(barBox)
        scroll.drawsBackground = true
        scroll.backgroundColor = DBChrome.editor
        addSubview(scroll)
        barHeight = barBox.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            bars.leadingAnchor.constraint(equalTo: barBox.leadingAnchor), bars.trailingAnchor.constraint(equalTo: barBox.trailingAnchor),
            bars.topAnchor.constraint(equalTo: barBox.topAnchor), bars.bottomAnchor.constraint(equalTo: barBox.bottomAnchor),
            browseBar.widthAnchor.constraint(equalTo: bars.widthAnchor), bar.widthAnchor.constraint(equalTo: bars.widthAnchor),
            barBox.leadingAnchor.constraint(equalTo: leadingAnchor), barBox.trailingAnchor.constraint(equalTo: trailingAnchor),
            barBox.topAnchor.constraint(equalTo: topAnchor), barHeight,
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: barBox.bottomAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setupBar()
        table.dataSource = self
        table.delegate = self
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = true
        table.allowsColumnResizing = true
        table.usesAlternatingRowBackgroundColors = false
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.backgroundColor = DBChrome.editor
        table.gridColor = DBChrome.gridLine
        table.gridStyleMask = [.solidVerticalGridLineMask, .solidHorizontalGridLineMask]
        table.rowHeight = 24
        table.intercellSpacing = NSSize(width: 6, height: 1)
        table.selectionHighlightStyle = .regular
        table.headerView = nil   // shown with the first result (rebuildColumns)
        table.target = self
        table.doubleAction = #selector(doubleClicked(_:))
        table.onCopy = { [weak self] in self?.copySelection() }
        table.onEnter = { [weak self] in self?.enterPressed() ?? false }
        table.onAddRow = { [weak self] in self?.addRow() ?? false }
        table.onDeleteRows = { [weak self] in self?.deleteSelectedRows() ?? false }
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
    }
    required init?(coder: NSCoder) { fatalError() }

    private func setupBar() {
        filter.placeholderString = "Search results"
        filter.sendsSearchStringImmediately = true
        filter.target = self
        filter.action = #selector(filterChanged)
        filter.setContentHuggingPriority(.defaultLow, for: .horizontal)
        filter.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        countLabel.font = UI.Font.monoUI(11.5)
        countLabel.textColor = DBChrome.secondary
        transposeButton.font = UI.Font.ui(12)
        transposeButton.contentTintColor = DBChrome.secondary
        copyFormatButton.setItems(ResultFormat.allCases.filter(\.isClipboard).map { ($0.title, $0) })
        syncCopyFormat()
        NotificationCenter.default.addObserver(self, selector: #selector(syncCopyFormat), name: CopyPreference.changed, object: nil)
        copyFormatButton.onSelect = { [weak self] i in
            if let f = self?.copyFormatButton.items[i].object as? ResultFormat { CopyPreference.format = f }
        }
        copyFormatButton.footerItems = { [weak self] in
            guard let self else { return [] }
            let item = NSMenuItem(title: "Include header", action: #selector(toggleCopyHeader(_:)), keyEquivalent: "")
            item.target = self
            item.state = CopyPreference.includeHeader ? .on : .off
            return [item]
        }
        browseBar.orientation = .horizontal
        browseBar.alignment = .centerY
        browseBar.spacing = 6
        browseBar.edgeInsets = NSEdgeInsets(top: 3, left: 8, bottom: 3, right: 8)
        for view in [filter, countLabel, previous, next, transposeButton, copyFormatButton, exportButton] as [NSView] {
            browseBar.addArrangedSubview(view)
        }
        bar.orientation = .horizontal
        bar.alignment = .centerY
        bar.spacing = 6
        bar.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        noteLabel.font = UI.Font.ui(12)
        noteLabel.textColor = DBChrome.secondary
        noteLabel.lineBreakMode = .byTruncatingTail
        noteLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for v in [noteLabel, NSView(), addButton, deleteButton, previewButton, revertButton, submitButton] { bar.addArrangedSubview(v) }
        bar.views[1].setContentHuggingPriority(.init(1), for: .horizontal)
        updateBar()
    }

    func applySettings(_ s: AppSettings) {
        font = NSFont(name: s.fontName, size: max(10, s.fontSize - 1)) ?? UI.Font.monoUI(max(10, s.fontSize - 1))
        table.rowHeight = max(24, ceil(font.boundingRectForFont.height) + 6)
        table.reloadData()
    }

    func show(_ r: QueryResult, editing: GridEditability = .none) {
        endEditingQuietly()
        popover?.close()
        result = r
        model = nil
        readOnlyNote = nil
        switch editing {
        case .none: break
        case .readOnly(let why): readOnlyNote = why
        case .editable(let t): model = PendingChangeModel(table: t, rows: r.rows)
        }
        filter.stringValue = ""
        presentation.page = 0
        refreshPresentation()
    }

    @objc private func filterChanged() {
        presentation.page = 0
        table.deselectAll(nil)
        refreshPresentation(rebuild: presentation.transposed)
    }

    @objc private func changeOrientation() {
        presentation.transposed = transposeButton.state == .on
        refreshPresentation()
    }

    @objc private func previousPage() { presentation.page -= 1; refreshPresentation() }
    @objc private func nextPage() { presentation.page += 1; refreshPresentation() }

    private func display(record: Int, field: Int) -> CellDisplay {
        if let model { return model.display(row: record, col: field) }
        let row = result.rows[record]
        return .value(row.indices.contains(field) ? row[field] : nil)
    }

    private func value(record: Int, field: Int) -> String? {
        switch display(record: record, field: field) {
        case .value(let value): return value
        case .defaultValue: return "DEFAULT"
        case .blank: return ""
        }
    }

    private func refreshPresentation(rebuild: Bool = true) {
        popover?.close()
        let count = model?.rowCount ?? result.rows.count
        presentation.update(count: count, filter: filter.stringValue) { record, term in
            if model?.hasChanges != true {
                return result.rows[record].contains { ($0 ?? "NULL").localizedCaseInsensitiveContains(term) }
            }
            return result.columns.indices.contains { (value(record: record, field: $0) ?? "NULL").localizedCaseInsensitiveContains(term) }
        }
        if rebuild {
            table.deselectAll(nil)
            rebuildColumns()
        }
        table.reloadData()
        updateBar()
    }

    /// The column header, taken off the grid while there is no result so an empty grid shows no header band.
    private let gridHeader = FlatHeaderView(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
    var headerShownForTesting: Bool { table.headerView != nil }

    private func rebuildColumns() {
        let r = result
        table.headerView = r.columns.isEmpty ? nil : gridHeader
        while let c = table.tableColumns.last { table.removeTableColumn(c) }
        let numbered = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("#"))
        numbered.title = presentation.transposed ? "Field" : "#"
        numbered.headerCell = FlatHeaderCell(textCell: numbered.title)
        numbered.width = presentation.transposed ? min(300, CGFloat(r.columns.map(\.count).max() ?? 8) * 8 + 20) : 44
        numbered.minWidth = 30
        table.addTableColumn(numbered)
        if presentation.transposed {
            for i in 0..<presentation.pageCount {
                guard let record = presentation.record(at: presentation.pageStart + i) else { continue }
                let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c\(i)"))
                column.title = "Row \(record + 1)"
                column.headerCell = FlatHeaderCell(textCell: column.title)
                column.width = 150
                table.addTableColumn(column)
            }
            return
        }
        let sample = r.rows.prefix(60)
        for (i, name) in r.columns.enumerated() {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c\(i)"))
            col.title = name
            col.headerCell = FlatHeaderCell(textCell: name)
            col.minWidth = 40
            var w = CGFloat(name.count) * 8 + 20
            for row in sample where i < row.count {
                if let v = row[i] { w = max(w, CGFloat(min(v.prefix(60).count, 60)) * (font.maximumAdvancement.width) + 16) }
            }
            col.width = min(max(w, 60), 420)
            col.headerToolTip = i < r.columnTypes.count ? r.columnTypes[i] : nil
            table.addTableColumn(col)
        }

    }

    // MARK: Toolbar

    private func updateBar() {
        let editable = model != nil
        let showBar = !result.columns.isEmpty
        browseBar.isHidden = !showBar
        let editBarVisible = editable || readOnlyNote != nil
        bar.isHidden = !editBarVisible
        barHeight.constant = showBar ? (editBarVisible ? 68 : 32) : 0
        let paging = presentation.transposed && presentation.recordCount > ResultPresentation.pageSize
        previous.isHidden = !paging
        next.isHidden = !paging
        previous.isEnabled = presentation.page > 0
        next.isEnabled = presentation.pageStart + presentation.pageCount < presentation.recordCount
        countLabel.stringValue = paging ? "\(presentation.pageStart + 1)–\(presentation.pageStart + presentation.pageCount) of \(presentation.recordCount)" : "\(presentation.recordCount) rows"
        exportButton.isEnabled = showBar
        barBox.isHidden = !showBar
        for b in [addButton, deleteButton, submitButton, revertButton, previewButton] { b.isHidden = !editable }
        if let m = model {
            let n = m.changeCount
            noteLabel.stringValue = n == 0 ? "Editable: \(m.table.qualifiedName) · key (\(m.table.keyColumns.joined(separator: ", ")))"
                : "\(n) pending change\(n == 1 ? "" : "s")"
            noteLabel.textColor = n == 0 ? DBChrome.secondary : DBChrome.lagoon
            submitButton.isEnabled = n > 0 && !submitting
            revertButton.isEnabled = n > 0 && !submitting
            previewButton.isEnabled = n > 0
            addButton.isHidden = presentation.transposed
            deleteButton.isHidden = presentation.transposed
            deleteButton.isEnabled = !table.selectedRowIndexes.isEmpty
        } else if let why = readOnlyNote {
            noteLabel.stringValue = "read-only: \(why)"
            noteLabel.textColor = DBChrome.secondary
        }
        noteLabel.toolTip = noteLabel.stringValue
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if model != nil { deleteButton.isEnabled = !table.selectedRowIndexes.isEmpty }
    }

    // MARK: Data source

    func numberOfRows(in tableView: NSTableView) -> Int {
        presentation.transposed ? result.columns.count : presentation.recordCount
    }

    private enum Look { case normal, modified, added, deleted }

    private func style(_ cell: NSTextField, text: String, look: Look, dim: Bool) {
        switch look {
        case .normal:
            cell.drawsBackground = false
            if dim {
                cell.attributedStringValue = NSAttributedString(string: text, attributes: [
                    .font: font, .foregroundColor: DBChrome.secondary, .obliqueness: 0.2])
            } else {
                cell.stringValue = text
                cell.font = font
                cell.textColor = DBChrome.text
            }
        // Pending edits use the theme's diff roles: modified lagoon, added meadow, deleted poppy (low-alpha washes).
        case .modified:
            cell.stringValue = text
            cell.font = UI.Font.monoUI(font.pointSize, .bold)
            cell.textColor = DBChrome.lagoon
            cell.drawsBackground = true
            cell.backgroundColor = DBChrome.lagoon.withAlphaComponent(0.10)
        case .added:
            cell.stringValue = text
            cell.font = font
            cell.textColor = dim ? DBChrome.green.withAlphaComponent(0.6) : DBChrome.green
            cell.drawsBackground = true
            cell.backgroundColor = DBChrome.green.withAlphaComponent(0.12)
        case .deleted:
            cell.attributedStringValue = NSAttributedString(string: text, attributes: [
                .font: font, .foregroundColor: DBChrome.poppy, .strikethroughStyle: NSUnderlineStyle.single.rawValue])
            cell.drawsBackground = true
            cell.backgroundColor = DBChrome.poppy.withAlphaComponent(0.12)
        }
    }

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
            cell.delegate = self
        }
        cell.isEditable = false
        cell.font = font
        cell.alignment = .left
        if id.rawValue == "#" {
            if presentation.transposed {
                guard result.columns.indices.contains(row) else { return nil }
                style(cell, text: result.columns[row], look: .normal, dim: false)
            } else {
                guard let record = presentation.record(at: row) else { return nil }
                let added = model?.isNew(record) == true
                let deleted = model?.isDeleted(record) == true
                style(cell, text: added ? "+" : String(record + 1), look: deleted ? .deleted : added ? .added : .normal, dim: false)
                cell.alignment = .right
            }
            return cell
        }
        guard let column = Int(id.rawValue.dropFirst()),
              let source = presentation.cell(row: row, column: column, fields: result.columns.count) else { return nil }
        let look: Look
        if model?.isDeleted(source.record) == true { look = .deleted }
        else if model?.isNew(source.record) == true { look = .added }
        else if model?.isModified(row: source.record, col: source.field) == true { look = .modified }
        else { look = .normal }
        switch display(record: source.record, field: source.field) {
        case .value(let value?):
            let text = value.prefix(2000).replacingOccurrences(of: "\n", with: "⏎")
            style(cell, text: value.count > 2000 ? text + "…" : text, look: look, dim: false)
        case .value(nil): style(cell, text: "NULL", look: look, dim: true)
        case .defaultValue: style(cell, text: "DEFAULT", look: look, dim: true)
        case .blank: style(cell, text: "", look: look, dim: false)
        }
        return cell
    }

    // MARK: Interaction

    @objc private func doubleClicked(_ sender: Any?) {
        let row = table.clickedRow, col = table.clickedColumn
        guard sourceCell(row: row, tableColumn: col) != nil else { return }
        if model != nil { beginEdit(row: row, col: col); return }
        guard let value = cellValue(row: row, tableColumn: col) else { return }
        showPopover(value, row: row, col: col)
    }

    private func sourceCell(row: Int, tableColumn: Int) -> (record: Int, field: Int)? {
        guard table.tableColumns.indices.contains(tableColumn),
              let index = Int(table.tableColumns[tableColumn].identifier.rawValue.dropFirst()) else { return nil }
        return presentation.cell(row: row, column: index, fields: result.columns.count)
    }

    private func cellValue(row: Int, tableColumn: Int) -> String?? {
        guard let source = sourceCell(row: row, tableColumn: tableColumn) else { return nil }
        return .some(value(record: source.record, field: source.field))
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

    // MARK: Editing

    private func enterPressed() -> Bool {
        guard model != nil else { return false }
        let row = table.selectedRow
        guard row >= 0 else { return false }
        var col = table.selectedColumn
        if col < 1 { col = 1 }
        guard col < table.numberOfColumns else { return false }
        beginEdit(row: row, col: col)
        return true
    }

    private func rawText(row: Int, col: Int) -> String {
        guard let m = model, case .value(let v?) = m.display(row: row, col: col) else { return "" }
        return v
    }

    private func isBlobPlaceholder(row: Int, col: Int) -> Bool {
        guard let m = model, !m.isNew(row), !m.isModified(row: row, col: col),
              let v = m.original(row: row, col: col) else { return false }
        return v.hasPrefix("<BLOB ") && v.hasSuffix(" bytes>") && SQLLiteral.isBinary(type: m.table.columns[col].type)
    }

    func beginEdit(row: Int, col tableCol: Int) {
        guard let m = model, let source = sourceCell(row: row, tableColumn: tableCol) else { return }
        let col = source.field
        if m.isDeleted(source.record) { NSSound.beep(); return }
        if isBlobPlaceholder(row: source.record, col: col) { NSSound.beep(); noteLabel.stringValue = "read-only: large binary values cannot be edited here"; return }
        endEditingQuietly()
        let raw = rawText(row: source.record, col: col)
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
        table.scrollColumnToVisible(tableCol)
        if raw.contains("\n") || raw.count > 2000 { showEditorPopover(raw, row: row, col: tableCol); return }
        guard let field = table.view(atColumn: tableCol, row: row, makeIfNecessary: true) as? NSTextField else { return }
        field.isEditable = true
        field.drawsBackground = true
        field.backgroundColor = UI.dynamic { $0.editor }
        field.textColor = .labelColor
        field.font = font
        field.stringValue = raw
        editingCell = (source.record, source.field)
        editInitial = raw
        editCancelled = false
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    private func showEditorPopover(_ initial: String, row: Int, col: Int) {
        popover?.close()
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 460, height: 230))
        text.isEditable = true
        text.isRichText = false
        text.font = font
        text.string = initial
        text.autoresizingMask = [.width]
        let sv = NSScrollView(frame: NSRect(x: 0, y: 30, width: 460, height: 230))
        sv.documentView = text
        sv.hasVerticalScroller = true
        sv.autoresizingMask = [.width, .height]
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 460, height: 260))
        container.addSubview(sv)
        let apply = RoastButton.folio("Apply", .primary, compact: true, target: nil, action: nil)
        apply.translatesAutoresizingMaskIntoConstraints = true
        apply.frame = NSRect(x: 380, y: 2, width: 76, height: UI.Control.small)
        apply.autoresizingMask = [.minXMargin]
        container.addSubview(apply)
        let vc = NSViewController(); vc.view = container
        let p = NSPopover()
        p.contentViewController = vc
        p.behavior = .semitransient
        guard let source = sourceCell(row: row, tableColumn: col) else { return }
        let handler = PopoverApply { [weak self, weak p] in
            self?.commit(row: source.record, col: source.field, text: text.string, initial: initial)
            p?.close()
        }
        apply.target = handler; apply.action = #selector(PopoverApply.fire)
        objc_setAssociatedObject(apply, &PopoverApply.key, handler, .OBJC_ASSOCIATION_RETAIN)
        p.show(relativeTo: table.frameOfCell(atColumn: col, row: row), of: table, preferredEdge: .maxY)
        popover = p
    }

    private func endEditingQuietly() {
        if editingCell != nil { editCancelled = true; window?.makeFirstResponder(table) }
    }

    private func commit(row: Int, col: Int, text: String, initial: String) {
        guard model != nil, text != initial else { return }
        model!.set(row: row, col: col, to: .text(text))
        refreshPresentation(rebuild: presentation.transposed && presentation.matches != nil)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)), editingCell != nil {
            editCancelled = true
            window?.makeFirstResponder(table)
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, let cell = editingCell else { return }
        editingCell = nil
        field.isEditable = false
        let cancelled = editCancelled
        editCancelled = false
        if !cancelled { commit(row: cell.row, col: cell.col, text: field.stringValue, initial: editInitial) }
        table.reloadData()
        let movement = (obj.userInfo?["NSTextMovement"] as? Int) ?? 0
        if movement == NSReturnTextMovement || movement == NSTabTextMovement || cancelled {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window?.firstResponder !== self.table else { return }
                self.window?.makeFirstResponder(self.table)
            }
        }
    }

    private func setCells(_ e: CellEdit, rows: [Int], col tableCol: Int) {
        guard let model else { return }
        let cells = rows.compactMap { sourceCell(row: $0, tableColumn: tableCol) }
        if case .null = e, cells.contains(where: { !model.table.columns[$0.field].nullable }) { NSSound.beep(); return }
        for source in cells { self.model?.set(row: source.record, col: source.field, to: e) }
        refreshPresentation(rebuild: presentation.transposed)
    }

    @objc private func setNullAction(_ s: Any?) { setCells(.null, rows: menuRows, col: menuCol) }
    @objc private func setDefaultAction(_ s: Any?) { setCells(.defaultValue, rows: menuRows, col: menuCol) }
    @objc private func editCellAction(_ s: Any?) { beginEdit(row: menuRow, col: menuCol) }
    @objc private func viewCellAction(_ s: Any?) {
        guard let v = cellValue(row: menuRow, tableColumn: menuCol) else { return }
        showPopover(v, row: menuRow, col: menuCol)
    }
    @objc private func addRowAction() { _ = addRow() }
    @objc private func deleteRowsAction() { _ = deleteSelectedRows() }
    @objc private func revertRowAction(_ s: Any?) {
        guard model != nil else { return }
        for r in menuRows.compactMap(presentation.record(at:)).sorted(by: >) { model!.revert(row: r) }
        refreshPresentation()
    }
    @objc private func revertAction() {
        guard model != nil else { return }
        endEditingQuietly()
        model!.revertAll()
        refreshPresentation()
    }

    @discardableResult
    func addRow() -> Bool {
        guard model != nil, !submitting, !presentation.transposed else { return false }
        endEditingQuietly()
        filter.stringValue = ""
        let r = model!.addRow()
        refreshPresentation()
        table.selectRowIndexes([r], byExtendingSelection: false)
        table.scrollRowToVisible(r)
        updateBar()
        if result.columns.count > 0 { beginEdit(row: r, col: 1) }
        return true
    }

    @discardableResult
    func deleteSelectedRows() -> Bool {
        guard model != nil, !submitting, !presentation.transposed else { return false }
        let rows = table.selectedRowIndexes.compactMap(presentation.record(at:))
        guard !rows.isEmpty else { return false }
        model!.delete(rows: rows)
        refreshPresentation()
        return true
    }

    // MARK: Submit / preview

    @objc private func submitAction() { submit() }

    func submit() {
        guard let m = model, m.hasChanges, !submitting, let handler = submitHandler else { return }
        endEditingQuietly()
        let statements = m.statements()
        submitting = true
        updateBar()
        Task { [weak self] in
            do {
                let report = try await handler(statements)
                guard let self else { return }
                self.submitting = false
                self.model?.revertAll()
                self.refreshPresentation()
                self.onSubmitted?(report)
            } catch {
                guard let self else { return }
                self.submitting = false
                self.updateBar()
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Could not submit changes"
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: "OK")
                if let w = self.window { alert.beginSheetModal(for: w, completionHandler: { _ in }) } else { alert.runModal() }
            }
        }
    }

    /// True when the first responder is the table or its inline editor.
    var containsFirstResponder: Bool {
        guard var r = window?.firstResponder else { return false }
        if let t = r as? NSText, let d = t.delegate as? NSResponder { r = d }
        guard var v = r as? NSView else { return false }
        while true { if v === table { return true }; guard let s = v.superview else { return false }; v = s }
    }

    @objc private func previewAction() {
        guard let m = model, m.hasChanges else { return }
        let form = FormPanel(title: "SQL to be executed", message: "Runs in a single transaction on the console's connection.",
                             fields: [.longText(initial: m.previewScript(), editable: false, mono: true, height: 260)],
                             confirm: "Close", cancel: nil, alternate: "Copy", width: 680)
        let done: (FormResult?) -> Void = { r in
            if r?.alternate == true {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(m.previewScript(), forType: .string)
            }
        }
        if let w = window { form.begin(for: w, completion: done) } else { done(form.runModal()) }
    }

    // MARK: Copy / menu

    var copyFormatTitleForTesting: String { copyFormatButton.items[copyFormatButton.selectedIndex].title }

    @objc private func syncCopyFormat() {
        copyFormatButton.select(ResultFormat.allCases.filter(\.isClipboard).firstIndex(of: CopyPreference.format) ?? 0)
    }

    @objc private func toggleCopyHeader(_ sender: NSMenuItem) { CopyPreference.includeHeader.toggle() }

    @objc private func chooseExport(_ sender: NSButton) {
        let menu = NSMenu()
        let order: [ResultFormat] = [.xlsx, .csv, .tsv, .json, .insert, .textTable]
        for format in order {
            let item = menu.addItem(withTitle: "\(format.title)…", action: #selector(saveResults(_:)), keyEquivalent: "")
            item.representedObject = format.rawValue
            item.target = self
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 2), in: sender)
    }

    /// Records an export covers: the selected rows, or every matching row when nothing is selected.
    /// In the transposed view the selection holds fields, so exports then cover all matching rows.
    private var exportRecords: [Int]? {
        let selected = table.selectedRowIndexes
        if presentation.transposed || selected.isEmpty { return presentation.matches }
        return selected.compactMap(presentation.record(at:))
    }

    nonisolated private static func encodeExport(_ format: ResultFormat, _ r: QueryResult, records: [Int]?, table: String) -> Data {
        if format == .xlsx {
            return XLSXWriter.workbook(r, rows: records, sheetName: XLSXWriter.sanitizedSheetName(table == "table_name" ? "" : table))
        }
        return Data(format.encode(r, records: records, table: table).utf8)
    }

    /// The bytes `saveResults` writes for `format`.
    func exportData(_ format: ResultFormat) -> Data {
        Self.encodeExport(format, result, records: exportRecords, table: tableNameHint)
    }

    @objc private func saveResults(_ sender: NSMenuItem) {
        guard let window, let ext = sender.representedObject as? String, let format = ResultFormat(rawValue: ext) else { return }
        let snapshot = result
        let records = exportRecords
        let tableName = tableNameHint
        let panel = NSSavePanel()
        panel.title = "Export Query Results"
        panel.message = table.selectedRowIndexes.isEmpty || presentation.transposed
            ? "Save all \(records?.count ?? snapshot.rows.count) matching rows." : "Save the \(records?.count ?? 0) selected rows."
        panel.allowedContentTypes = [UTType(filenameExtension: ext) ?? .plainText]
        panel.nameFieldStringValue = (tableName == "table_name" ? "results" : tableName) + "." + ext
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            Task {
                do {
                    try await Task.detached {
                        try Self.encodeExport(format, snapshot, records: records, table: tableName).write(to: url, options: .atomic)
                    }.value
                } catch { window.presentError(error) }
            }
        }
    }

    /// Copies the selected rows (all matching rows when none) in the saved copy format.
    func copySelection() { copySelection(as: CopyPreference.format, header: CopyPreference.includeHeader) }

    func copySelection(as format: ResultFormat, header: Bool = false) {
        let selected = table.selectedRowIndexes
        let text: String
        if presentation.transposed {
            let fields = selected.isEmpty ? Array(result.columns.indices) : Array(selected)
            let records = (0..<presentation.pageCount).compactMap { presentation.record(at: presentation.pageStart + $0) }
            let columns = ["Field"] + records.map { "Row \($0 + 1)" }
            let rows: [[String?]] = fields.map { field in
                [result.columns[field]] + records.map { value(record: $0, field: field) }
            }
            text = format.encode(QueryResult(columns: columns, rows: rows), table: tableNameHint, header: header)
        } else {
            let indices = selected.isEmpty ? presentation.matches : selected.compactMap(presentation.record(at:))
            text = format.encode(result, records: indices, table: tableNameHint, header: header)
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func copyAs(_ sender: NSMenuItem) {
        guard let format = ResultFormat(rawValue: sender.representedObject as? String ?? "") else { return }
        copySelection(as: format, header: CopyPreference.includeHeader)
    }

    @objc private func copyCell(_ sender: Any?) {
        guard let v = cellValue(row: table.clickedRow, tableColumn: table.clickedColumn) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(v ?? "", forType: .string)
    }

    private var menuRow = -1
    private var menuCol = -1
    private var menuRows: [Int] = []

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        // Right-click on an unselected row selects it.
        let r = table.clickedRow
        if r >= 0, !table.selectedRowIndexes.contains(r) { table.selectRowIndexes([r], byExtendingSelection: false) }
        menuRow = r; menuCol = table.clickedColumn
        menuRows = r >= 0 ? Array(table.selectedRowIndexes) : []
        let hasRows = presentation.recordCount > 0
        menu.autoenablesItems = false
        @discardableResult func item(_ t: String, _ a: Selector, enabled: Bool = true) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: ""); i.target = self; i.isEnabled = enabled; menu.addItem(i); return i
        }
        if let m = model {
            let source = sourceCell(row: menuRow, tableColumn: menuCol)
            let onCell = source != nil
            let nullable = source.map { m.table.columns[$0.field].nullable } ?? false
            item("Edit Cell", #selector(editCellAction(_:)), enabled: onCell)
            item("Set NULL", #selector(setNullAction(_:)), enabled: nullable)
            item("Set DEFAULT", #selector(setDefaultAction(_:)), enabled: onCell)
            menu.addItem(.separator())
            if !presentation.transposed {
                let add = item("Add Row", #selector(addRowAction)); add.keyEquivalent = "n"; add.keyEquivalentModifierMask = [.command]
                let del = item("Delete Row(s)", #selector(deleteRowsAction), enabled: !menuRows.isEmpty)
                del.keyEquivalent = "\u{8}"; del.keyEquivalentModifierMask = [.command]
                item("Revert Row(s)", #selector(revertRowAction(_:)), enabled: !menuRows.isEmpty)
                menu.addItem(.separator())
            }
            item("View Cell Value…", #selector(viewCellAction(_:)), enabled: onCell)
            menu.addItem(.separator())
        }
        item("Copy Cell", #selector(copyCell(_:)), enabled: hasRows)
        menu.addItem(.separator())
        let copyAsItem = item("Copy as", #selector(copyAs(_:)), enabled: hasRows)
        let sub = NSMenu()
        for format in ResultFormat.allCases where format.isClipboard {
            let i = sub.addItem(withTitle: format.title, action: #selector(copyAs(_:)), keyEquivalent: "")
            i.target = self; i.representedObject = format.rawValue
            i.state = format == CopyPreference.format ? .on : .off
        }
        copyAsItem.action = nil
        copyAsItem.submenu = sub
    }
}

/// Target object for the popover editor's Apply button.
final class PopoverApply: NSObject {
    nonisolated(unsafe) static var key: UInt8 = 0
    let action: () -> Void
    init(_ a: @escaping () -> Void) { action = a }
    @objc func fire() { action() }
}
