import AppKit
import MokaCore
import MokaAgents

/// The rows of one table, a page at a time, with a WHERE and an ORDER BY field instead of a query to write.
/// It has a server session of its own, like a console.
@MainActor
final class TableDataView: NSView, DatabaseTabContent, NSTextFieldDelegate {
    private let service: DatabaseService
    private let session: ConsoleSession
    /// The page on screen, or the one that is loading.
    private(set) var query: TableQuery
    /// The query whose rows are on screen, to go back to when a new one fails or is refused.
    private var shownQuery: TableQuery?
    /// Asked for while other rows were loading.
    private var nextQuery: TableQuery?
    private var counted: (condition: String, rows: Int)?
    /// How many rows meet the condition; nil until counted or until the last page was seen.
    private var total: Int? { counted.flatMap { $0.condition == shownQuery?.condition ? $0.rows : nil } }

    let grid = ResultsGridView()
    private lazy var refreshButton = FolioIconButton(symbol: "arrow.clockwise", tip: "Refresh (⌘R)", target: self, action: #selector(refreshTapped))
    private lazy var stopButton = FolioIconButton(symbol: "stop.fill", tip: "Cancel", target: self, action: #selector(cancelTapped))
    private lazy var consoleButton = FolioIconButton(symbol: "terminal", tip: "Open This Query in a Console", target: self, action: #selector(consoleTapped))
    private let whereBox = FlatTextBox(placeholder: "condition")
    private let orderBox = FlatTextBox(placeholder: "columns")
    private let statusLabel = NSTextField(labelWithString: "")
    private lazy var firstButton = FolioIconButton(symbol: "chevron.left.to.line", tip: "First Page", target: self, action: #selector(firstTapped), side: 22)
    private lazy var previousButton = FolioIconButton(symbol: "chevron.left", tip: "Previous Page (⌥⌘↑)", target: self, action: #selector(previousTapped), side: 22)
    private lazy var nextButton = FolioIconButton(symbol: "chevron.right", tip: "Next Page (⌥⌘↓)", target: self, action: #selector(nextTapped), side: 22)
    private lazy var lastButton = FolioIconButton(symbol: "chevron.right.to.line", tip: "Last Page", target: self, action: #selector(lastTapped), side: 22)
    private let rangeLabel = NSTextField(labelWithString: "")
    private lazy var countButton = FolioIconButton(symbol: "number", tip: "Count the Rows", target: self, action: #selector(countTapped), side: 22)
    private let sizePopup = FlatMenuButton(tip: "Rows per Page")
    static let pageSizes = [100, 500, 1000, 5000]

    private var work: Task<Void, Never>?
    private var cancelling = false
    private var running = false { didSet { if !running { cancelling = false }; updateControls() } }
    private var loadingRows = false
    private var importing = false
    private var loadedOnce = false
    private var closed = false

    var onTitleChange: ((String) -> Void)?
    var onSelectionChange: (() -> Void)?
    var handlesKeyboardShortcuts: (() -> Bool)?
    /// Shows the rows of a table that meet a condition (a followed key).
    var onOpenTable: ((TableSource, String) -> Void)?
    var onOpenConsole: ((String) -> Void)?
    /// The fields changed: the panel remembers them with the tab.
    var onQueryChange: (() -> Void)?

    var source: TableSource { query.source }
    var title: String { "\(source.table) · \(source.database)" }
    var tabSymbol: String { "tablecells" }
    var connectionID: UUID? { source.connection }
    var selectionAttachment: Attachment? { nil }

    init(service: DatabaseService, settings: AppSettings, source: TableSource, condition: String = "", order: String = "") {
        self.service = service
        session = ConsoleSession(service: service)
        query = TableQuery(source: source)
        query.condition = condition
        query.order = order
        query.pageSize = DatabaseLayout.pageSize
        super.init(frame: .zero)
        setup()
        applySettings(settings)
        showFields()
        updateControls()
        setStatus("Not loaded yet.")
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Layout

    private func setup() {
        func keyword(_ s: String) -> NSTextField {
            let l = NSTextField(labelWithString: s)
            l.font = UI.Font.monoUI(11)
            l.textColor = DBChrome.muted
            return l
        }
        for (box, name) in [(whereBox, "WHERE Condition"), (orderBox, "ORDER BY Columns")] {
            box.field.font = UI.Font.monoUI(12)
            box.field.delegate = self
            box.field.setAccessibilityLabel(name)
            box.setContentHuggingPriority(.init(1), for: .horizontal)
            box.setContentCompressionResistancePriority(.init(200), for: .horizontal)
            box.widthAnchor.constraint(greaterThanOrEqualToConstant: 70).isActive = true
        }
        stopButton.tint = { $0.poppy }
        let header = NSStackView(views: [refreshButton, stopButton, keyword("WHERE"), whereBox, keyword("ORDER BY"), orderBox, consoleButton])
        header.orientation = .horizontal
        header.spacing = 6
        header.edgeInsets = NSEdgeInsets(top: 3, left: 8, bottom: 3, right: 8)
        header.setClippingResistancePriority(.defaultLow, for: .horizontal)
        let headerBox = ThemedView()
        headerBox.bottomBorder = true
        let share = whereBox.widthAnchor.constraint(equalTo: orderBox.widthAnchor, multiplier: 2)
        share.priority = .defaultLow
        share.isActive = true

        statusLabel.font = UI.Font.ui(12)
        statusLabel.textColor = DBChrome.secondary
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        rangeLabel.font = UI.Font.monoUI(11.5)
        rangeLabel.textColor = DBChrome.secondary
        sizePopup.setItems(Self.pageSizes.map { ("\($0) rows", $0) })
        sizePopup.select(Self.pageSizes.firstIndex(of: query.pageSize) ?? 1)
        sizePopup.onSelect = { [weak self] i in self?.setPageSize(Self.pageSizes[i]) }
        let footer = NSStackView(views: [statusLabel, firstButton, previousButton, rangeLabel, countButton, nextButton, lastButton, sizePopup])
        footer.orientation = .horizontal
        footer.spacing = 4
        footer.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 4)
        footer.setClippingResistancePriority(.defaultLow, for: .horizontal)
        let footerBox = ThemedView()
        footerBox.topBorder = true

        headerBox.addSubview(header); footerBox.addSubview(footer)
        for v in [headerBox, grid, footerBox] as [NSView] { addSubview(v) }
        for v in [header, footer, headerBox, grid, footerBox] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false }
        for (inner, box) in [(header, headerBox), (footer, footerBox)] {
            NSLayoutConstraint.activate([
                inner.leadingAnchor.constraint(equalTo: box.leadingAnchor), inner.trailingAnchor.constraint(equalTo: box.trailingAnchor),
                inner.centerYAnchor.constraint(equalTo: box.centerYAnchor),
                box.leadingAnchor.constraint(equalTo: leadingAnchor), box.trailingAnchor.constraint(equalTo: trailingAnchor),
            ])
        }
        NSLayoutConstraint.activate([
            headerBox.topAnchor.constraint(equalTo: topAnchor), headerBox.heightAnchor.constraint(equalToConstant: FolioTool.tabHeaderHeight),
            grid.topAnchor.constraint(equalTo: headerBox.bottomAnchor), grid.bottomAnchor.constraint(equalTo: footerBox.topAnchor),
            grid.leadingAnchor.constraint(equalTo: leadingAnchor), grid.trailingAnchor.constraint(equalTo: trailingAnchor),
            footerBox.bottomAnchor.constraint(equalTo: bottomAnchor), footerBox.heightAnchor.constraint(equalToConstant: 28),
        ])

        grid.tableNameHint = source.table
        grid.submitHandler = { [weak self] statements in
            guard let self else { throw DatabaseError.notConnected }
            guard !self.running else { throw DatabaseError.message("The table is still loading. Submit again when it has finished.") }
            self.running = true
            defer { self.running = false }
            return try await self.session.submit(statements, on: self.source.connection)
        }
        grid.onSubmitted = { [weak self] report in
            self?.counted = nil
            var notice = "Submitted \(report.statements) change\(report.statements == 1 ? "" : "s")"
            if !report.warnings.isEmpty { notice = "⚠ " + notice + ". Warning: " + report.warnings.joined(separator: "; ") }
            self?.load(keep: true, notice: notice)
        }
        grid.onServerSort = { [weak self] sorts in
            guard let self else { return }
            var q = self.shownQuery ?? self.query
            q.order = TableQuery.order(sorts, columns: self.grid.result.columns)
            self.go(to: q)
        }
        grid.onServerFilter = { [weak self] field, value, excludes in
            guard let self, self.grid.result.columns.indices.contains(field) else { return }
            var q = self.shownQuery ?? self.query
            q.filter(column: self.grid.result.columns[field], value: value, excludes: excludes)
            self.go(to: q)
        }
        grid.onExportAll = { [weak self] format in self?.exportAll(format) }
    }

    func applySettings(_ s: AppSettings) { grid.applySettings(s) }

    private func showFields() {
        whereBox.field.stringValue = query.condition
        orderBox.field.stringValue = query.order
    }

    private func updateControls() {
        refreshButton.isEnabled = !running
        stopButton.isHidden = !running
        refreshButton.isHidden = running
        let first = shownQuery?.offset ?? 0 == 0, more = hasMore
        firstButton.isEnabled = !running && !first
        previousButton.isEnabled = !running && !first
        nextButton.isEnabled = !running && more
        lastButton.isEnabled = !running && more
        countButton.isHidden = total != nil
        countButton.isEnabled = !running && shownQuery != nil
        rangeLabel.stringValue = rangeText
    }

    private var hasMore: Bool { grid.result.truncated || total.map { (shownQuery?.offset ?? 0) + grid.result.rows.count < $0 } ?? false }

    /// "501–1000 of 12345"; "+" when there are more and nobody counted.
    private var rangeText: String {
        guard let q = shownQuery else { return "" }
        let n = grid.result.rows.count
        let of = total.map { " of \($0)" } ?? (grid.result.truncated ? " of \(q.offset + n)+" : "")
        return n == 0 ? "0 rows" + (q.offset > 0 ? of : "") : "\(q.offset + 1)–\(q.offset + n)" + of
    }

    private func setStatus(_ s: String, error: Bool = false) {
        statusLabel.stringValue = s.split(whereSeparator: \.isNewline).joined(separator: " ")
        statusLabel.textColor = error ? DBChrome.poppy : DBChrome.secondary
        statusLabel.toolTip = s
    }

    // MARK: Loading

    /// The tab came to the front: its rows load the first time.
    func shown() { if !loadedOnce { load() } }

    /// Loads another page, order or condition.
    func go(to q: TableQuery) {
        if running {
            // Loading more rows can wait for a moment; a submit or an export should not be followed by surprises.
            if loadingRows { nextQuery = q } else { NSSound.beep() }
            return
        }
        query = q
        showFields()
        load()
    }

    /// Opens the rows that meet a condition (a key followed from another table).
    func show(condition: String) {
        var q = query
        q.condition = condition
        q.offset = 0
        go(to: q)
    }

    /// `keep`: the same page again, so the selection and the scroll position stay.
    func load(keep: Bool = false, notice: String? = nil) {
        guard !running, !closed else { return }
        loadedOnce = true
        if let problem = query.problem { setStatus(problem, error: true); return }
        let q = query
        work = Task { [weak self] in
            guard let self else { return }
            guard await self.confirmDiscard() else { self.goBack(); return }
            self.running = true
            self.loadingRows = true
            defer {
                self.loadingRows = false
                self.running = false
                if let next = self.nextQuery { self.nextQuery = nil; self.go(to: next) }
            }
            self.setStatus("Loading…")
            do {
                let (r, _) = try await self.session.execute(q.page, maxRows: q.pageSize, database: q.source.database, on: q.source.connection, onEvent: { _ in })
                guard !self.closed else { return }
                self.shownQuery = q
                // The page after the last row says how many there are.
                if !r.truncated, !r.rows.isEmpty || q.offset == 0 { self.counted = (q.condition, q.offset + r.rows.count) }
                self.grid.show(r, keepPosition: keep)
                self.grid.serverSort = q.sorts(columns: r.columns)
                self.setStatus([notice, "\(Int((r.elapsed * 1000).rounded())) ms"].compactMap { $0 }.joined(separator: " · "))
                self.onQueryChange?()
                await self.findOutAboutTheTable()
            } catch {
                guard !self.closed else { return }
                let f = error as? SessionFailure
                self.setStatus((notice.map { $0 + " · " } ?? "") + (f?.message ?? error.localizedDescription), error: f?.cancelled != true)
                // Another page of the same rows failed: what shows is still the old one.
                if let s = self.shownQuery, s.condition == q.condition, s.order == q.order { self.query = s }
            }
        }
    }

    /// The fields show again what the grid shows.
    private func goBack() {
        if let shownQuery { query = shownQuery; showFields(); updateControls() }
    }

    /// Whether the rows can be edited, and where their keys point. The rows are already on screen.
    private func findOutAboutTheTable() async {
        guard let conn = service.liveConnection(source.connection) ?? session.connection else { return }
        let schema = service.schema(for: source.connection)
        let columns = grid.result.columns
        switch await EditableTable.analyze(sql: "SELECT * FROM \(source.sqlName)", resultColumns: columns, defaultDatabase: source.database, connection: conn, schema: schema) {
        case .success(let t): grid.setEditing(.editable(t))
        case .failure(let e): grid.setEditing(.readOnly(e.reason))
        }
        await GridLinks.connect(grid, to: source, service: service, conn: conn) { [weak self] table, condition in self?.onOpenTable?(table, condition) }
    }

    private func confirmDiscard() async -> Bool {
        grid.commitActiveEdit()
        guard grid.hasPendingChanges else { return true }
        let q = DatabasePrompts.Question(title: "Discard the table changes?",
            message: "“\(source.table)” has changes that were not submitted. Loading rows again discards them.", confirm: "Discard Changes")
        return await DatabasePrompts.ask(q, in: window) == .confirm
    }

    // MARK: Paging

    private func setPageSize(_ n: Int) {
        DatabaseLayout.pageSize = n
        var q = shownQuery ?? query
        q.pageSize = n
        q.offset = q.offset / n * n
        go(to: q)
    }

    private func page(at offset: Int) {
        var q = shownQuery ?? query
        q.offset = max(0, offset)
        go(to: q)
    }
    @objc private func firstTapped() { page(at: 0) }
    @objc private func previousTapped() { if let q = shownQuery { page(at: q.offset - q.pageSize) } }
    @objc private func nextTapped() { if let q = shownQuery { page(at: q.offset + q.pageSize) } }
    /// The last page needs the number of rows.
    @objc private func lastTapped() {
        work = Task { [weak self] in
            guard let self else { return }
            if self.total == nil { await self.count() }
            guard let total = self.total, total > 0 else { return }
            self.page(at: (total - 1) / self.query.pageSize * self.query.pageSize)
        }
    }
    @objc private func countTapped() { work = Task { [weak self] in await self?.count() } }

    private func count() async {
        guard !running, let q = shownQuery else { return }
        running = true
        defer { running = false }
        setStatus("Counting…")
        do {
            let (r, _) = try await session.execute(q.count, maxRows: 1, database: q.source.database, on: q.source.connection, onEvent: { _ in })
            if let n = r.rows.first?.first.flatMap({ $0 }).flatMap({ Int($0) }) { counted = (q.condition, n) }
            setStatus("\(Int((r.elapsed * 1000).rounded())) ms")
        } catch {
            let f = error as? SessionFailure
            setStatus(f?.message ?? error.localizedDescription, error: f?.cancelled != true)
        }
    }

    // MARK: Actions

    @objc private func refreshTapped() { refresh() }
    /// Takes what is in the fields and loads the rows again.
    func refresh() {
        if takeFields() { return }
        counted = nil
        load(keep: true)
    }

    /// Loads the rows for what the user typed in the fields; false when nothing changed.
    @discardableResult
    private func takeFields() -> Bool {
        var q = query
        q.condition = whereBox.field.stringValue
        q.order = orderBox.field.stringValue
        guard q != query else { return false }
        go(to: q)
        return true
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(insertNewline(_:)):
            if !takeFields() { refresh() }
            return true
        case #selector(cancelOperation(_:)):
            showFields()
            grid.focusGrid()
            return true
        default: return false
        }
    }

    @objc private func cancelTapped() {
        guard running else { return }
        guard let conn = session.connection else { work?.cancel(); return }
        if cancelling { Task { await session.abandon() }; return }
        cancelling = true
        setStatus("Cancelling…")
        Task { await conn.cancelCurrentQuery() }
    }

    @objc private func consoleTapped() { onOpenConsole?(query.allRows + "\nLIMIT \(query.pageSize)") }

    func exportAll(_ format: ResultFormat) {
        guard !running, query.problem == nil else { return NSSound.beep() }
        let q = query
        work = Task { [weak self] in
            guard let self, let url = await GridLinks.exportFile(format, name: q.source.table, in: self.window) else { return }
            await self.whileRunning {
                let n = try await GridLinks.export(q.allRows, format: format, table: q.source.table, to: url, session: self.session, database: q.source.database,
                                                   on: q.source.connection) { [weak self] in self?.setStatus($0) }
                return "Exported \(n) rows to \(url.lastPathComponent)"
            }
        }
    }

    /// Asks for a file and adds its rows to the table.
    func importCSV() {
        work = Task { [weak self] in
            guard let self, let url = await CSVImport.chooseFile(for: self.source.table, in: self.window) else { return }
            do {
                self.setStatus("Reading \(url.lastPathComponent)…")
                let conn = try await self.service.connection(for: self.source.connection)
                let columns = try await self.service.schema(for: self.source.connection).details(of: self.source.table, in: self.source.database, from: conn, fresh: true).columns
                var csv = try await Task.detached { CSVImport(text: try CSVImport.read(url), columns: columns) }.value
                let into = csv.mapping(columns).map(\.column.name), unknown = csv.unknown(columns)
                guard !csv.dataRows.isEmpty, !into.isEmpty else { return self.setStatus("The file has no rows for this table.", error: true) }
                var message = "\(csv.dataRows.count) rows into “\(self.source.table)”: \(into.joined(separator: ", "))."
                if !unknown.isEmpty { message += "\nNot in the table, left out: \(unknown.joined(separator: ", "))." }
                let form = FormPanel(title: "Import \(url.lastPathComponent)", message: message, fields: [
                    .choice("First Line", items: ["Column Names", "Data"], selected: csv.hasHeader ? 0 : 1),
                    .choice("Empty Values", items: ["NULL Where Allowed", "Empty Text"]),
                ], confirm: "Import")
                let answer = await withCheckedContinuation { cont in form.begin(for: self.window) { cont.resume(returning: $0) } }
                guard let answer else { return self.setStatus("") }
                csv.hasHeader = answer.index(0) == 0
                csv.emptyIsNull = answer.index(1) == 0
                await self.add(csv, columns: columns)
            } catch { self.setStatus(error.localizedDescription, error: true) }
        }
    }

    /// Adds the rows of a file: all of them or, where the server has transactions, none.
    func add(_ csv: CSVImport, columns: [ColumnInfo]) async {
        let table = source, all = service.store.connection(id: table.connection).map { ConsoleSession.hasTransactions($0) } ?? false
        var done = 0
        importing = true
        defer { importing = false }
        await whileRunning {
            let batches = await Task.detached { csv.statements(into: table, columns: columns) }.value
            guard !batches.isEmpty else { throw DatabaseError.message("The file has no rows for this table.") }
            func run(_ sql: String) async throws {
                _ = try await self.session.execute(sql, maxRows: 1, database: table.database, on: table.connection, onEvent: { _ in })
            }
            if all { try await run("START TRANSACTION") }
            for b in batches {
                self.setStatus("Importing… \(done) of \(csv.dataRows.count) rows")
                do { try await run(b.sql) }
                catch {
                    if all { try? await run("ROLLBACK") }
                    let f = error as? SessionFailure
                    let kept = all || done == 0 ? "Nothing was imported." : "The first \(done) rows were imported."
                    throw SessionFailure(message: "Rows \(b.rows.lowerBound)–\(b.rows.upperBound): \(f?.message ?? error.localizedDescription) \(kept)", reported: false)
                }
                done = b.rows.upperBound
            }
            if all { try await run("COMMIT") }
            return "Imported \(done) rows"
        }
        guard done == csv.dataRows.count, !grid.hasPendingChanges else { return }
        counted = nil
        load(keep: true, notice: "Imported \(done) rows")
    }

    /// Runs something long in this tab's session: the buttons follow, and its answer or its error is the status.
    private func whileRunning(_ body: () async throws -> String) async {
        guard !running else { return }
        running = true
        defer { running = false }
        do { setStatus(try await body()) }
        catch {
            let f = error as? SessionFailure
            setStatus(f?.message ?? error.localizedDescription, error: f?.cancelled != true)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard handlesKeyboardShortcuts?() ?? true else { return false }
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        if mods == .command, isReturn, grid.containsFirstResponder, grid.hasPendingChanges || grid.isEditingCell { grid.submit(); return true }
        guard focusIsInside else { return super.performKeyEquivalent(with: event) }
        if mods == .command, event.charactersIgnoringModifiers == "r" { refresh(); return true }
        if mods == [.command, .option], event.keyCode == 125, nextButton.isEnabled { nextTapped(); return true }
        if mods == [.command, .option], event.keyCode == 126, previousButton.isEnabled { previousTapped(); return true }
        return super.performKeyEquivalent(with: event)
    }

    private var focusIsInside: Bool {
        guard var r = window?.firstResponder else { return false }
        if let tv = r as? NSTextView, tv.isFieldEditor, let d = tv.delegate as? NSResponder { r = d }
        return (r as? NSView)?.isDescendant(of: self) ?? false
    }

    // MARK: Tab

    func focusContent() { grid.focusGrid() }
    func reloadConnections() {}
    func refreshSchema() {}
    func saveNow() {}
    var losesWorkOnDisconnect: Bool { session.hasUncommittedWork }
    func unfinishedWork() -> [String] {
        grid.commitActiveEdit()
        let n = grid.pendingChangeCount
        return (n > 0 ? ["\(n) table change\(n == 1 ? "" : "s") not submitted"] : []) + (importing ? ["an import still running"] : [])
    }
    func confirmClose() async -> Bool {
        guard await confirmDiscard() else { return false }
        guard importing else { return true }
        let q = DatabasePrompts.Question(title: "Stop the import?", message: "Rows are still being added to “\(source.table)”.", confirm: "Stop and Close")
        return await DatabasePrompts.ask(q, in: window) == .confirm
    }
    func endSession() async {
        closed = true
        if running, let conn = session.connection { await conn.cancelCurrentQuery() }
        work?.cancel()
        await session.close()
    }

    // MARK: Test hooks

    var statusForTesting: String { statusLabel.stringValue }
    var rangeForTesting: String { rangeLabel.stringValue }
    var whereFieldForTesting: NSTextField { whereBox.field }
    var orderFieldForTesting: NSTextField { orderBox.field }
    var pagingForTesting: (first: NSButton, previous: NSButton, next: NSButton, last: NSButton, count: NSButton) { (firstButton, previousButton, nextButton, lastButton, countButton) }
    func waitForTesting() async {
        for _ in 0..<5 { await work?.value; await Task.yield() }
    }
}
