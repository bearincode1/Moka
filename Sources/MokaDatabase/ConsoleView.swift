import AppKit
import MokaCore
import MokaAgents

/// One SQL console: editor + run controls + results grid + status line.
@MainActor
/// Entry points the app target uses to format SQL (⌥⌘L).
public enum SQLReformat {
    /// Formats the SQL console that holds `responder`; false when the responder is not inside one.
    @MainActor public static func reformatConsole(containing responder: NSResponder?) -> Bool {
        var v = responder as? NSView
        while let cur = v {
            if let c = cur as? ConsoleView { c.performReformat(); return true }
            v = cur.superview
        }
        return false
    }

    /// Formats the selection (or, with none, the whole text view) as one undoable edit. False when it can't be tokenized.
    @MainActor public static func format(_ tv: NSTextView) -> Bool {
        let sel = tv.selectedRange
        let range = sel.length > 0 ? sel : NSRange(location: 0, length: (tv.string as NSString).length)
        let original = (tv.string as NSString).substring(with: range)
        guard var out = SQLFormatter.format(original) else { return false }
        if sel.length > 0, !original.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(";") {
            var t = out.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.hasSuffix(";") { t.removeLast() }
            out = t
        }
        guard out != original else { return true }
        guard tv.shouldChangeText(in: range, replacementString: out) else { return true }
        tv.textStorage?.replaceCharacters(in: range, with: out)
        tv.didChangeText()
        tv.undoManager?.setActionName("Format SQL")
        tv.setSelectedRange(NSRange(location: range.location, length: 0))
        return true
    }
}

final class ConsoleView: NSView, NSMenuDelegate {
    let service: DatabaseService
    private(set) var connectionID: UUID?
    private(set) var database: String?
    private var settings: AppSettings

