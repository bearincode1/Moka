import AppKit
import MokaCore
import UniformTypeIdentifiers

/// What the grid may do with a result.
enum GridEditability {
    case none
    case readOnly(String)
    case editable(EditableTable)
}

/// The rows of a result: sorted and filtered in place, copied and exported in several formats, and (for single-table MySQL
/// results with a key) edited like a spreadsheet, with the changes kept aside until they are submitted.
@MainActor
final class ResultsGridView: NSView, NSMenuDelegate {
    private var presentation = ResultPresentation()
    private var arrangement = RowArrangement()
    private var transposed = false
    /// More records than this do not get a column each in the transposed view.
    static let maxTransposed = 1000

    private let filter = ChromeSearchField()
    private let bar = NSStackView()
    private let barBox = ThemedView()
    private var barHeight: NSLayoutConstraint!
    private let countLabel = NSTextField(labelWithString: "")
    private let noteLabel = NSTextField(labelWithString: "")
    private lazy var transposeButton = FlatToggleButton(title: "Transpose", target: self, action: #selector(changeOrientation))
    private let copyFormatButton = FlatMenuButton(tip: "Format for copying cells (⌘C)")
    private lazy var exportButton = FolioIconButton(symbol: "square.and.arrow.down", tip: "Export…", target: self, action: #selector(chooseExport(_:)))
    private lazy var valueButton = FolioIconButton(symbol: "sidebar.right", tip: "Show or Hide the Value Editor", target: self, action: #selector(toggleValuePane))
    private lazy var moreButton = RoastButton.folio("Load More", .secondary, compact: true, target: self, action: #selector(loadMoreTapped))
    private lazy var addButton = FolioIconButton(symbol: "plus", tip: "Add Row (⌘N)", target: self, action: #selector(addRowAction))
    private lazy var deleteButton = FolioIconButton(symbol: "minus", tip: "Mark the Selected Rows for Deletion (⌘⌫)", target: self, action: #selector(deleteRowsAction))
    private lazy var submitButton = RoastButton.folio("Submit (⌘↩)", .primary, compact: true, target: self, action: #selector(submitAction))
    private lazy var revertButton = RoastButton.folio("Revert", .secondary, compact: true, target: self, action: #selector(revertAction))
    private lazy var previewButton = RoastButton.folio("Preview SQL…", .secondary, compact: true, target: self, action: #selector(previewAction))

    private let grid = DataGridView()
    private let valuePane = ValuePane()
    private let split = PaneSplitView(sideBySide: true, position: .second(DatabaseLayout.valueWidth))

    private(set) var result = QueryResult()
    var tableNameHint: String = "table_name"
    private var font: NSFont = UI.Font.monoUI(12)
    /// The columns of the result by a name that is theirs alone.
    private var columnIDs: [String] = []
    private var autoWidths: [CGFloat] = []
    private var layoutOfColumns = ColumnLayout()
    /// The fields on screen, in order.
    private var fields: [Int] = []

    // Editing
    private(set) var model: PendingChangeModel?
    private var readOnlyNote: String?
    /// Runs the statements in a transaction; set by the console.
    var submitHandler: (([EditStatement]) async throws -> SubmitReport)?
    /// Called after a successful submit (the console loads the rows again).
    var onSubmitted: ((SubmitReport) -> Void)?
    private var submitting = false

    /// Loads more rows of a result that was cut at the limit.
    var onLoadMore: (() -> Void)? { didSet { updateBar() } }
    /// The owner sorts on the server; otherwise the loaded rows are sorted here.
    var onServerSort: (([GridSort]) -> Void)?
    /// The owner filters on the server by a value of a column.
    var onServerFilter: ((_ field: Int, _ value: String?, _ excludes: Bool) -> Void)?
    /// Runs the whole query again and writes every row to a file; nil where that is not possible.
    var onExportAll: ((ResultFormat) -> Void)?
    /// The foreign key a field belongs to, to follow its value.
    var foreignKey: ((_ field: Int) -> ForeignKey?)?
    var onFollow: ((ForeignKey, _ row: [String: String?]) -> Void)?
    /// Asks for the keys of other tables that point at this one, for "Go to Referencing Rows".
    var referencingKeys: (() async throws -> [ForeignKey])?
    var onFindReferences: ((ForeignKey, _ row: [String: String?]) -> Void)?

    var isEditable: Bool { model != nil }
    var hasPendingChanges: Bool { model?.hasChanges ?? false }
    var pendingChangeCount: Int { model?.changeCount ?? 0 }

    /// The result as the grid shows it: pending edits applied and new rows appended.
    var shownResult: QueryResult {
        guard let model, model.hasChanges else { return result }
        var r = result
        for record in 0..<model.rowCount {
            if record >= r.rows.count { r.rows.append(Array(repeating: nil, count: r.columns.count)) }
            for field in r.columns.indices where model.edit(row: record, col: field) != nil || model.isNew(record) {
                r.blobs[record]?[field] = nil
                switch model.display(row: record, col: field) {
                case .value(let v): r.rows[record][field] = v
                case .defaultValue, .blank:
                    r.rows[record][field] = "DEFAULT"
                    r.sqlKeywords[record, default: [:]][field] = "DEFAULT"
                }
            }
        }
        return r
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupBar()
        barBox.bottomBorder = true
        for v in [barBox, bar, split] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false }
        barBox.addSubview(bar)
        addSubview(barBox); addSubview(split)
        barHeight = barBox.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: barBox.leadingAnchor), bar.trailingAnchor.constraint(equalTo: barBox.trailingAnchor),
            bar.centerYAnchor.constraint(equalTo: barBox.centerYAnchor),
            barBox.leadingAnchor.constraint(equalTo: leadingAnchor), barBox.trailingAnchor.constraint(equalTo: trailingAnchor),
            barBox.topAnchor.constraint(equalTo: topAnchor), barHeight,
            split.leadingAnchor.constraint(equalTo: leadingAnchor), split.trailingAnchor.constraint(equalTo: trailingAnchor),
            split.topAnchor.constraint(equalTo: barBox.bottomAnchor), split.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        split.defaultPosition = .second(320)
        split.minimums = (120, 120)
        split.onUserMove = { if case .second(let w) = $0 { DatabaseLayout.valueWidth = w } }
        valuePane.isHidden = !DatabaseLayout.valueShown
        split.setPanes(grid, valuePane)

        grid.cell = { [unowned self] row, col in self.gridCell(row, col) }
        grid.rowLabel = { [unowned self] row in self.rowLabel(row) }
        grid.sortMark = { [unowned self] col in self.sortMark(col) }
        grid.onSelectionChange = { [weak self] in self?.selectionChanged() }
        grid.onOpen = { [weak self] c, typed in self?.open(c, typed: typed) }
        grid.onCommit = { [weak self] c, text, initial, touched in
            guard let self, let at = self.source(c) else { return }
            self.commit(row: at.record, col: at.field, text: text, initial: initial, touched: touched)
        }
        grid.onCopy = { [weak self] in self?.copySelection() }
        grid.onPaste = { [weak self] in self?.paste() }
        grid.onCommandKey = { [weak self] e in self?.commandKey(e) ?? false }
        grid.onCommandClick = { [weak self] c in self?.follow(c) ?? false }
        grid.onSort = { [weak self] col, adding in self?.toggleSort(col, adding: adding) }
        grid.onColumnsArranged = { [weak self] in self?.rememberColumns() }
        grid.bestWidth = { [weak self] col in self?.fittingWidth(col) ?? 100 }
        grid.cellMenu = { [weak self] c in self?.menu(forCell: c) }
        grid.headerMenu = { [weak self] col in self?.menu(forColumn: col) }
        valuePane.onClose = { [weak self] in self?.showValuePane(false) }
        valuePane.onLeave = { [weak self] in self?.grid.focusBody() }
        valuePane.onCommit = { [weak self] text, initial in
            guard let self, let at = self.valueCell else { return }
            self.commit(row: at.record, col: at.field, text: text, initial: initial, touched: true)
        }
        updateBar()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func setupBar() {
        filter.placeholderString = "Search results"
        filter.sendsSearchStringImmediately = true
        filter.target = self
        filter.action = #selector(filterChanged)
        filter.setContentHuggingPriority(.init(240), for: .horizontal)
        filter.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        filter.widthAnchor.constraint(greaterThanOrEqualToConstant: 90).isActive = true
        let widest = filter.widthAnchor.constraint(lessThanOrEqualToConstant: 280)
        widest.isActive = true
        countLabel.font = UI.Font.monoUI(11.5)
        countLabel.textColor = DBChrome.secondary
        noteLabel.font = UI.Font.ui(12)
        // The note shortens; the count is shown whole or, in a narrow pane, not at all (the footer has it too).
        noteLabel.lineBreakMode = .byTruncatingTail
        noteLabel.setContentCompressionResistancePriority(.init(200), for: .horizontal)
        countLabel.setContentCompressionResistancePriority(.init(600), for: .horizontal)
        transposeButton.contentTintColor = DBChrome.secondary
        copyFormatButton.setItems(ResultFormat.allCases.filter(\.isClipboard).map { ($0.title, $0) })
        syncCopyFormat()
        NotificationCenter.default.addObserver(self, selector: #selector(syncCopyFormat), name: CopyPreference.changed, object: nil)
        copyFormatButton.onSelect = { [weak self] i in
            if let f = self?.copyFormatButton.items[i].object as? ResultFormat { CopyPreference.format = f }
        }
        copyFormatButton.footerItems = { [weak self] in
            guard let self else { return [] }
            let item = NSMenuItem(title: "Include Header", action: #selector(toggleCopyHeader(_:)), keyEquivalent: "")
            item.target = self
            item.state = CopyPreference.includeHeader ? .on : .off
            return [item]
        }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        bar.orientation = .horizontal
        bar.alignment = .centerY
        bar.spacing = 6
        bar.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        bar.setViews([addButton, deleteButton, submitButton, revertButton, previewButton, filter, countLabel, moreButton, noteLabel, spacer,
                      transposeButton, copyFormatButton, exportButton, valueButton], in: .leading)
        bar.setClippingResistancePriority(.defaultLow, for: .horizontal)
        // What a narrow pane loses first.
        for (v, p) in [(countLabel, 690), (transposeButton, 700), (copyFormatButton, 720), (exportButton, 740), (valueButton, 760), (previewButton, 780)] as [(NSView, Float)] {
            bar.setVisibilityPriority(.init(p), for: v)
        }
    }

    func applySettings(_ s: AppSettings) {
        font = NSFont(name: s.fontName, size: max(10, s.fontSize - 1)) ?? UI.Font.monoUI(max(10, s.fontSize - 1))
        grid.font = font
        showColumns()
    }

    // MARK: Showing a result

    /// Shows a result. `keepPosition`: the same rows loaded again, so the filter, the sort, the selection and the scroll
    /// position stay.
    func show(_ r: QueryResult, editing: GridEditability = .none, keepPosition: Bool = false) {
        dropActiveEdit()
        let keep = keepPosition && r.columns == result.columns
        let offset = grid.scrollOffset
        result = r
        setModel(editing)
        if !keep {
            filter.stringValue = ""
            arrangement = RowArrangement()
            grid.select({ $0.clear() }, reveal: false)
        }
        columnIDs = ColumnLayout.ids(r.columns)
        layoutOfColumns = DatabaseLayout.columnLayout(layoutKey)
        autoWidths = r.columns.indices.map(autoWidth)
        arrange(delay: 0)
        showColumns()
        if keep { grid.scrollOffset = offset } else { grid.scrollOffset = .zero }
        selectionChanged()
    }

    /// Says whether the shown result can be edited. It comes after the rows, which do not wait for it.
    func setEditing(_ editing: GridEditability) {
        guard model == nil else { return }
        setModel(editing)
        updateBar()
        showValue()
    }

    private func setModel(_ editing: GridEditability) {
        model = nil
        readOnlyNote = nil
        switch editing {
        case .none: break
        case .readOnly(let why): readOnlyNote = why
        case .editable(let t): model = PendingChangeModel(table: t, rows: result.rows)
        }
    }

    // MARK: Columns

    private var layoutKey: String { tableNameHint + "\u{1}" + columnIDs.joined(separator: "\u{1}") }

    private func autoWidth(_ field: Int) -> CGFloat {
        let advance = max(font.maximumAdvancement.width > 0 ? ("0" as NSString).size(withAttributes: [.font: font]).width : 7, 4)
        var chars = result.columns[field].count + 3
        for row in result.rows.prefix(60) where field < row.count { if let v = row[field] { chars = max(chars, v.prefix(60).count) } }
        return min(max(CGFloat(chars) * advance + 16, 60), 420)
    }

    private func fittingWidth(_ col: Int) -> CGFloat {
        let advance = ("0" as NSString).size(withAttributes: [.font: font]).width
        var chars = grid.columns[col].title.count + 3
        for row in 0..<min(grid.rowCount, 1000) { chars = max(chars, gridCell(row, col).text.prefix(200).count) }
        return min(max(CGFloat(chars) * advance + 16, 40), 1200)
    }

    private func showColumns() {
        fields = layoutOfColumns.fields(columnIDs)
        if transposed {
            grid.gutterTitle = "Field"
            grid.gutterAlignsRight = false
            let widest = fields.map { result.columns[$0].count }.max() ?? 5
            grid.gutterWidth = min(300, max(60, CGFloat(widest) * ("0" as NSString).size(withAttributes: [.font: font]).width + 16))
            let shown = min(presentation.recordCount, Self.maxTransposed)
            grid.show(columns: (0..<shown).map { i in
                .init(id: "row\(i)", title: "Row \((presentation.record(at: i) ?? i) + 1)", width: 150, source: i)
            }, rows: fields.count)
        } else {
            grid.gutterTitle = "#"
            grid.gutterAlignsRight = true
            grid.gutterWidth = max(44, CGFloat(String(presentation.recordCount).count) * 7.5 + 16)
            grid.show(columns: fields.map { f in
                let type = f < result.columnTypes.count ? result.columnTypes[f] : nil
                return .init(id: columnIDs[f], title: result.columns[f], detail: type,
                             width: layoutOfColumns.widths[columnIDs[f]].map { CGFloat($0) } ?? autoWidths[f], source: f,
                             alignsRight: type.map(ResultExport.isNumericType) ?? false)
            }, rows: presentation.recordCount)
        }
        updateBar()
    }

    /// Keeps the widths and the order the user gave the columns.
    private func rememberColumns() {
        guard !transposed else { return }
        let order = grid.columns.map(\.id)
        layoutOfColumns.order = order == columnIDs.filter { !layoutOfColumns.hidden.contains($0) } ? [] : order
        for c in grid.columns { layoutOfColumns.widths[c.id] = c.width == autoWidths[c.source] ? nil : Double(c.width) }
        DatabaseLayout.setColumnLayout(layoutOfColumns, for: layoutKey)
        fields = grid.columns.map(\.source)
    }

    private func setHidden(_ hidden: Set<String>) {
        guard hidden.count < columnIDs.count else { NSSound.beep(); return }
        commitActiveEdit()
        layoutOfColumns.hidden = hidden
        DatabaseLayout.setColumnLayout(layoutOfColumns, for: layoutKey)
        showColumns()
    }

    // MARK: Filter and sort

    private var arranging: Task<Void, Never>?
    private var stopArranging: Flag?
    /// Below this many cells the rows are arranged at once; above, off the main thread and after a pause in the typing.
    private static let arrangeNow = 20_000

    /// Applies the filter and the sort to the loaded rows. Edited rows are not moved until the next time.
    private func arrange(delay: UInt64 = 150_000_000) {
        arranging?.cancel()
        stopArranging?.set()
        let plan = arrangement
        let rows = arrangement.isNatural ? [] : Array(shownResult.rows.prefix(result.rows.count))
        if plan.isNatural || rows.count * max(1, result.columns.count) <= Self.arrangeNow { return arranged(plan.order(rows)) }
        let stop = Flag()
        stopArranging = stop
        arranging = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            guard !Task.isCancelled else { return }
            let order = await Task.detached(priority: .userInitiated) { plan.order(rows, isCancelled: { stop.isSet }) }.value
            guard !Task.isCancelled, let self else { return }
            self.arranged(order)
        }
    }

    private func arranged(_ order: [Int]?) {
        presentation.update(count: model?.rowCount ?? result.rows.count, order: order, added: model.map { result.rows.count..<$0.rowCount })
        refreshRows()
    }

    /// The rows changed in number or order.
    private func refreshRows() {
        if transposed { showColumns() } else { grid.setRowCount(presentation.recordCount) }
        updateBar()
        showValue()
    }

    /// New rows came or went: they are at the end whatever the filter says.
    private func newRowsChanged() {
        let loaded = result.rows.count
        presentation.update(count: model?.rowCount ?? loaded, order: presentation.matches.map { $0.filter { $0 < loaded } }, added: model.map { loaded..<$0.rowCount })
        refreshRows()
    }

    @objc private func filterChanged() {
        commitActiveEdit()
        arrangement.term = filter.stringValue
        grid.select({ $0.clear() }, reveal: false)
        arrange()
    }

    /// Waits for a filter or sort that runs in the background (tests).
    func waitForArrangementForTesting() async { await arranging?.value }

    /// Sort marks the owner set (it sorts on the server).
    var serverSort: [GridSort] = [] { didSet { grid.reload() } }
    private var sort: [GridSort] { onServerSort == nil ? arrangement.sort : serverSort }

    private func sortMark(_ col: Int) -> (ascending: Bool, place: Int?)? {
        guard !transposed, let i = sort.firstIndex(where: { $0.field == grid.columns[col].source }) else { return nil }
        return (sort[i].ascending, sort.count > 1 ? i + 1 : nil)
    }

    /// Ascending, descending, not sorted. `adding` keeps the other columns' sort.
    func toggleSort(_ col: Int, adding: Bool = false) {
        guard !transposed, grid.columns.indices.contains(col) else { return }
        let field = grid.columns[col].source
        var next = adding ? sort : sort.filter { $0.field == field }
        if let i = next.firstIndex(where: { $0.field == field }) {
            if next[i].ascending { next[i].ascending = false } else { next.remove(at: i) }
        } else { next.append(GridSort(field: field, ascending: true)) }
        setSort(next)
    }

    private func setSort(_ next: [GridSort]) {
        commitActiveEdit()
        if let onServerSort { onServerSort(next); return }
        arrangement.sort = next
        arrange(delay: 0)
        grid.reload()
    }

    private func filterByValue(_ c: GridCellID, excludes: Bool) {
        guard let at = source(c) else { return }
        let v = value(at)
        if let onServerFilter { onServerFilter(at.field, v, excludes); return }
        arrangement.values.append(.init(field: at.field, value: v, excludes: excludes))
        grid.select({ $0.clear() }, reveal: false)
        arrange(delay: 0)
    }

    @objc private func clearFilters() {
        filter.stringValue = ""
        arrangement.term = ""
        arrangement.values = []
        arrange(delay: 0)
    }

    @objc private func changeOrientation() {
        commitActiveEdit()
        transposed = transposeButton.state == .on
        grid.select({ $0.clear() }, reveal: false)
        showColumns()
        grid.scrollOffset = .zero
    }

    // MARK: Cells

    typealias Source = (record: Int, field: Int)

    private func source(_ c: GridCellID) -> Source? {
        guard grid.columns.indices.contains(c.col) else { return nil }
        let field = transposed ? (fields.indices.contains(c.row) ? fields[c.row] : nil) : grid.columns[c.col].source
        guard let field, let record = presentation.record(at: transposed ? grid.columns[c.col].source : c.row) else { return nil }
        return (record, field)
    }

    private func display(_ at: Source) -> CellDisplay {
        if let model { return model.display(row: at.record, col: at.field) }
        let row = result.rows[at.record]
        return .value(at.field < row.count ? row[at.field] : nil)
    }

    private func value(_ at: Source) -> String? {
        switch display(at) {
        case .value(let value): return value
        case .defaultValue: return "DEFAULT"
        case .blank: return ""
        }
    }

    private func look(_ record: Int, _ field: Int? = nil) -> GridCell.Look {
        guard let model else { return .normal }
        if model.isDeleted(record) { return .deleted }
        if model.isNew(record) { return .added }
        if let field, model.isModified(row: record, col: field) { return .modified }
        return .normal
    }

    private func gridCell(_ row: Int, _ col: Int) -> GridCell {
        guard let at = source(GridCellID(row: row, col: col)) else { return GridCell(text: "") }
        let look = look(at.record, at.field)
        switch display(at) {
        case .value(let v?): return GridCell(text: v, look: look)
        case .value(nil): return GridCell(text: "NULL", dim: true, look: look)
        case .defaultValue: return GridCell(text: "DEFAULT", dim: true, look: look)
        case .blank: return GridCell(text: "", look: look)
        }
    }

    private func rowLabel(_ row: Int) -> GridCell {
        if transposed { return GridCell(text: fields.indices.contains(row) ? result.columns[fields[row]] : "") }
        guard let record = presentation.record(at: row) else { return GridCell(text: "") }
        let look = look(record)
        return GridCell(text: look == .added ? "+" : String(record + 1), look: look)
    }

    /// The records of the selected cells, in the order they show.
    private var selectedRecords: [Int] {
        (transposed ? grid.selection.cols : grid.selection.rows).compactMap { transposed ? presentation.record(at: grid.columns[$0].source) : presentation.record(at: $0) }
    }
    private var selectedFields: [Int] {
        transposed ? grid.selection.rows.filter { fields.indices.contains($0) }.map { fields[$0] } : grid.selection.cols.map { grid.columns[$0].source }
    }
    /// Every column of the selected rows is selected, so the selection means the rows.
    private var selectsWholeRows: Bool { !grid.selection.isEmpty && grid.selection.cols.count == grid.columns.count }

    private func eachSelected(_ body: (Source) -> Void) {
        for r in grid.selection.rows { for c in grid.selection.cols where grid.selection.contains(GridCellID(row: r, col: c)) { source(GridCellID(row: r, col: c)).map(body) } }
    }

    // MARK: Toolbar

    private func updateBar() {
        let shown = !result.columns.isEmpty
        barBox.isHidden = !shown
        barHeight.constant = shown ? 32 : 0
        let pending = pendingChangeCount
        for b in [addButton, deleteButton] { b.isHidden = model == nil || transposed }
        for b in [submitButton, revertButton, previewButton] { b.isHidden = pending == 0; b.isEnabled = !submitting }
        deleteButton.isEnabled = !grid.selection.isEmpty
        exportButton.isEnabled = shown
        valueButton.tint = valuePane.isHidden ? nil : { $0.accent }
        moreButton.isHidden = !result.truncated || onLoadMore == nil || pending > 0
        countLabel.stringValue = countText()
        countLabel.toolTip = countTip()
        if pending > 0 {
            noteLabel.stringValue = skipped ?? "\(pending) pending change\(pending == 1 ? "" : "s")"
            noteLabel.textColor = DBChrome.lagoon
        } else {
            noteLabel.stringValue = skipped ?? readOnlyNote.map { "Read-only: \($0)" } ?? ""
            noteLabel.textColor = DBChrome.secondary
        }
        noteLabel.isHidden = noteLabel.stringValue.isEmpty
        noteLabel.toolTip = noteLabel.stringValue
    }
    /// Why part of the last action was left out.
    private var skipped: String?

    /// How many rows show, and what the selected cells add up to.
    private func countText() -> String {
        let n = presentation.recordCount, all = model?.rowCount ?? result.rows.count
        func rows(_ n: Int) -> String { "\(n) row\(n == 1 ? "" : "s")" }
        var s = arrangement.filters ? "\(n) of \(rows(all))" : rows(all)
        if result.truncated { s += "+" }
        if transposed, n > Self.maxTransposed { s += " (first \(Self.maxTransposed) shown)" }
        let cells = grid.selection.rows.count * grid.selection.cols.count
        if cells > 1, cells <= 100_000 {
            let t = selectionTotals()
            s += " · \(t.cells) cells"
            if t.numbers > 1 { s += " · sum \(Self.short(t.sum)) · avg \(Self.short(t.sum / Double(t.numbers)))" }
        }
        return s
    }

    private struct Totals { var cells = 0, empty = 0, numbers = 0; var sum = 0.0, least = Double.infinity, most = -Double.infinity }
    private func selectionTotals() -> Totals {
        var t = Totals()
        eachSelected { at in
            t.cells += 1
            guard let v = value(at) else { t.empty += 1; return }
            guard let d = Double(v), d.isFinite else { return }
            t.numbers += 1; t.sum += d; t.least = min(t.least, d); t.most = max(t.most, d)
        }
        return t
    }
    private static func short(_ d: Double) -> String { d == d.rounded() && abs(d) < 1e15 ? String(Int64(d)) : String(format: "%.6g", d) }

    /// The count with what does not fit in the bar: least, most and NULLs of the selection.
    private func countTip() -> String {
        let cells = grid.selection.rows.count * grid.selection.cols.count
        guard cells > 1, cells <= 100_000 else { return countLabel.stringValue }
        let t = selectionTotals()
        var lines = [countLabel.stringValue]
        if t.numbers > 1 { lines.append("min \(Self.short(t.least)) · max \(Self.short(t.most))") }
        if t.empty > 0 { lines.append("\(t.empty) NULL") }
        return lines.joined(separator: "\n")
    }

    private func selectionChanged() {
        skipped = nil
        valuePane.commit()
        updateBar()
        showValue()
    }

    // MARK: Value editor

    /// The cell the value editor shows.
    private var valueCell: Source?

    @objc private func toggleValuePane() { showValuePane(valuePane.isHidden) }

    func showValuePane(_ show: Bool) {
        guard valuePane.isHidden == show else { return }
        if !show { valuePane.commit(); if valuePane.hasFocus { grid.focusBody() } }
        valuePane.isHidden = !show
        split.panesChanged()
        DatabaseLayout.valueShown = show
        updateBar()
        showValue()
    }

    private func showValue() {
        guard !valuePane.isHidden, !valuePane.touched else { return }
        guard let f = grid.selection.focus, let at = source(f) else {
            valueCell = nil
            valuePane.show(title: "", detail: "Select a cell to see its value.", value: "", type: "", editable: false, font: font)
            return
        }
        valueCell = at
        let type = at.field < result.columnTypes.count ? result.columnTypes[at.field] : ""
        var shown = value(at)
        var note = type
        if let bytes = result.blobs[at.record]?[at.field], model?.isModified(row: at.record, col: at.field) != true {
            shown = Self.hexDump(bytes)
            note = "\(type) · \(bytes.count) bytes"
        } else if let shown { note = "\(type) · \(shown.count) character\(shown.count == 1 ? "" : "s")" }
        valuePane.show(title: result.columns[at.field], detail: note, value: shown, type: type, editable: canEdit(at), font: font)
    }

    /// Bytes as people read them: offset, hexadecimal, text. The first 64 KB.
    static func hexDump(_ data: Data) -> String {
        var lines: [String] = []
        let shown = Array(data.prefix(65_536))
        for start in stride(from: 0, to: shown.count, by: 16) {
            let part = shown[start..<min(start + 16, shown.count)]
            let hex = part.map { String(format: "%02X", $0) }.joined(separator: " ")
            let text = String(part.map { (32..<127).contains($0) ? Character(UnicodeScalar($0)) : "." })
            lines.append(String(format: "%06X  ", start) + hex.padding(toLength: 47, withPad: " ", startingAt: 0) + "  " + text)
        }
        if data.count > shown.count { lines.append("… \(data.count - shown.count) more bytes") }
        return lines.joined(separator: "\n")
    }

    // MARK: Editing

    private func isBlobPlaceholder(_ at: Source) -> Bool {
        guard let m = model, !m.isNew(at.record), !m.isModified(row: at.record, col: at.field) else { return false }
        return result.blobs[at.record]?[at.field] != nil
    }

    private func canEdit(_ at: Source) -> Bool {
        guard let m = model, !submitting else { return false }
        return !m.isDeleted(at.record) && !isBlobPlaceholder(at)
    }

    /// Enter, a double-click or a typed character on a cell.
    private func open(_ c: GridCellID, typed: String?) {
        guard let at = source(c) else { return }
        if canEdit(at) { beginEdit(row: c.row, col: c.col, typed: typed); return }
        guard typed == nil else { return NSSound.beep() }
        if isBlobPlaceholder(at) { note("Long binary values cannot be edited here.") }
        grid.select { $0.select(c) }
        showValuePane(true)
    }

    private func note(_ s: String) { skipped = s; updateBar() }

    /// Opens a cell for typing. Long text and text with several lines open in the value editor.
    func beginEdit(row: Int, col: Int, typed: String? = nil) {
        let c = GridCellID(row: row, col: col)
        guard let at = source(c), canEdit(at) else { return NSSound.beep() }
        commitActiveEdit()
        var raw = ""
        if case .value(let v?)? = model?.display(row: at.record, col: at.field) { raw = v }
        if typed == nil, raw.contains(where: \.isNewline) || raw.utf8.count > 2000 {
            grid.select { $0.select(c) }
            showValuePane(true)
            showValue()
            valuePane.focusText()
            return
        }
        grid.beginEditing(c, text: raw, typed: typed)
    }

    /// Drops the value being typed: the result it belongs to is going away.
    private func dropActiveEdit() {
        grid.endEditing(keep: false)
        valueCell = nil
        if valuePane.touched { valuePane.show(title: "", detail: "", value: "", type: "", editable: false, font: font) }
    }

    /// Takes the value being typed (in the cell or in the value editor) into the pending changes.
    func commitActiveEdit() {
        grid.endEditing(keep: true)
        valuePane.commit()
    }
    /// True while a value is being typed.
    var isEditingCell: Bool { grid.isEditing || valuePane.touched }

    /// `touched`: the user typed something, so an empty text means an empty string even where the cell was NULL or unset.
    private func commit(row: Int, col: Int, text: String, initial: String, touched: Bool) {
        guard let current = model, text != initial || (touched && text.isEmpty) else { return }
        if text.isEmpty, case .value(_?) = current.display(row: row, col: col), text == initial { return }
        model!.set(row: row, col: col, to: .text(text))
        cellsChanged()
    }

    private func cellsChanged() {
        grid.reload()
        updateBar()
        showValue()
    }

    private func setSelected(_ e: CellEdit) {
        guard let table = model?.table else { return }
        commitActiveEdit()
        var refused = 0
        eachSelected { at in
            if case .null = e, !table.columns[at.field].nullable { refused += 1; return }
            model?.set(row: at.record, col: at.field, to: e)
        }
        if refused > 0 { skipped = "\(refused) cell\(refused == 1 ? "" : "s") skipped: the column can’t be NULL"; NSSound.beep() }
        cellsChanged()
    }

    @objc private func addRowAction() { addRow() }
    @objc private func deleteRowsAction() { deleteSelectedRows() }
    @objc private func revertAction() {
        guard model != nil else { return }
        dropActiveEdit()
        model!.revertAll()
        newRowsChanged()
    }
    private func revertSelectedRows() {
        guard model != nil else { return }
        dropActiveEdit()
        for r in selectedRecords.sorted(by: >) { model!.revert(row: r) }
        newRowsChanged()
    }

    @discardableResult
    func addRow() -> Bool {
        guard model != nil, !submitting, !transposed else { return false }
        commitActiveEdit()
        model!.addRow()
        newRowsChanged()
        let row = presentation.recordCount - 1
        grid.select { $0.select(GridCellID(row: row, col: 0)) }
        if !fields.isEmpty { beginEdit(row: row, col: 0) }
        return true
    }

    @discardableResult
    func deleteSelectedRows() -> Bool {
        guard model != nil, !submitting, !transposed else { return false }
        commitActiveEdit()
        let rows = selectedRecords
        guard !rows.isEmpty else { return false }
        model!.delete(rows: rows)
        newRowsChanged()
        return true
    }

    /// Adds copies of the selected rows. A key the server numbers is left for it to fill.
    @discardableResult
    func duplicateSelectedRows() -> Bool {
        guard let m = model, !submitting, !transposed else { return false }
        commitActiveEdit()
        let rows = selectedRecords
        guard !rows.isEmpty else { return false }
        for record in rows {
            let copy = model!.addRow()
            for (field, column) in m.table.columns.enumerated() where !column.isAutoIncrement && !column.isGenerated {
                if let bytes = result.blobs[record]?[field], !m.isModified(row: record, col: field) {
                    model!.set(row: copy, col: field, to: .text(ResultExport.hexLiteral(bytes))); continue
                }
                switch m.display(row: record, col: field) {
                case .value(let v?): model!.set(row: copy, col: field, to: .text(v))
                case .value(nil): model!.set(row: copy, col: field, to: .null)
                case .defaultValue: model!.set(row: copy, col: field, to: .defaultValue)
                case .blank: break
                }
            }
        }
        newRowsChanged()
        let last = presentation.recordCount - 1
        grid.select { $0.selectRows(last - rows.count + 1, last, lastCol: grid.columns.count - 1) }
        return true
    }

    /// Puts the clipboard's cells into the pending changes, from the top left selected cell. One value fills the whole
    /// selection; rows past the end are added.
    func paste() {
        guard model != nil, !submitting, !transposed, let cells = GridClipboard.read(), !cells.isEmpty,
              let row0 = grid.selection.rows.first, let col0 = grid.selection.cols.first else { return NSSound.beep() }
        commitActiveEdit()
        let columns = model!.table.columns
        var refused = 0
        func put(_ v: String?, _ at: Source) {
            guard !model!.isDeleted(at.record), v != nil || columns[at.field].nullable else { refused += 1; return }
            model!.set(row: at.record, col: at.field, to: v.map(CellEdit.text) ?? .null)
        }
        if cells.count == 1, cells[0].count == 1 {
            eachSelected { put(cells[0][0], $0) }
        } else {
            let missing = row0 + cells.count - presentation.recordCount
            if missing > 0 { for _ in 0..<missing { model!.addRow() }; newRowsChanged() }
            for (r, line) in cells.enumerated() {
                for (c, v) in line.enumerated() where col0 + c < grid.columns.count {
                    if let at = source(GridCellID(row: row0 + r, col: col0 + c)) { put(v, at) }
                }
            }
            let width = min(cells.map(\.count).max() ?? 1, grid.columns.count - col0)
            grid.select { $0.select(GridCellID(row: row0, col: col0)); $0.extend(to: GridCellID(row: row0 + cells.count - 1, col: col0 + width - 1)) }
        }
        if refused > 0 { skipped = "\(refused) value\(refused == 1 ? "" : "s") skipped: the row is deleted or the column can’t be NULL" }
        cellsChanged()
    }

    private func commandKey(_ e: NSEvent) -> Bool {
        guard e.modifierFlags.intersection([.command, .shift, .control, .option]) == .command else { return false }
        if e.keyCode == 51 || e.keyCode == 117 { return deleteSelectedRows() }
        switch e.charactersIgnoringModifiers {
        case "n": return addRow()
        case "d": return duplicateSelectedRows()
        case "r" where hasPendingChanges == false: return false
        default: return false
        }
    }

    // MARK: Submit / preview

    @objc private func submitAction() { submit() }

    func submit() {
        commitActiveEdit()
        guard let m = model, m.hasChanges, !submitting, let handler = submitHandler else { return }
        let statements = m.statements()
        submitting = true
        updateBar()
        Task { [weak self] in
            do {
                let report = try await handler(statements)
                guard let self else { return }
                self.submitting = false
                self.model?.revertAll()
                self.newRowsChanged()
                self.onSubmitted?(report)
            } catch {
                guard let self else { return }
                self.submitting = false
                self.updateBar()
                DatabasePrompts.tell("Could Not Submit the Changes", error.localizedDescription, in: self.window)
            }
        }
    }

    /// True when the keyboard focus is on the cells, in an open cell or in the value editor.
    var containsFirstResponder: Bool {
        guard var r = window?.firstResponder else { return false }
        if let t = r as? NSTextView, t.isFieldEditor, let d = t.delegate as? NSResponder { r = d }
        guard let v = r as? NSView else { return false }
        return v.isDescendant(of: split)
    }

    func focusGrid() {
        if grid.selection.isEmpty, grid.rowCount > 0 { grid.select { $0.select(GridCellID(row: 0, col: 0)) } }
        grid.focusBody()
    }

    @objc private func previewAction() {
        commitActiveEdit()
        guard let m = model, m.hasChanges else { return }
        let form = FormPanel(title: "SQL to Be Executed", message: "Runs in a single transaction.",
                             fields: [.longText(initial: m.previewScript(), editable: false, mono: true, height: 260)],
                             confirm: "Close", cancel: nil, alternate: "Copy", width: 680)
        form.begin(for: window) { r in
            guard r?.alternate == true else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(m.previewScript(), forType: .string)
        }
    }

    // MARK: Following keys

    private func rowValues(_ record: Int) -> [String: String?] {
        Dictionary(result.columns.indices.map { (result.columns[$0], value((record, $0))) }, uniquingKeysWith: { a, _ in a })
    }

    /// Opens the row a foreign key value points at.
    private func follow(_ c: GridCellID) -> Bool {
        guard let onFollow, let at = source(c), let key = foreignKey?(at.field), value(at) != nil else { return false }
        onFollow(key, rowValues(at.record))
        return true
    }

    /// Opens the rows of other tables that point at a record. With several tables, a menu asks which.
    func findReferences(to record: Int, choose: ((NSMenu) -> Void)? = nil) async {
        guard let referencingKeys, let onFindReferences else { return }
        let row = rowValues(record), pointer = window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) } ?? .zero
        do {
            let keys = try await referencingKeys()
            switch keys.count {
            case 0: note("No table has a foreign key to this one.")
            case 1: onFindReferences(keys[0], row)
            default:
                let menu = NSMenu()
                for k in keys { menu.addItem(ActionMenuItem("\(k.table) (\(k.columns.joined(separator: ", ")))") { onFindReferences(k, row) }) }
                if let choose { choose(menu) } else { menu.popUp(positioning: nil, at: pointer, in: self) }
            }
        } catch { note("Could not read the foreign keys: \(error.localizedDescription)") }
    }

    // MARK: Copy

    var copyFormatTitleForTesting: String { copyFormatButton.items[copyFormatButton.selectedIndex].title }

    @objc private func syncCopyFormat() {
        copyFormatButton.select(ResultFormat.allCases.filter(\.isClipboard).firstIndex(of: CopyPreference.format) ?? 0)
    }
    @objc private func toggleCopyHeader(_ sender: NSMenuItem) { CopyPreference.includeHeader.toggle() }

    /// Some records and fields of the shown result, as a result of its own.
    private func part(records: [Int], fields: [Int]) -> QueryResult {
        let all = shownResult
        var r = QueryResult(columns: fields.map { all.columns[$0] }, columnTypes: fields.map { $0 < all.columnTypes.count ? all.columnTypes[$0] : "" },
                            rows: records.map { i in fields.map { $0 < all.rows[i].count ? all.rows[i][$0] : nil } })
        for (to, i) in records.enumerated() {
            for (col, f) in fields.enumerated() {
                if let b = all.blobs[i]?[f] { r.blobs[to, default: [:]][col] = b }
                if let k = all.sqlKeywords[i]?[f] { r.sqlKeywords[to, default: [:]][col] = k }
            }
        }
        return r
    }

    /// Copies the selected cells (every row that shows when nothing is selected) in the saved copy format. One cell alone is
    /// copied as its plain value.
    func copySelection() {
        if let c = grid.selection.single, let at = source(c) {
            let v = result.blobs[at.record]?[at.field].flatMap { model?.isModified(row: at.record, col: at.field) == true ? nil : ResultExport.hexLiteral($0) } ?? value(at)
            GridClipboard.write([[v]], text: v ?? "")
        } else { copySelection(as: CopyPreference.format, header: CopyPreference.includeHeader) }
    }

    func copySelection(as format: ResultFormat, header: Bool = false) {
        commitActiveEdit()
        let none = grid.selection.isEmpty
        let records = none ? (0..<presentation.recordCount).compactMap(presentation.record(at:)) : selectedRecords
        let picked = none ? fields : selectedFields
        let chosen = part(records: records, fields: picked)
        let cells: QueryResult
        if transposed {
            // As it shows: a line for each field, with its name when whole lines are copied.
            let named = none || selectsWholeRows
            cells = QueryResult(columns: (named ? ["Field"] : []) + records.map { "Row \($0 + 1)" },
                                rows: chosen.columns.indices.map { f in (named ? [chosen.columns[f]] : []) + chosen.rows.map { $0[f] } })
        } else { cells = chosen }
        var exact = cells.rows
        for (r, blobs) in cells.blobs { for (c, b) in blobs { exact[r][c] = ResultExport.hexLiteral(b) } }
        GridClipboard.write(exact, text: format.encode(cells, table: tableNameHint, header: header))
    }

    // MARK: Export

    @objc private func chooseExport(_ sender: NSButton) {
        exportMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 2), in: sender)
    }

    func exportMenu() -> NSMenu {
        let menu = NSMenu()
        for format in [ResultFormat.xlsx, .csv, .tsv, .json, .insert, .textTable] {
            menu.addItem(ActionMenuItem("\(format.title)…") { [weak self] in self?.saveResults(format) })
        }
        if let onExportAll {
            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: "All Rows of the Query"))
            for format in FullExport.formats { menu.addItem(ActionMenuItem("\(format.title), All Rows…") { onExportAll(format) }) }
        }
        return menu
    }

    /// The records an export covers: the selected rows when whole rows are selected, or else every row that shows.
    private var exportRecords: [Int] {
        !transposed && selectsWholeRows ? selectedRecords : (0..<presentation.recordCount).compactMap(presentation.record(at:))
    }

    nonisolated private static func encodeExport(_ format: ResultFormat, _ r: QueryResult, table: String) -> Data {
        if format == .xlsx { return XLSXWriter.workbook(r, rows: nil, sheetName: XLSXWriter.sanitizedSheetName(table == "table_name" ? "" : table)) }
        return Data(format.encode(r, table: table).utf8)
    }

    /// The bytes `saveResults` writes for `format`: the columns that show, in their order.
    func exportData(_ format: ResultFormat) -> Data {
        Self.encodeExport(format, part(records: exportRecords, fields: fields), table: tableNameHint)
    }

    private func saveResults(_ format: ResultFormat) {
        guard let window else { return }
        commitActiveEdit()
        let records = exportRecords
        let snapshot = part(records: records, fields: fields), table = tableNameHint
        let panel = NSSavePanel()
        panel.title = "Export Query Results"
        panel.message = !transposed && selectsWholeRows ? "Save the \(records.count) selected rows."
            : "Save the \(records.count) rows shown." + (result.truncated ? " The query has more: “All Rows” in the export menu saves them all." : "")
        panel.allowedContentTypes = [UTType(filenameExtension: format.rawValue) ?? .plainText]
        panel.nameFieldStringValue = (table == "table_name" ? "results" : table) + "." + format.rawValue
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            Task {
                do {
                    try await Task.detached { try Self.encodeExport(format, snapshot, table: table).write(to: url, options: .atomic) }.value
                } catch { DatabasePrompts.tell("Could Not Export the Rows", error.localizedDescription, in: window) }
            }
        }
    }

    @objc private func loadMoreTapped() { onLoadMore?() }

    // MARK: Menus

    func menu(forCell c: GridCellID?) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, enabled: Bool = true, key: String = "", _ run: @escaping () -> Void) {
            let i = ActionMenuItem(title, enabled: enabled, run)
            if !key.isEmpty { i.keyEquivalent = key; i.keyEquivalentModifierMask = [.command] }
            menu.addItem(i)
        }
        let at = c.flatMap(source), some = !grid.selection.isEmpty
        if let table = model?.table {
            let nullable = selectedFields.contains { table.columns[$0].nullable }
            add("Edit Cell", enabled: at.map(canEdit) ?? false) { [weak self] in if let c { self?.beginEdit(row: c.row, col: c.col) } }
            add("Set NULL", enabled: some && nullable) { [weak self] in self?.setSelected(.null) }
            add("Set Empty String", enabled: some) { [weak self] in self?.setSelected(.text("")) }
            add("Set DEFAULT", enabled: some) { [weak self] in self?.setSelected(.defaultValue) }
            menu.addItem(.separator())
            if !transposed {
                let n = grid.selection.rows.count, rows = n > 1 ? "Rows" : "Row"
                add("Add Row", key: "n") { [weak self] in self?.addRow() }
                add("Duplicate \(rows)", enabled: some, key: "d") { [weak self] in self?.duplicateSelectedRows() }
                add("Delete \(rows)", enabled: some, key: "\u{8}") { [weak self] in self?.deleteSelectedRows() }
                add("Revert \(rows)", enabled: some && hasPendingChanges) { [weak self] in self?.revertSelectedRows() }
                menu.addItem(.separator())
            }
        }
        if let c, let at, let key = foreignKey?(at.field), onFollow != nil {
            add("Go to Row in “\(key.referencedTable)”", enabled: value(at) != nil) { [weak self] in _ = self?.follow(c) }
        }
        if let at, referencingKeys != nil {
            add("Go to Referencing Rows…") { [weak self] in Task { await self?.findReferences(to: at.record) } }
        }
        if let c, at != nil {
            add("Filter by This Value") { [weak self] in self?.filterByValue(c, excludes: false) }
            add("Exclude This Value") { [weak self] in self?.filterByValue(c, excludes: true) }
        }
        if arrangement.filters { add("Clear Filters") { [weak self] in self?.clearFilters() } }
        if menu.items.last?.isSeparatorItem == false { menu.addItem(.separator()) }
        add("Copy", enabled: grid.rowCount > 0, key: "c") { [weak self] in self?.copySelection() }
        let copyAs = NSMenuItem(title: "Copy As", action: nil, keyEquivalent: "")
        let formats = NSMenu()
        for format in ResultFormat.allCases where format.isClipboard {
            let i = ActionMenuItem(format.title) { [weak self] in self?.copySelection(as: format, header: CopyPreference.includeHeader) }
            i.state = format == CopyPreference.format ? .on : .off
            formats.addItem(i)
        }
        copyAs.submenu = formats
        menu.addItem(copyAs)
        if model != nil, !transposed { add("Paste", enabled: some, key: "v") { [weak self] in self?.paste() } }
        menu.addItem(.separator())
        add(valuePane.isHidden ? "Show Value Editor" : "Hide Value Editor") { [weak self] in self?.toggleValuePane() }
        return menu
    }

