import AppKit
import IDEmCore

@MainActor
final class GridTableView: NSTableView {
    var onCopy: (() -> Void)?
    var onEnter: (() -> Bool)?
    var onAddRow: (() -> Bool)?
    var onDeleteRows: (() -> Bool)?
    @objc func copy(_ sender: Any?) { onCopy?() }
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) { return !selectedRowIndexes.isEmpty }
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
    private let scroll = NSScrollView()
    private let table = GridTableView()
    private(set) var result = QueryResult()
    var tableNameHint: String = "table_name"
    private var font: NSFont = .monospacedSystemFont(ofSize: 12, weight: .regular) // font-sweep: allow result-grid data font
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
    private lazy var addButton = ToolbarIconButton(symbol: "plus", tip: "Add row (⌘N)", target: self, action: #selector(addRowAction))
    private lazy var deleteButton = ToolbarIconButton(symbol: "minus", tip: "Mark selected rows for deletion (⌘⌫)", target: self, action: #selector(deleteRowsAction))
    private lazy var submitButton = FlatButton(title: "Submit (⌘↩)", style: .primary, target: self, action: #selector(submitAction))
    private lazy var revertButton = FlatButton(title: "Revert", style: .secondary, target: self, action: #selector(revertAction))
    private lazy var previewButton = FlatButton(title: "Preview SQL…", style: .secondary, target: self, action: #selector(previewAction))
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
        barBox.addSubview(bar)
        addSubview(barBox)
        scroll.drawsBackground = true
        scroll.backgroundColor = DBChrome.editor
        addSubview(scroll)
        barHeight = barBox.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: barBox.leadingAnchor), bar.trailingAnchor.constraint(equalTo: barBox.trailingAnchor),
            bar.topAnchor.constraint(equalTo: barBox.topAnchor), bar.bottomAnchor.constraint(equalTo: barBox.bottomAnchor),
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
        table.headerView = FlatHeaderView(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
        table.target = self
        table.doubleAction = #selector(doubleClicked(_:))
        table.onCopy = { [weak self] in self?.copySelection(as: .tsv) }
        table.onEnter = { [weak self] in self?.enterPressed() ?? false }
        table.onAddRow = { [weak self] in self?.addRow() ?? false }
        table.onDeleteRows = { [weak self] in self?.deleteSelectedRows() ?? false }
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
    }
    required init?(coder: NSCoder) { fatalError() }

    private func setupBar() {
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
        font = NSFont(name: s.fontName, size: max(10, s.fontSize - 1)) ?? .monospacedSystemFont(ofSize: max(10, s.fontSize - 1), weight: .regular) // font-sweep: allow result-grid data font
        table.rowHeight = max(24, ceil(font.boundingRectForFont.height) + 6)
        table.reloadData()
    }

    func show(_ r: QueryResult, editing: GridEditability = .none) {
        endEditingQuietly()
        result = r
        model = nil
        readOnlyNote = nil
        switch editing {
        case .none: break
        case .readOnly(let why): readOnlyNote = why
        case .editable(let t): model = PendingChangeModel(table: t, rows: r.rows)
        }
        while let c = table.tableColumns.last { table.removeTableColumn(c) }
        let numbered = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("#"))
        numbered.title = "#"; numbered.headerCell = FlatHeaderCell(textCell: "#"); numbered.width = 44; numbered.minWidth = 30
        table.addTableColumn(numbered)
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
        table.reloadData()
        if table.numberOfRows > 0 { table.scrollRowToVisible(0) }
        table.scrollColumnToVisible(0)
        updateBar()
    }

    // MARK: Toolbar

    private func updateBar() {
        let editable = model != nil
        let showBar = editable || readOnlyNote != nil
        barHeight.constant = showBar ? 36 : 0
        barBox.isHidden = !showBar
        for b in [addButton, deleteButton, submitButton, revertButton, previewButton] { b.isHidden = !editable }
        if let m = model {
            let n = m.changeCount
            noteLabel.stringValue = n == 0 ? "Editable: \(m.table.qualifiedName) · key (\(m.table.keyColumns.joined(separator: ", ")))"
                : "\(n) pending change\(n == 1 ? "" : "s")"
            noteLabel.textColor = n == 0 ? DBChrome.secondary : UI.Status.info
            submitButton.isEnabled = n > 0 && !submitting
            revertButton.isEnabled = n > 0 && !submitting
            previewButton.isEnabled = n > 0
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

    func numberOfRows(in tableView: NSTableView) -> Int { model?.rowCount ?? result.rows.count }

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
                cell.textColor = .labelColor
            }
        case .modified:
            cell.stringValue = text
            cell.font = NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: .bold) // font-sweep: allow result-grid data font
            cell.textColor = UI.Status.info
            cell.drawsBackground = true
            cell.backgroundColor = UI.Status.info.withAlphaComponent(0.10)
        case .added:
            cell.stringValue = text
            cell.font = font
            cell.textColor = dim ? UI.Status.success.withAlphaComponent(0.6) : UI.Status.success
            cell.drawsBackground = true
            cell.backgroundColor = UI.Status.success.withAlphaComponent(0.12)
        case .deleted:
            cell.attributedStringValue = NSAttributedString(string: text, attributes: [
                .font: font, .foregroundColor: UI.Status.danger, .strikethroughStyle: NSUnderlineStyle.single.rawValue])
            cell.drawsBackground = true
            cell.backgroundColor = UI.Status.danger.withAlphaComponent(0.12)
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
        let rowLook: Look = (model?.isDeleted(row) ?? false) ? .deleted : (model?.isNew(row) ?? false) ? .added : .normal
        if id.rawValue == "#" {
            if rowLook == .deleted { style(cell, text: String(row + 1), look: .deleted, dim: false) }
            else {
                style(cell, text: (model?.isNew(row) ?? false) ? "+" : String(row + 1), look: rowLook == .added ? .added : .normal, dim: rowLook == .normal)
                if rowLook == .normal { cell.textColor = DBChrome.secondary }
            }
            cell.alignment = .right
            return cell
        }
        cell.alignment = .left
        guard let idx = Int(id.rawValue.dropFirst()) else { return cell }
        if let m = model {
            guard row < m.rowCount, idx < m.table.columns.count else { return cell }
            let look: Look = rowLook == .normal ? (m.isModified(row: row, col: idx) ? .modified : .normal) : rowLook
            switch m.display(row: row, col: idx) {
            case .value(let v?):
                style(cell, text: v.count > 2000 ? String(v.prefix(2000)) + "…" : v.replacingOccurrences(of: "\n", with: "⏎"), look: look, dim: false)
            case .value(nil): style(cell, text: "NULL", look: look, dim: true)
            case .defaultValue: style(cell, text: "DEFAULT", look: look, dim: true)
            case .blank: style(cell, text: "", look: look, dim: false)
            }
            return cell
        }
        guard row < result.rows.count, idx < result.rows[row].count else { return cell }
        if let v = result.rows[row][idx] {
            style(cell, text: v.count > 2000 ? String(v.prefix(2000)) + "…" : v.replacingOccurrences(of: "\n", with: "⏎"), look: .normal, dim: false)
        } else {
            style(cell, text: "NULL", look: .normal, dim: true)
        }
        return cell
    }

    private func reloadRow(_ row: Int) {
        guard row >= 0, row < table.numberOfRows else { return }
        table.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(0..<table.numberOfColumns))
    }

    // MARK: Interaction

    @objc private func doubleClicked(_ sender: Any?) {
        let row = table.clickedRow, col = table.clickedColumn
        guard row >= 0, col > 0 else { return }
        if model != nil { beginEdit(row: row, col: col); return }
        guard let value = cellValue(row: row, tableColumn: col) else { return }
        showPopover(value, row: row, col: col)
    }

    private func cellValue(row: Int, tableColumn col: Int) -> String?? {
        guard col >= 1, col - 1 < result.columns.count, row >= 0, row < result.rows.count else { return nil }
        if let m = model, m.isModified(row: row, col: col - 1) || m.isNew(row) {
            if case .value(let v) = m.display(row: row, col: col - 1) { return .some(v) }
        }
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
        guard let m = model, row >= 0, row < m.rowCount, tableCol >= 1, tableCol - 1 < m.table.columns.count else { return }
        let col = tableCol - 1
        if m.isDeleted(row) { NSSound.beep(); return }
        if isBlobPlaceholder(row: row, col: col) { NSSound.beep(); noteLabel.stringValue = "read-only: large binary values cannot be edited here"; return }
        endEditingQuietly()
        let raw = rawText(row: row, col: col)
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
        table.scrollColumnToVisible(tableCol)
        if raw.contains("\n") || raw.count > 2000 { showEditorPopover(raw, row: row, col: col); return }
        guard let field = table.view(atColumn: tableCol, row: row, makeIfNecessary: true) as? NSTextField else { return }
        field.isEditable = true
        field.drawsBackground = true
        field.backgroundColor = UI.dynamic { $0.editor }
        field.textColor = .labelColor
        field.font = font
        field.stringValue = raw
        editingCell = (row, tableCol)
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
        let apply = FlatButton(title: "Apply", style: .primary, size: .small, target: nil, action: nil)
        apply.translatesAutoresizingMaskIntoConstraints = true
        apply.frame = NSRect(x: 380, y: 2, width: 76, height: UI.Control.small)
        apply.autoresizingMask = [.minXMargin]
        container.addSubview(apply)
        let vc = NSViewController(); vc.view = container
        let p = NSPopover()
        p.contentViewController = vc
        p.behavior = .semitransient
        let handler = PopoverApply { [weak self, weak p] in
            self?.commit(row: row, col: col, text: text.string, initial: initial)
            p?.close()
        }
        apply.target = handler; apply.action = #selector(PopoverApply.fire)
        objc_setAssociatedObject(apply, &PopoverApply.key, handler, .OBJC_ASSOCIATION_RETAIN)
        p.show(relativeTo: table.frameOfCell(atColumn: col + 1, row: row), of: table, preferredEdge: .maxY)
        popover = p
    }

    private func endEditingQuietly() {
        if editingCell != nil { editCancelled = true; window?.makeFirstResponder(table) }
    }

    private func commit(row: Int, col: Int, text: String, initial: String) {
        guard model != nil, text != initial else { return }
        model!.set(row: row, col: col, to: .text(text))
        reloadRow(row)
        updateBar()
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
        if !cancelled { commit(row: cell.row, col: cell.col - 1, text: field.stringValue, initial: editInitial) }
        reloadRow(cell.row)
        let movement = (obj.userInfo?["NSTextMovement"] as? Int) ?? 0
        if movement == NSReturnTextMovement || movement == NSTabTextMovement || cancelled {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window?.firstResponder !== self.table else { return }
                self.window?.makeFirstResponder(self.table)
            }
        }
    }

    private func setCells(_ e: CellEdit, rows: [Int], col tableCol: Int) {
        guard model != nil, tableCol >= 1, tableCol - 1 < model!.table.columns.count else { return }
        let col = tableCol - 1
        if case .null = e, !model!.table.columns[col].nullable { NSSound.beep(); return }
        for r in rows { model!.set(row: r, col: col, to: e); reloadRow(r) }
        updateBar()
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
        for r in menuRows.sorted(by: >) { model!.revert(row: r) }
        table.reloadData(); updateBar()
    }
    @objc private func revertAction() {
        guard model != nil else { return }
        endEditingQuietly()
        model!.revertAll()
        table.reloadData(); updateBar()
    }

    @discardableResult
    func addRow() -> Bool {
        guard model != nil, !submitting else { return false }
        endEditingQuietly()
        let r = model!.addRow()
        table.reloadData()
        table.selectRowIndexes([r], byExtendingSelection: false)
        table.scrollRowToVisible(r)
        updateBar()
        if result.columns.count > 0 { beginEdit(row: r, col: 1) }
        return true
    }

    @discardableResult
    func deleteSelectedRows() -> Bool {
        guard model != nil, !submitting else { return false }
        let rows = Array(table.selectedRowIndexes)
        guard !rows.isEmpty else { return false }
        model!.delete(rows: rows)
        table.reloadData()
        updateBar()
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
                self.updateBar()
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
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 620, height: 260))
        text.isEditable = false
        text.font = font
        text.string = m.previewScript()
        text.autoresizingMask = [.width]
        let sv = NSScrollView(frame: text.frame)
        sv.documentView = text
        sv.hasVerticalScroller = true
        sv.hasHorizontalScroller = true
        let alert = NSAlert()
        alert.messageText = "SQL to be executed"
        alert.informativeText = "Runs in a single transaction on the console's connection."
        alert.accessoryView = sv
        alert.addButton(withTitle: "Close")
        alert.addButton(withTitle: "Copy")
        let done: (NSApplication.ModalResponse) -> Void = { r in
            if r == .alertSecondButtonReturn {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(m.previewScript(), forType: .string)
            }
        }
        if let w = window { alert.beginSheetModal(for: w, completionHandler: done) } else { done(alert.runModal()) }
    }

    // MARK: Copy / menu

    enum Format { case tsv, csv, json, insert }

    private func selectedRowIndices() -> [Int] {
        table.selectedRowIndexes.filter { $0 < result.rows.count }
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
        let hasRows = !result.rows.isEmpty
        @discardableResult func item(_ t: String, _ a: Selector, enabled: Bool = true) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: ""); i.target = self; i.isEnabled = enabled; menu.addItem(i); return i
        }
        if let m = model {
            let onCell = menuRow >= 0 && menuCol >= 1
            let nullable = onCell && menuCol - 1 < m.table.columns.count && m.table.columns[menuCol - 1].nullable
            item("Edit Cell", #selector(editCellAction(_:)), enabled: onCell)
            item("Set NULL", #selector(setNullAction(_:)), enabled: nullable)
            item("Set DEFAULT", #selector(setDefaultAction(_:)), enabled: onCell)
            menu.addItem(.separator())
            let add = item("Add Row", #selector(addRowAction)); add.keyEquivalent = "n"; add.keyEquivalentModifierMask = [.command]
            let del = item("Delete Row(s)", #selector(deleteRowsAction), enabled: !menuRows.isEmpty)
            del.keyEquivalent = "\u{8}"; del.keyEquivalentModifierMask = [.command]
            item("Revert Row(s)", #selector(revertRowAction(_:)), enabled: !menuRows.isEmpty)
            menu.addItem(.separator())
            item("View Cell Value…", #selector(viewCellAction(_:)), enabled: onCell)
            menu.addItem(.separator())
        }
        item("Copy Cell", #selector(copyCell(_:)), enabled: hasRows)
        menu.addItem(.separator())
        item("Copy Rows (TSV)", #selector(copyTSV(_:)), enabled: hasRows)
        item("Copy Rows with Header", #selector(copyTSVHeader(_:)), enabled: hasRows)
        item("Copy as CSV", #selector(copyCSV(_:)), enabled: hasRows)
        item("Copy as JSON", #selector(copyJSON(_:)), enabled: hasRows)
        item("Copy as SQL INSERT", #selector(copyInsert(_:)), enabled: hasRows)
    }
}

/// Target object for the popover editor's Apply button.
final class PopoverApply: NSObject {
    nonisolated(unsafe) static var key: UInt8 = 0
    let action: () -> Void
    init(_ a: @escaping () -> Void) { action = a }
    @objc func fire() { action() }
}