    private let editor: SQLEditorHost
    private let grid = ResultsGridView()
    private let connPopup = FlatMenuButton(tip: "Connection")
    private let dbPopup = FlatMenuButton(tip: "Database")
    private lazy var runButton = ToolbarIconButton(symbol: "play.fill", tip: "Run statement (⌘↩)", target: self, action: #selector(runStatement))
    private lazy var runAllButton = ToolbarIconButton(symbol: "forward.fill", tip: "Run script (⌥⌘↩)", target: self, action: #selector(runScript))
    private lazy var cancelButton = ToolbarIconButton(symbol: "stop.fill", tip: "Cancel", target: self, action: #selector(cancel))
    /// Roast twins of run / cancel (enamel `run` and `stop`); `applyRoastHeader()` shows one set and hides the other.
    private lazy var roastRunButton = RoastButton(kind: .icon(.run, fallbackSymbol: "play.fill"), title: "", target: self, action: #selector(runStatement))
    private lazy var roastCancelButton = RoastButton(kind: .icon(.stop, fallbackSymbol: "stop.fill"), title: "", target: self, action: #selector(cancel))
    private lazy var headerHeight = headerBox.heightAnchor.constraint(equalToConstant: UI.Control.header)
    private let headerBox = ThemedView()
    private var roastObserver: RoastAppearanceObserver?
    private lazy var historyButton = ToolbarIconButton(symbol: "clock.arrow.circlepath", tip: "History", target: self, action: #selector(showHistory(_:)))
    private let limitBox = FlatTextBox(placeholder: "500")
    private var limitField: NSTextField { limitBox.field }
    private let statusLabel = NSTextField(labelWithString: "")
    private let split = ThemedSplitView()
    private var runTask: Task<Void, Never>?
    private var running = false { didSet { updateRunButtons() } }
    var onSelectionChange: (() -> Void)?
    var selectionAttachment: Attachment? {
        let range = editor.sqlSelection
        let sql = editor.sqlText as NSString
        guard range.length > 0, range.location != NSNotFound, NSMaxRange(range) <= sql.length else { return nil }
        let start = editor.sqlText.position(ofUTF16Offset: range.location).line + 1
        let end = editor.sqlText.position(ofUTF16Offset: NSMaxRange(range) - 1).line + 1
        let name = consoleFile?.url.lastPathComponent ?? "Console"
        let lines = start == end ? "L\(start)" : "L\(start)–\(end)"
        let uri = consoleFile?.url.absoluteString ?? "moka:sql-console"
        return Attachment(kind: .selection, label: "\(name) · \(lines)",
                          block: .resource(uri: uri + "#" + lines, text: sql.substring(with: range), mimeType: "text/sql"))
    }

    @objc private func selectionChanged() { onSelectionChange?() }

    var onTitleChange: ((String) -> Void)?
    /// Persistent console file (DataGrip-style). nil for throwaway consoles (e.g. "Open Table Data").
    private(set) var consoleFile: ConsoleFile?
    /// Called after the console is written to disk (the Consoles list refreshes its edit times).
    var onSaved: (() -> Void)?
    private var fileStore: ConsoleFileStore?
    private var saveTask: Task<Void, Never>?

    var title: String {
        if let f = consoleFile { return database.map { "\(f.name) · \($0)" } ?? f.name }
        let name = connectionID.flatMap { service.store.connection(id: $0)?.name } ?? "Console"
        return database.map { "\(name) · \($0)" } ?? name
    }

    /// Binds this console to a file: its text is auto-saved (debounced) together with the selected schema.
    func attach(file: ConsoleFile, store: ConsoleFileStore) {
        consoleFile = file
        fileStore = store
        NotificationCenter.default.addObserver(self, selector: #selector(sqlChanged), name: NSText.didChangeNotification, object: editor.sqlTextView)
        onTitleChange?(title)
    }

    func renamed(to file: ConsoleFile) { consoleFile = file; onTitleChange?(title) }
    /// The file is being deleted: stop auto-saving into it.
    func detachWithoutSaving() { saveTask?.cancel(); consoleFile = nil; fileStore = nil }

    @objc private func sqlChanged() { scheduleSave() }

    private func scheduleSave() {
        guard consoleFile != nil else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    /// Writes the console to disk immediately (also called on close/quit).
    func saveNow() {
        guard let f = consoleFile, let store = fileStore else { return }
        store.save(f, sql: editor.sqlText, database: database)
        onSaved?()
    }

    init(service: DatabaseService, settings: AppSettings, connectionID: UUID?, database: String?, initialSQL: String = "") {
        self.service = service
        self.settings = settings
        self.connectionID = connectionID
        self.database = database
        self.editor = ConsoleView.makeEditor(settings: settings)
        super.init(frame: .zero)
        setup()
        editor.sqlText = initialSQL
        reloadConnections()
        wireCompletion()
        for name in [NSTextView.didChangeSelectionNotification, NSText.didChangeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(selectionChanged), name: name, object: editor.sqlTextView)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    private func updateRunButtons() {
        runButton.isEnabled = !running; runAllButton.isEnabled = !running; cancelButton.isEnabled = running
        runButton.image = running ? DBChrome.coloredSymbol("play.fill", DBChrome.secondary, tip: "Run") : DBChrome.coloredSymbol("play.fill", DBChrome.green, tip: "Run")
        runAllButton.image = running ? DBChrome.coloredSymbol("forward.fill", DBChrome.secondary, tip: "Run script")
                                     : DBChrome.coloredSymbol("forward.fill", DBChrome.green, tip: "Run script")
        cancelButton.image = running ? DBChrome.coloredSymbol("stop.fill", UI.Status.danger, tip: "Cancel") : DBChrome.coloredSymbol("stop.fill", DBChrome.secondary, tip: "Cancel")
        roastRunButton.isEnabled = !running; roastCancelButton.isEnabled = running
    }

    /// Shows the Roast run / cancel icon buttons under a Roast theme and today's toolbar buttons otherwise. Only the
    /// visible run button owns ⌘↩, so the shortcut is never handled twice.
    func applyRoastHeader() {
        let isRoast = IconCatalog.isRoast(for: self)
        runButton.isHidden = isRoast; cancelButton.isHidden = isRoast
        roastRunButton.isHidden = !isRoast; roastCancelButton.isHidden = !isRoast
        for b in [runButton, roastRunButton] as [NSButton] { b.keyEquivalent = ""; b.keyEquivalentModifierMask = [] }
        let owner: NSButton = isRoast ? roastRunButton : runButton
        owner.keyEquivalent = "\r"; owner.keyEquivalentModifierMask = [.command]
        headerHeight.constant = isRoast ? 40 : UI.Control.header
        roastRunButton.toolTip = runButton.toolTip; roastCancelButton.toolTip = cancelButton.toolTip
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); roastObserver?.appearanceChanged() }

    /// The run / cancel buttons that are showing.
    var visibleRunButtonsForTesting: [NSButton] { [runButton, roastRunButton, cancelButton, roastCancelButton].filter { !$0.isHidden } }
    /// How many visible run buttons bind ⌘↩ (must be one).
    var keyEquivalentOwnersForTesting: Int { visibleRunButtonsForTesting.filter { $0.keyEquivalent == "\r" }.count }

    var sqlTextViewForTesting: NSTextView { editor.sqlTextView }
    var runScriptButtonForTesting: NSButton { runAllButton }
    var statusTextForTesting: String { statusLabel.stringValue }

    /// Formats the selection, or else the statement under the cursor, as one undoable edit.
    func formatSQL() {
        let tv = editor.sqlTextView
        let ns = tv.string as NSString
        let sel = tv.selectedRange
        let range: NSRange
        if sel.length > 0 { range = sel }
        else if let r = SQLText.statementRange(at: sel.location, in: tv.string) { range = r }
        else { NSSound.beep(); return }
        let original = ns.substring(with: range)
        guard var out = SQLFormatter.format(original) else { NSSound.beep(); return }
        // The formatter terminates with `;`; keep that only when the original had one.
        if !original.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(";") {
            var t = out.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.hasSuffix(";") { t.removeLast() }
            out = t
        }
        guard out != original else { return }
        guard tv.shouldChangeText(in: range, replacementString: out) else { return }
        tv.textStorage?.replaceCharacters(in: range, with: out)
        tv.didChangeText()
        tv.undoManager?.setActionName("Format SQL")
        tv.setSelectedRange(NSRange(location: range.location, length: 0))
    }
    func performReformat() { formatSQL() }

    private func setup() {
        runAllButton.keyEquivalent = "\r"; runAllButton.keyEquivalentModifierMask = [.command, .option]
        updateRunButtons()
        roastObserver = RoastAppearanceObserver { [weak self] in self?.applyRoastHeader() }
        connPopup.onSelect = { [weak self] _ in self?.connectionChanged() }
        dbPopup.onSelect = { [weak self] _ in self?.databaseChanged() }
        limitField.alignment = .right
        limitField.stringValue = "500"
        limitBox.widthAnchor.constraint(equalToConstant: 64).isActive = true
        let limitLabel = NSTextField(labelWithString: "Limit")
        limitLabel.font = UI.Font.ui(UI.Font.body)
        limitLabel.textColor = DBChrome.secondary

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let header = NSStackView(views: [connPopup, dbPopup, runButton, roastRunButton, runAllButton, cancelButton, roastCancelButton, historyButton, spacer, limitLabel, limitBox])
        header.orientation = .horizontal
        header.spacing = 4
        header.setCustomSpacing(10, after: dbPopup)
        header.edgeInsets = NSEdgeInsets(top: 3, left: 8, bottom: 3, right: 8)
        header.translatesAutoresizingMaskIntoConstraints = false
        headerBox.bottomBorder = true
        headerBox.translatesAutoresizingMaskIntoConstraints = false
        headerBox.addSubview(header)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: headerBox.topAnchor), header.bottomAnchor.constraint(equalTo: headerBox.bottomAnchor),
            header.leadingAnchor.constraint(equalTo: headerBox.leadingAnchor), header.trailingAnchor.constraint(equalTo: headerBox.trailingAnchor),
            headerHeight,
        ])

        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.font = UI.Font.ui(UI.Font.caption)
        statusLabel.textColor = DBChrome.secondary
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        let statusBox = ThemedView()
        statusBox.topBorder = true
        statusBox.translatesAutoresizingMaskIntoConstraints = false
        statusBox.addSubview(statusLabel)
        NSLayoutConstraint.activate([
            statusLabel.leadingAnchor.constraint(equalTo: statusBox.leadingAnchor, constant: 10),
            statusLabel.trailingAnchor.constraint(equalTo: statusBox.trailingAnchor, constant: -10),
            statusLabel.centerYAnchor.constraint(equalTo: statusBox.centerYAnchor),
            statusBox.heightAnchor.constraint(equalToConstant: UI.Control.small),
        ])

        split.isVertical = false
        split.dividerStyle = .thin
        split.translatesAutoresizingMaskIntoConstraints = false
        editor.translatesAutoresizingMaskIntoConstraints = false
        grid.translatesAutoresizingMaskIntoConstraints = false
        split.addArrangedSubview(editor)
        split.addArrangedSubview(grid)
        editor.heightAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true
        grid.heightAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true
        addSubview(headerBox); addSubview(split); addSubview(statusBox)
        NSLayoutConstraint.activate([
            headerBox.topAnchor.constraint(equalTo: topAnchor), headerBox.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerBox.trailingAnchor.constraint(equalTo: trailingAnchor),
            split.topAnchor.constraint(equalTo: headerBox.bottomAnchor), split.leadingAnchor.constraint(equalTo: leadingAnchor),
            split.trailingAnchor.constraint(equalTo: trailingAnchor), split.bottomAnchor.constraint(equalTo: statusBox.topAnchor),
            statusBox.leadingAnchor.constraint(equalTo: leadingAnchor), statusBox.trailingAnchor.constraint(equalTo: trailingAnchor),
            statusBox.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        grid.applySettings(settings)
        grid.submitHandler = { [weak self] statements in
            guard let self, let id = self.connectionID else { throw DatabaseError.notConnected }
            let conn = try await self.service.connection(for: id)
            return try await TableEditExecutor.submit(statements, on: conn)
        }
        grid.onSubmitted = { [weak self] report in self?.submitted(report) }
        applyRoastHeader()
        setStatus("Ready. ⌘↩ runs the statement under the cursor, ⌥⌘↩ runs the whole script.", error: false)
    }

    func applySettings(_ s: AppSettings) {
        settings = s
        editor.applySettings(s)
        grid.applySettings(s)
    }

    func focusEditor() { editor.focusEditor() }

    override func layout() {
        super.layout()
        if split.subviews.count == 2, !didSetDivider, bounds.height > 100 {
            didSetDivider = true
            split.setPosition(bounds.height * 0.4, ofDividerAt: 0)
        }
    }
    private var didSetDivider = false

    // MARK: Editor factory

    static func makeEditor(settings: AppSettings) -> SQLEditorHost {
        CodeSQLEditor(settings: settings)
    }

    // MARK: Connections

    func reloadConnections() {
        let conns = service.store.connections
        var items: [(title: String, object: Any?)] = conns.map { ($0.name, $0.id) }
        if conns.isEmpty { items = [("No connections", nil)] }
        connPopup.setItems(items)
        if let id = connectionID, let i = conns.firstIndex(where: { $0.id == id }) { connPopup.select(i) }
        else if let first = conns.first { connectionID = first.id; connPopup.select(0) }
        else { connectionID = nil }
        reloadDatabases()
    }

    func setConnection(_ id: UUID, database: String?) {
        connectionID = id
        self.database = database
        reloadConnections()
        onTitleChange?(title)
    }

    func insertText(_ s: String) {
        let tv = editor.sqlTextView
        tv.insertText(s, replacementRange: tv.selectedRange())
    }

    private func reloadDatabases() {
        let def = connectionID.flatMap { service.store.connection(id: $0)?.database } ?? ""
        var items: [(title: String, object: Any?)] = [(def.isEmpty ? "(no database)" : def, def.isEmpty ? nil : def)]
        guard let id = connectionID else { dbPopup.setItems(items); dbPopup.select(0); return }
        let cached = service.schema(for: id).databases
        for d in cached where d != def { items.append((d, d)) }
        // A saved console remembers its schema even before the server's list is loaded.
        if let db = database, !items.contains(where: { ($0.object as? String) == db }) { items.append((db, db)) }
        dbPopup.setItems(items)
        if let db = database, let i = items.firstIndex(where: { ($0.object as? String) == db }) { dbPopup.select(i) } else { dbPopup.select(0) }
        if cached.isEmpty, service.isConnected(id) { refreshSchema() }
    }

    func refreshSchema() {
        guard let id = connectionID, let conn = service.liveConnection(id) else { return }
        let schema = service.schema(for: id)
        let db = effectiveDatabase
        Task { [weak self] in
            await schema.prefetch(conn, database: db)
            self?.reloadDatabasesIfNeeded()
        }
    }

    private func reloadDatabasesIfNeeded() {
        guard let id = connectionID else { return }
        let cached = service.schema(for: id).databases
        if !cached.isEmpty, dbPopup.numberOfItems < cached.count { reloadDatabases() }
    }

    private var effectiveDatabase: String? {
        database ?? connectionID.flatMap { service.store.connection(id: $0)?.database }.flatMap { $0.isEmpty ? nil : $0 }
    }

    private func connectionChanged() {
        guard let id = connPopup.selectedObject as? UUID else { return }
        connectionID = id
        database = nil
        reloadDatabases()
        onTitleChange?(title)
        // Connect eagerly so databases / completion become available.
        Task { [weak self] in
            do { _ = try await self?.service.connection(for: id); self?.refreshSchema() }
            catch { self?.setStatus(error.localizedDescription, error: true) }
        }
    }

    private func databaseChanged() {
        database = dbPopup.selectedObject as? String
        onTitleChange?(title)
        refreshSchema()
        saveNow()
    }

    // MARK: Running

    private var rowLimit: Int {
        let v = Int(limitField.stringValue.trimmingCharacters(in: .whitespaces)) ?? 500
        return max(1, min(v, 1_000_000))
    }

    @objc private func runStatement() { run(script: false) }
    @objc private func runScript() { run(script: true) }

    @objc private func cancel() {
        guard let id = connectionID, let conn = service.liveConnection(id) else { return }
        setStatus("Cancelling…", error: false)
        Task { await conn.cancelCurrentQuery() }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // ⌘↩ submits pending grid edits while the grid has focus (instead of running the statement).
        if event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command, event.keyCode == 36 || event.keyCode == 76,
           grid.containsFirstResponder, grid.hasPendingChanges {
            grid.submit()
            return true
        }
        if event.modifierFlags.intersection([.command, .shift, .option, .control]) == [.command, .shift], event.keyCode == 36 || event.keyCode == 76 {
            formatSQL()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// The statement whose result is shown in the grid, for the post-submit refresh.
    private var lastRun: (sql: String, statements: [String])?
    private var pendingNotice: String?

    private func submitted(_ report: SubmitReport) {
        guard let last = lastRun else { return }
        var notice = "Submitted \(report.statements) change\(report.statements == 1 ? "" : "s") (\(report.affected) row\(report.affected == 1 ? "" : "s") affected)."
        if !report.warnings.isEmpty { notice += " Warning: " + report.warnings.joined(separator: "; ") }
        pendingNotice = report.warnings.isEmpty ? notice : "⚠ " + notice
        perform(sql: last.sql, statements: last.statements, confirmWrites: false)
    }

    private func confirmDiscardEdits() async -> Bool {
        await withCheckedContinuation { cont in
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Discard pending table changes?"
            alert.informativeText = "The grid has uncommitted edits. Running a new statement will discard them."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Discard")
            if let w = window { alert.beginSheetModal(for: w) { cont.resume(returning: $0 == .alertSecondButtonReturn) } }
            else { cont.resume(returning: alert.runModal() == .alertSecondButtonReturn) }
        }
    }

    func run(script: Bool) {
        guard !running else { return }
        guard let id = connectionID, let cfg = service.store.connection(id: id) else {
            setStatus("Select a connection first.", error: true); return
        }
        let text = editor.sqlText as NSString
        let sel = editor.sqlSelection
        let sql: String
        if script { sql = text as String }
        else if sel.length > 0 { sql = text.substring(with: sel) }
        else { sql = SQLText.statement(at: sel.location, in: text as String) ?? "" }
        let statements = SQLText.split(sql)
        guard !statements.isEmpty else { setStatus("Nothing to run.", error: true); return }
        if cfg.readOnly, let bad = statements.first(where: { !SQLText.isReadOnly($0) }) {
            setStatus("Connection \"\(cfg.name)\" is read-only; refusing \(SQLText.firstKeyword(bad)?.uppercased() ?? "statement").", error: true)
            return
        }
        perform(sql: sql, statements: statements, confirmWrites: true)
    }

    private func perform(sql: String, statements: [String], confirmWrites: Bool) {
        guard !running, let id = connectionID else { return }
        let limit = rowLimit
        let db = effectiveDatabase
        running = true
        setStatus("Running…", error: false)
        runTask = Task { [weak self] in
            guard let self else { return }
            defer { self.running = false }
            if confirmWrites, self.grid.hasPendingChanges {
                if !(await self.confirmDiscardEdits()) { self.setStatus("Cancelled.", error: false); return }
            }
            if confirmWrites, let unsafe = statements.first(where: { SQLText.isUnsafeWrite($0) }) {
                let ok = await self.confirmUnsafe(unsafe)
                if !ok { self.setStatus("Cancelled.", error: false); return }
            }
            let started = Date()
            do {
                let conn = try await self.service.connection(for: id)
                let r = try await conn.execute(sql, maxRows: limit, database: db)
                self.grid.tableNameHint = SQLText.tableName(in: statements.last ?? "") ?? "table_name"
                var editing = GridEditability.none
                if statements.count == 1, !r.columns.isEmpty, SQLText.firstKeyword(statements[0]) == "select" {
                    self.lastRun = (sql, statements)
                    switch await EditableTable.analyze(sql: statements[0], resultColumns: r.columns, defaultDatabase: db, connection: conn) {
                    case .success(let t): editing = .editable(t)
                    case .failure(let e): editing = .readOnly(e.reason)
                    }
                } else { self.lastRun = nil }
                self.grid.show(r, editing: editing)
                self.showStatus(r)
                if let n = self.pendingNotice { self.pendingNotice = nil; self.statusLabel.stringValue = n + " · " + self.statusLabel.stringValue; self.statusLabel.toolTip = self.statusLabel.stringValue }
                if confirmWrites { self.service.store.addHistory(QueryHistoryEntry(sql: sql, database: db, elapsed: r.elapsed), for: id) }
                self.refreshSchema()
            } catch {
                let msg = error.localizedDescription
                self.setStatus(msg, error: true)
                if confirmWrites { self.service.store.addHistory(QueryHistoryEntry(sql: sql, database: db, elapsed: Date().timeIntervalSince(started), failed: true), for: id) }
            }
        }
    }

    private func confirmUnsafe(_ stmt: String) async -> Bool {
        await withCheckedContinuation { cont in
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Statement has no WHERE clause"
            let first = stmt.split(whereSeparator: \.isNewline).first.map(String.init) ?? stmt
            alert.informativeText = "\(first.prefix(160))\n\nThis will affect every row of the table. Run it anyway?"
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Run Anyway")
            if let w = window {
                alert.beginSheetModal(for: w) { cont.resume(returning: $0 == .alertSecondButtonReturn) }
            } else {
                cont.resume(returning: alert.runModal() == .alertSecondButtonReturn)
            }
        }
    }

    private func showStatus(_ r: QueryResult) {
        let ms = Int((r.elapsed * 1000).rounded())
        var parts: [String] = []
        if !r.columns.isEmpty {
            parts.append("\(r.rows.count) row\(r.rows.count == 1 ? "" : "s")")
            if r.truncated { parts.append("truncated (limit \(rowLimit))") }
        } else if let a = r.affectedRows {
            parts.append("\(a) row\(a == 1 ? "" : "s") affected")
        } else { parts.append("OK") }
        parts.append("\(ms) ms")
        if let m = r.message, m != "OK" { parts.append(m) }
        setStatus(parts.joined(separator: " · "), error: false)
    }

    private func setStatus(_ s: String, error: Bool) {
        statusLabel.stringValue = s
        statusLabel.textColor = error ? UI.Status.danger : DBChrome.secondary
        statusLabel.toolTip = s
    }

    // MARK: History

    @objc private func showHistory(_ sender: Any?) {
        let menu = NSMenu()
        menu.delegate = self
        if let id = connectionID {
            let hist = service.store.history(for: id)
            if hist.isEmpty { menu.addItem(withTitle: "No history", action: nil, keyEquivalent: "").isEnabled = false }
            for h in hist.prefix(50) {
                let oneLine = h.sql.split(whereSeparator: \.isNewline).joined(separator: " ")
                let item = NSMenuItem(title: String(oneLine.prefix(90)), action: #selector(pickHistory(_:)), keyEquivalent: "")
                item.target = self; item.representedObject = h.sql
                if h.failed { item.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "failed") }
                item.toolTip = h.sql
                menu.addItem(item)
            }
            if !hist.isEmpty {
                menu.addItem(.separator())
                let clear = NSMenuItem(title: "Clear History", action: #selector(clearHistory), keyEquivalent: "")
                clear.target = self; menu.addItem(clear)
            }
        }
        if let v = sender as? NSView { menu.popUp(positioning: nil, at: NSPoint(x: 0, y: v.bounds.height), in: v) }
    }

    @objc private func pickHistory(_ item: NSMenuItem) {
        guard let sql = item.representedObject as? String else { return }
        insertText(sql)
        focusEditor()
    }

    @objc private func clearHistory() { if let id = connectionID { service.store.clearHistory(for: id) } }

    // MARK: Completion

    private func wireCompletion() {
        editor.completionSource = { [weak self] text, cursor, explicit, done in
            guard let self, let id = self.connectionID else { done([]); return }
            let schema = self.service.schema(for: id)
            let db = self.effectiveDatabase
            let live = self.service.liveConnection(id)
            Task { @MainActor in
                if let live {
                    await schema.prefetch(live, database: db)
                    if let db {
                        let refs = SQLCompleter.referencedTables(text: text, cursor: cursor, tables: schema.tables(in: db))
                        await schema.prefetch(live, database: db, referencing: Array(Set(refs.values)))
                    }
                }
                done(SQLCompleter.completions(text: text, cursor: cursor, schema: schema, database: db).items)
            }
        }
    }
}