    func menu(forColumn col: Int) -> NSMenu? {
        guard !transposed, grid.columns.indices.contains(col) else { return nil }
        let c = grid.columns[col], menu = NSMenu()
        menu.autoenablesItems = false
        func sort(_ title: String, _ ascending: Bool) {
            let i = ActionMenuItem(title) { [weak self] in self?.setSort([GridSort(field: c.source, ascending: ascending)]) }
            i.state = self.sort.contains(GridSort(field: c.source, ascending: ascending)) ? .on : .off
            menu.addItem(i)
        }
        sort("Sort Ascending", true)
        sort("Sort Descending", false)
        menu.addItem(ActionMenuItem("Clear Sort", enabled: !self.sort.isEmpty) { [weak self] in self?.setSort([]) })
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem("Hide Column", enabled: grid.columns.count > 1) { [weak self] in
            if let self { self.setHidden(self.layoutOfColumns.hidden.union([c.id])) }
        })
        let columns = NSMenuItem(title: "Columns", action: nil, keyEquivalent: "")
        let list = NSMenu()
        list.addItem(ActionMenuItem("Show All", enabled: !layoutOfColumns.hidden.isEmpty) { [weak self] in self?.setHidden([]) })
        list.addItem(.separator())
        for id in columnIDs {
            let i = ActionMenuItem(id) { [weak self] in if let self { self.setHidden(self.layoutOfColumns.hidden.symmetricDifference([id])) } }
            i.state = layoutOfColumns.hidden.contains(id) ? .off : .on
            list.addItem(i)
        }
        columns.submenu = list
        menu.addItem(columns)
        menu.addItem(ActionMenuItem("Fit Width") { [weak self] in self?.grid.fit(col) })
        menu.addItem(ActionMenuItem("Reset Columns", enabled: !layoutOfColumns.isDefault) { [weak self] in
            guard let self else { return }
            self.layoutOfColumns = ColumnLayout()
            DatabaseLayout.setColumnLayout(self.layoutOfColumns, for: self.layoutKey)
            self.showColumns()
        })
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem("Copy Column Name") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(c.title, forType: .string)
        })
        return menu
    }

    // MARK: Test hooks

    var headerShownForTesting: Bool { !result.columns.isEmpty && !grid.columns.isEmpty }
    var dataGridForTesting: DataGridView { grid }
    var valuePaneForTesting: ValuePane { valuePane }
    var valuePaneShownForTesting: Bool { !valuePane.isHidden }
    var countTextForTesting: String { countLabel.stringValue }
    var noteTextForTesting: String { noteLabel.stringValue }
    var loadMoreShownForTesting: Bool { !moreButton.isHidden }
    /// The rows on screen, as text.
    var shownRowsForTesting: [[String]] { (0..<grid.rowCount).map { r in grid.columns.indices.map { gridCell(r, $0).text } } }
    func setPendingForTesting(row: Int, col: Int, to edit: CellEdit) { model?.set(row: row, col: col, to: edit); cellsChanged() }
    func selectRowsForTesting(_ rows: IndexSet) { grid.select({ $0.selectRows(rows, lastCol: grid.columns.count - 1) }, reveal: false) }
}
