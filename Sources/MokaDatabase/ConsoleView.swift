import AppKit
import MokaCore
import MokaAgents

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
        return replaceFormatted(in: tv, range: range)
    }

    /// Replaces `range` with its formatted SQL as one undoable edit, cursor at the range start.
    /// The formatter terminates with `;`; that is kept only when the original had one.
    /// False (text untouched) when the formatter returns nil.
    @MainActor static func replaceFormatted(in tv: NSTextView, range: NSRange) -> Bool {
        let original = (tv.string as NSString).substring(with: range)
        guard var out = SQLFormatter.format(original) else { return false }
        if !original.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(";") {
            out = out.trimmingCharacters(in: .whitespacesAndNewlines)
            if out.hasSuffix(";") { out.removeLast() }
            // A `-- comment` before the `;` leaves a newline behind: trim again so formatting is idempotent.
            out = out.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard out != original, tv.shouldChangeText(in: range, replacementString: out) else { return true }
        tv.textStorage?.replaceCharacters(in: range, with: out)
        tv.didChangeText()
        tv.undoManager?.setActionName("Format SQL")
        tv.setSelectedRange(NSRange(location: range.location, length: 0))
        return true
    }
}

/// One SQL console: editor + run controls + results grid + status line.
@MainActor
final class ConsoleView: NSView, DatabaseTabContent {
    let service: DatabaseService
    private(set) var connectionID: UUID?
    private(set) var database: String?
    private var settings: AppSettings
    /// This console's own session: its schema, its transaction and its running query are nobody else's.
    private let session: ConsoleSession

    private let editor: SQLEditorHost
    private lazy var results = ResultsPane(makeGrid: { [unowned self] in self.makeGrid() })
    let outputLog = OutputLog()
    private let connPopup = FlatMenuButton(tip: "Connection")
    private let dbPopup = FlatMenuButton(tip: "Database")
    private lazy var runButton = FolioIconButton(symbol: "play.fill", tip: "Run statement (⌘↩)", target: self, action: #selector(runStatement))
    private lazy var runAllButton = FolioIconButton(symbol: "forward.fill", tip: "Run script (⌥⌘↩)", target: self, action: #selector(runScript))
    private lazy var cancelButton = FolioIconButton(symbol: "stop.fill", tip: "Cancel", target: self, action: #selector(cancel))
    private let commitPopup = FlatMenuButton(tip: "Commit Mode")
    private lazy var commitButton = FolioIconButton(symbol: "checkmark", tip: "Commit", target: self, action: #selector(commitTapped))
    private lazy var rollbackButton = FolioIconButton(symbol: "arrow.uturn.backward", tip: "Roll Back", target: self, action: #selector(rollbackTapped))
    private let headerBox = ThemedView()
    private let header = FlowRow(spacing: 4)
    var headerForTesting: FlowRow { header }
    private lazy var explainButton = FolioIconButton(symbol: "list.bullet.indent", tip: "Explain Plan", target: self, action: #selector(explainTapped))
    private lazy var historyButton = FolioIconButton(symbol: "clock.arrow.circlepath", tip: "History", target: self, action: #selector(showHistory))
    private let limitBox = FlatTextBox(placeholder: "500")
    private var limitField: NSTextField { limitBox.field }
    private let statusLabel = NSTextField(labelWithString: "")
    private let transactionLabel = NSTextField(labelWithString: "Open transaction")
    private let split = PaneSplitView(sideBySide: false, position: .fraction(0.4))
    private var runTask: Task<Void, Never>?
    private var analysis: Task<Void, Never>?
    private var running = false { didSet { if !running { cancelling = false; runningWrite = false }; updateRunButtons(); updateTransaction() } }
    /// The running script changes data.
    private var runningWrite = false
    /// A cancel was sent for the running query.
    private var cancelling = false
    var onSelectionChange: (() -> Void)?
    var handlesKeyboardShortcuts: (() -> Bool)?
    /// Shows the rows of a table that meet a condition (a followed key).
    var onOpenTable: ((TableSource, String) -> Void)?
    var sqlText: String { editor.sqlText }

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
    /// Persistent console file (DataGrip-style). nil while a generated query (e.g. a DDL) is as it was opened.
    private(set) var consoleFile: ConsoleFile?
    /// Called after the console is written to disk (the Consoles list refreshes its edit times).
    var onSaved: (() -> Void)?
    /// Gives a console without a file one, at the user's first edit: what the user types is always kept.
    var makeFile: ((ConsoleView) -> ConsoleFile?)?
    private var fileStore: ConsoleFileStore?
    private var saveTask: Task<Void, Never>?

    var tabSymbol: String { "terminal" }
    var title: String {
        if let f = consoleFile { return database.map { "\(f.name) · \($0)" } ?? f.name }
        let name = connectionID.flatMap { service.store.connection(id: $0)?.name } ?? "Console"
        return database.map { "\(name) · \($0)" } ?? name
    }

    /// Binds this console to a file: its text is auto-saved (debounced) together with the selected schema.
    func attach(file: ConsoleFile, store: ConsoleFileStore) {
        consoleFile = file
        fileStore = store
        onTitleChange?(title)
    }

    func renamed(to file: ConsoleFile) { consoleFile = file; onTitleChange?(title) }
    /// The file is being deleted: stop auto-saving into it.
    func detachWithoutSaving() { saveTask?.cancel(); consoleFile = nil; fileStore = nil; makeFile = nil }

    /// True when the text or schema changed since the file was loaded or last written: only then does `saveNow` write, so a
    /// host that closes with an untouched buffer never overwrites edits made to the same console in another host.
    private var dirty = false

    @objc private func sqlChanged() {
        if consoleFile == nil, let file = makeFile?(self) { attach(file: file, store: service.store.consoleFiles) }
        dirty = true
        scheduleSave()
    }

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
        guard dirty, let f = consoleFile, let store = fileStore else { return }
        dirty = false
        store.save(f, sql: editor.sqlText, database: database)
        NotificationCenter.default.post(name: Self.saved, object: self)
        onSaved?()
    }

    private static let saved = Notification.Name("MokaDatabaseConsoleSaved")
    /// The same console is open in the tool and in the Database window: both show what was typed last, so neither
    /// writes an older text over it.
    @objc private func savedElsewhere(_ n: Notification) {
        guard let other = n.object as? ConsoleView, other !== self, let url = consoleFile?.url, other.consoleFile?.url == url,
              !dirty, other.sqlText != sqlText else { return }
        let selection = editor.sqlSelection
        editor.sqlText = other.sqlText
        let length = (other.sqlText as NSString).length
        editor.sqlTextView.setSelectedRange(NSRange(location: min(selection.location, length), length: 0))
        saveTask?.cancel()
        dirty = false
    }

    init(service: DatabaseService, settings: AppSettings, connectionID: UUID?, database: String?, initialSQL: String = "") {
        self.service = service
        self.settings = settings
        self.connectionID = connectionID
        self.database = database
        self.session = ConsoleSession(service: service)
        self.editor = ConsoleView.makeEditor(settings: settings)
        super.init(frame: .zero)
        setup()
        session.onNotice = { [weak self] in self?.logOutput(.info($0)) }
        editor.sqlText = initialSQL
        editor.marksStatement = true
        reloadConnections()
        wireCompletion()
        for name in [NSTextView.didChangeSelectionNotification, NSText.didChangeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(selectionChanged), name: name, object: editor.sqlTextView)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(savedElsewhere), name: Self.saved, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(sqlChanged), name: NSText.didChangeNotification, object: editor.sqlTextView)
    }
    required init?(coder: NSCoder) { fatalError() }

    private func updateRunButtons() {
        runButton.isEnabled = !running; runAllButton.isEnabled = !running; cancelButton.isEnabled = running
        explainButton.isEnabled = !running
        // Template Folio glyphs tinted from the theme: run in meadow, cancel in poppy while a query runs.
        runButton.tint = { $0.meadow }; runAllButton.tint = { $0.meadow }
        cancelButton.tint = running ? { $0.poppy } : nil
    }

    // MARK: Test hooks

    /// The run / cancel buttons that are showing (one run, one cancel; run owns ⌘↩).
    var visibleRunButtonsForTesting: [NSButton] { [runButton, cancelButton].filter { !$0.isHidden } }
    /// How many visible run buttons bind ⌘↩ (must be one).
    var keyEquivalentOwnersForTesting: Int { visibleRunButtonsForTesting.filter { $0.keyEquivalent == "\r" }.count }
    var sqlTextViewForTesting: NSTextView { editor.sqlTextView }
    var errorMarkForTesting: String? { editor.errorMark.map { (editor.sqlText as NSString).substring(with: $0) + "@\($0.location)" } }
    var statementMarkForTesting: String? { editor.statementMark.map { (editor.sqlText as NSString).substring(with: $0) } }
    var runScriptButtonForTesting: NSButton { runAllButton }
    func copyLoginForTesting() { copyVaultLogin() }
    var copyLoginVisibleForTesting: Bool { !copyLoginButton.isHidden }
    var statusTextForTesting: String { statusLabel.stringValue }
    var selectedResultsTabForTesting: String { results.showsOutput ? "Output" : "Results" }
    var resultTitlesForTesting: [String] { results.titlesForTesting }
    var gridForTesting: ResultsGridView { results.currentGrid }
    var outputTextsForTesting: [String] { outputLog.entries.map(\.text) }
    func waitForRunForTesting() async { await runTask?.value; await analysis?.value }
    func cancelForTesting() { cancel() }
    func showOutputForTesting() { results.selectOutput() }
    func clearOutputForTesting() { results.output.clearButtonForTesting.performClick(nil) }
    func clickOutputEntryForTesting(_ i: Int) { results.output.clickEntryForTesting(i) }
    var selectedDatabaseForTesting: String? { dbPopup.selectedObject as? String }
    var transactionButtonsShownForTesting: Bool { !commitButton.isHidden && !rollbackButton.isHidden }
    var commitModeShownForTesting: Bool { !commitPopup.isHidden }
    var splitForTesting: PaneSplitView { split }

    // MARK: Output

    /// Appends to the output log and refreshes the Output tab. Main actor only.
    private func logOutput(_ e: RunEvent) {
        outputLog.append(e)
        results.output.reload(outputLog)
    }

    /// Selects the statement in the editor when its text is still there.
    private func selectStatementInEditor(_ sql: String) {
        let tv = editor.sqlTextView
        let r = (tv.string as NSString).range(of: sql)
        guard r.location != NSNotFound else { return }
        tv.setSelectedRange(r)
        tv.scrollRangeToVisible(r)
        focusEditor()
    }

    /// Formats the selection, or else the statement under the cursor, as one undoable edit.
    func formatSQL() {
        let tv = editor.sqlTextView
        let sel = tv.selectedRange
        let range: NSRange
        if sel.length > 0 { range = sel }
        else if let r = SQLText.statementRange(at: sel.location, in: tv.string) { range = r }
        else { NSSound.beep(); return }
        if !SQLReformat.replaceFormatted(in: tv, range: range) { NSSound.beep() }
    }
    func performReformat() { formatSQL() }
    /// ⌥⌘L (Code ▸ Reformat Code): in the responder chain of every host, so it works in the standalone Database window too.
    @objc func reformatCode(_ sender: Any?) { formatSQL() }

    /// True when the window's first responder is this console or something inside it (a grid cell editor counts).
    private var focusIsInside: Bool {
        guard var r = window?.firstResponder else { return false }
        if let tv = r as? NSTextView, tv.isFieldEditor, let d = tv.delegate as? NSResponder { r = d }
        guard let v = r as? NSView else { return false }
        return v === self || v.isDescendant(of: self)
    }
    var focusIsInsideForTesting: Bool { focusIsInside }

    // MARK: Layout

    private lazy var copyLoginButton = RoastButton.folio("Copy `vault login`", .secondary, compact: true, target: self, action: #selector(copyVaultLogin))

    private func setup() {
        runAllButton.keyEquivalent = "\r"; runAllButton.keyEquivalentModifierMask = [.command, .option]
        runButton.keyEquivalent = "\r"; runButton.keyEquivalentModifierMask = [.command]
        updateRunButtons()
        connPopup.onSelect = { [weak self] _ in self?.connectionChanged() }
        dbPopup.onSelect = { [weak self] _ in self?.databaseChanged() }
        commitPopup.setItems(CommitMode.allCases.map { ($0.title, $0) })
        commitPopup.onSelect = { [weak self] i in self?.commitModePicked(CommitMode.allCases[i]) }
        limitField.alignment = .right
        limitField.stringValue = "500"
        limitBox.widthAnchor.constraint(equalToConstant: 64).isActive = true
        limitBox.toolTip = "Most rows a query loads"
        let limitLabel = NSTextField(labelWithString: "Limit")
        limitLabel.font = UI.Font.ui(13)
        limitLabel.textColor = DBChrome.secondary

        let limit = NSStackView(views: [limitLabel, limitBox])
        limit.spacing = 6
        // What does not fit goes on to a second line, so a narrow console still has every button.
        header.setViews([connPopup, dbPopup, runButton, runAllButton, cancelButton, explainButton, commitPopup, commitButton, rollbackButton,
                         historyButton, limit])
        headerBox.bottomBorder = true
        headerBox.translatesAutoresizingMaskIntoConstraints = false
        headerBox.addSubview(header)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: headerBox.topAnchor, constant: 5),
            header.bottomAnchor.constraint(equalTo: headerBox.bottomAnchor, constant: -5),
            header.leadingAnchor.constraint(equalTo: headerBox.leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(equalTo: headerBox.trailingAnchor, constant: -12),
        ])

        let statusBox = ThemedView()
        statusBox.topBorder = true
        statusBox.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.font = UI.Font.ui(12)
        statusLabel.textColor = DBChrome.secondary
        statusLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        transactionLabel.font = UI.Font.ui(12)
        transactionLabel.textColor = DBChrome.gold
        transactionLabel.toolTip = "Changes in this console are not committed yet"
        copyLoginButton.isHidden = true
        let status = NSStackView(views: [statusLabel, copyLoginButton, transactionLabel])
        status.orientation = .horizontal
        status.spacing = 8
        status.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        status.setClippingResistancePriority(.defaultLow, for: .horizontal)
        status.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        statusBox.addSubview(status)
        NSLayoutConstraint.activate([
            status.leadingAnchor.constraint(equalTo: statusBox.leadingAnchor), status.trailingAnchor.constraint(equalTo: statusBox.trailingAnchor),
            status.centerYAnchor.constraint(equalTo: statusBox.centerYAnchor),
            statusBox.heightAnchor.constraint(equalToConstant: UI.Control.small),
        ])

        results.onShow = { [weak self] in self?.connectResults() }
        results.output.onSelectStatement = { [weak self] sql in self?.selectStatementInEditor(sql) }
        results.output.onClear = { [weak self] in
            guard let self else { return }
            self.outputLog.clear(); self.results.output.reload(self.outputLog)
        }
        split.translatesAutoresizingMaskIntoConstraints = false
        split.minimums = (80, 80 + UI.Control.header)
        split.position = .fraction(DatabaseLayout.editorShare)
        split.onUserMove = { if case .fraction(let f) = $0 { DatabaseLayout.editorShare = f } }
        split.setPanes(editor, results)
        addSubview(headerBox); addSubview(split); addSubview(statusBox)
        NSLayoutConstraint.activate([
            headerBox.topAnchor.constraint(equalTo: topAnchor), headerBox.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerBox.trailingAnchor.constraint(equalTo: trailingAnchor),
            split.topAnchor.constraint(equalTo: headerBox.bottomAnchor), split.leadingAnchor.constraint(equalTo: leadingAnchor),
            split.trailingAnchor.constraint(equalTo: trailingAnchor), split.bottomAnchor.constraint(equalTo: statusBox.topAnchor),
            statusBox.leadingAnchor.constraint(equalTo: leadingAnchor), statusBox.trailingAnchor.constraint(equalTo: trailingAnchor),
            statusBox.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        updateTransaction()
        setStatus("Ready. ⌘↩ runs the statement under the cursor, ⌥⌘↩ runs the whole script.", error: false)
    }

    private func makeGrid() -> ResultsGridView {
        let grid = ResultsGridView()
        grid.applySettings(settings)
        grid.submitHandler = { [weak self] statements in
            guard let self else { throw DatabaseError.notConnected }
            return try await self.submit(statements)
        }
        grid.onSubmitted = { [weak self, weak grid] report in if let grid { self?.submitted(report, in: grid) } }
        return grid
    }

    func applySettings(_ s: AppSettings) {
        settings = s
        editor.applySettings(s)
        results.grids.forEach { $0.applySettings(s) }
    }

    func focusEditor() { editor.focusEditor() }

    // MARK: Editor factory

    static func makeEditor(settings: AppSettings) -> SQLEditorHost {
        CodeSQLEditor(settings: settings)
    }

    // MARK: Connections

    private var config: ConnectionConfig? { connectionID.flatMap { service.store.connection(id: $0) } }

    func reloadConnections() {
        let conns = service.store.connections
        var items: [(title: String, object: Any?)] = conns.map { ($0.name, $0.id) }
        // A console whose connection was deleted is not moved to another server: the user says which one it is for now.
        if let id = connectionID, !conns.contains(where: { $0.id == id }) { connectionID = nil; lostConnection = true }
        if connectionID == nil, !lostConnection { connectionID = conns.first?.id }
        if connectionID == nil { items.insert((conns.isEmpty ? "No connections" : "No connection", nil), at: 0) }
        connPopup.setItems(items)
        connPopup.select(items.firstIndex { ($0.object as? UUID) == connectionID } ?? 0)
        reloadDatabases()
        updateTransaction()
    }

    private var lostConnection = false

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
        let def = config?.database ?? ""
        var items: [(title: String, object: Any?)] = [(def.isEmpty ? "(no database)" : def, def.isEmpty ? nil : def)]
        guard let id = connectionID else { dbPopup.setItems(items); dbPopup.select(0); return }
        let cached = service.schema(for: id).databases
        for d in cached where d != def { items.append((d, d)) }
        // A saved console remembers its schema even before the server's list is loaded.
        if let db = database, !items.contains(where: { ($0.object as? String) == db }) { items.append((db, db)) }
        dbPopup.setItems(items)
        if let db = database, let i = items.firstIndex(where: { ($0.object as? String) == db }) { dbPopup.select(i) } else { dbPopup.select(0) }
        if cached.isEmpty, service.liveConnection(id) != nil { refreshSchema() }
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
        database ?? config?.database.flatMap { $0.isEmpty ? nil : $0 }
    }

    private func connectionChanged() {
        guard let id = connPopup.selectedObject as? UUID, id != connectionID else { return }
        Task { [weak self] in
            guard let self else { return }
            guard await self.confirmLeavingTransaction() else { self.reloadConnections(); return }
            await self.session.close()
            self.connectionID = id
            self.database = nil
            self.reloadDatabases()
            self.updateTransaction()
            self.onTitleChange?(self.title)
            // Connect eagerly so databases / completion become available.
            do {
                _ = try await self.service.connection(for: id)
                self.refreshSchema()
            } catch {
                self.setStatus(error.localizedDescription, error: true)
                self.logOutput(.failed(index: 0, message: error.localizedDescription))
            }
        }
    }

    private func databaseChanged() {
        setDatabase(dbPopup.selectedObject as? String)
        if let d = database { logOutput(.info("Database changed to \(d)")) }
        // A server has no way to leave a schema, so "(no database)" starts a new session.
        if effectiveDatabase == nil, !session.inTransaction, !running { Task { await session.close() } }
        refreshSchema()
        saveNow()
    }

    private func setDatabase(_ name: String?) {
        guard name != database else { return }
        database = name
        dirty = true
        scheduleSave()
        onTitleChange?(title)
    }

    /// `USE x` in a script moves the console to that schema, as if it had been picked in the header.
    private func followUse(_ name: String) {
        setDatabase(name)
        reloadDatabases()
        refreshSchema()
    }

    // MARK: Transactions

    var hasOpenTransaction: Bool { session.inTransaction }

    private func updateTransaction() {
        let possible = ConsoleSession.hasTransactions(config), open = session.inTransaction
        commitPopup.isHidden = !possible
        commitPopup.select(CommitMode.allCases.firstIndex(of: session.mode) ?? 0)
        let shown = possible && (open || session.mode == .manual)
        commitButton.isHidden = !shown
        rollbackButton.isHidden = !shown
        commitButton.isEnabled = open && !running
        rollbackButton.isEnabled = open && !running
        header.refresh()
        commitButton.tint = open ? { $0.meadow } : nil
        transactionLabel.isHidden = !open
    }

    private func commitModePicked(_ mode: CommitMode) {
        guard mode != session.mode else { return }
        Task { [weak self] in
            guard let self else { return }
            // Going back to auto commits on the server, so the user decides what happens to open work first.
            if mode == .auto, !(await self.confirmLeavingTransaction()) { self.updateTransaction(); return }
            self.setCommitMode(mode)
        }
    }

    /// The server is told with the next statement.
    func setCommitMode(_ mode: CommitMode) {
        session.setMode(mode)
        updateTransaction()
    }

    @objc private func commitTapped() { Task { await endTransaction(commit: true) } }
    @objc private func rollbackTapped() { Task { await endTransaction(commit: false) } }

    func endTransaction(commit: Bool) async {
        guard !running else { return }
        running = true
        defer { running = false }
        do {
            try await session.endTransaction(commit: commit)
            setStatus(commit ? "Committed." : "Rolled back.", error: false)
            logOutput(.info(commit ? "Committed." : "Rolled back."))
        } catch {
            setStatus(error.localizedDescription, error: true)
            logOutput(.failed(index: 0, message: error.localizedDescription))
        }
    }

    /// Asks what to do with uncommitted work before the session goes away; false when the user wants to stay.
    private func confirmLeavingTransaction() async -> Bool {
        guard session.hasUncommittedWork else { return true }
        switch await DatabasePrompts.ask(Self.transactionQuestion(title), in: window) {
        case .confirm: await endTransaction(commit: true); return !session.hasUncommittedWork
        case .alternate: await endTransaction(commit: false); return true
        case .cancel: return false
        }
    }
    private static func transactionQuestion(_ title: String) -> DatabasePrompts.Question {
        .init(title: "Commit the open transaction?", message: "“\(title)” has changes that are not committed yet.", confirm: "Commit", alternate: "Roll Back")
    }

    // MARK: Closing

    var losesWorkOnDisconnect: Bool { session.hasUncommittedWork }

    func unfinishedWork() -> [String] {
        results.grids.forEach { $0.commitActiveEdit() }
        let edits = results.grids.reduce(0) { $0 + $1.pendingChangeCount }
        var out: [String] = []
        if edits > 0 { out.append("\(edits) table change\(edits == 1 ? "" : "s") not submitted") }
        if runningWrite { out.append("a statement still running") }
        if session.hasUncommittedWork { out.append("an open transaction") }
        return out
    }

    /// Asks about pending edits and an open transaction; false when the console should stay open.
    func confirmClose() async -> Bool {
        results.grids.forEach { $0.commitActiveEdit() }
        if results.grids.contains(where: \.hasPendingChanges) {
            let q = DatabasePrompts.Question(title: "Discard the table changes?",
                message: "“\(title)” has table changes that were not submitted. Closing it discards them.", confirm: "Discard Changes")
            guard await DatabasePrompts.ask(q, in: window) == .confirm else { return false }
        }
        if runningWrite {
            let q = DatabasePrompts.Question(title: "Stop the running statement?",
                message: "“\(title)” is still changing data. Closing it stops the statement.", confirm: "Stop and Close")
            guard await DatabasePrompts.ask(q, in: window) == .confirm else { return false }
            if running { await session.connection?.cancelCurrentQuery(); await runTask?.value }
        }
        return await confirmLeavingTransaction()
    }

    private var schemaAsked = false
    /// Opens the metadata session the first time the console is looked at, so its schemas and completion are ready.
    func shown() {
        guard !schemaAsked, let id = connectionID else { return }
        schemaAsked = true
        Task { [weak self] in
            // Vault: the console's own session fetches the credentials first, and this one then uses the same ones.
            if self?.config?.auth == .vault { await self?.runTask?.value }
            guard let self, self.connectionID == id, (try? await self.service.connection(for: id)) != nil else { return }
            self.refreshSchema()
        }
    }
    func focusContent() { focusEditor() }

    /// Stops what is running and closes the server session. The view is not used afterwards.
    func endSession() async {
        saveNow()
        if running, let conn = session.connection { await conn.cancelCurrentQuery() }
        runTask?.cancel()
        analysis?.cancel()
        await session.close()
    }

    // MARK: Running

    private var rowLimit: Int {
        let v = Int(limitField.stringValue.trimmingCharacters(in: .whitespaces)) ?? 500
        return max(1, min(v, 1_000_000))
    }

    @objc private func runStatement() { run(script: false) }
    @objc private func runScript() { run(script: true) }

    /// Stops the running query. Pressed again while the server does not react, it drops the connection.
    @objc private func cancel() {
        logOutput(.info("Cancelled."))
        guard running else { return }
        guard let conn = session.connection else {
            // Still connecting: nothing has run, so there is nothing to wait for.
            runTask?.cancel()
            runID += 1
            running = false
            setStatus("Cancelled.", error: false)
            return
        }
        setStatus("Cancelling…", error: false)
        if cancelling { Task { await session.abandon() }; return }
        cancelling = true
        Task { [weak self] in
            await conn.cancelCurrentQuery()
            if let failure = (conn as? MySQLDriver)?.takeCancelFailure() {
                self?.setStatus(failure + " Press Cancel again to drop the connection.", error: true)
                self?.logOutput(.failed(index: 0, message: failure))
            }
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard handlesKeyboardShortcuts?() ?? true else { return false }
        let grid = results.currentGrid
        // ⌘↩ submits pending grid edits while the grid has focus (instead of running the statement).
        if event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command, event.keyCode == 36 || event.keyCode == 76,
           grid.containsFirstResponder, grid.hasPendingChanges || grid.isEditingCell {
            grid.submit()
            return true
        }
        // Run / format shortcuts belong to the console only while focus is inside it (not the project's code editor).
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if isReturn, !focusIsInside, mods == .command || mods == [.command, .shift] || mods == [.command, .option] { return false }
        if mods == [.command, .shift], isReturn {
            formatSQL()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private func submit(_ statements: [EditStatement]) async throws -> SubmitReport {
        guard let id = connectionID else { throw DatabaseError.notConnected }
        guard !running else { throw DatabaseError.message("A statement is still running in this console. Submit again when it has finished.") }
        running = true
        defer { running = false }
        return try await session.submit(statements, on: id)
    }

    private func submitted(_ report: SubmitReport, in grid: ResultsGridView) {
        guard let page = results.pages.first(where: { $0.grid === grid }), !page.sql.isEmpty else { return }
        var notice = "Submitted \(report.statements) change\(report.statements == 1 ? "" : "s") (\(report.affected) row\(report.affected == 1 ? "" : "s") affected)"
        notice += session.inTransaction ? "; not committed yet." : "."
        if !report.warnings.isEmpty { notice = "⚠ " + notice + " Warning: " + report.warnings.joined(separator: "; ") }
        reload(grid, notice: notice)
    }

    /// Loads the rows of one result again.
    private func reload(_ grid: ResultsGridView, notice: String? = nil) {
        guard let page = results.pages.first(where: { $0.grid === grid }), !page.sql.isEmpty else { return }
        perform(Run(sql: page.sql, statements: [page.sql], target: grid, database: page.database, limit: page.limit, notice: notice))
    }

    /// Loads a result again with room for more rows. The query runs again, so the rows are as they are now.
    private func loadMore(_ grid: ResultsGridView) {
        guard !running, let page = results.pages.first(where: { $0.grid === grid }), !page.sql.isEmpty else { return }
        let limit = page.limit + max(rowLimit, page.limit)
        perform(Run(sql: page.sql, statements: [page.sql], target: grid, database: page.database, limit: limit))
    }

    /// Runs the query of a result again without a limit and writes every row to a file.
    private func exportAll(_ grid: ResultsGridView, _ format: ResultFormat) {
        guard !running, let id = connectionID, let page = results.pages.first(where: { $0.grid === grid }) else { return NSSound.beep() }
        let table = grid.tableNameHint
        runTask = Task { [weak self] in
            guard let self, let url = await GridLinks.exportFile(format, name: table == "table_name" ? "results" : table, in: self.window), !self.running else { return }
            self.running = true
            defer { self.running = false }
            do {
                let n = try await GridLinks.export(page.sql, format: format, table: table, to: url, session: self.session, database: page.database, on: id) { [weak self] in
                    self?.setStatus($0, error: false)
                }
                let done = "Exported \(n) row\(n == 1 ? "" : "s") to \(url.lastPathComponent)"
                self.setStatus(done, error: false)
                self.logOutput(.info(done))
            } catch {
                let f = error as? SessionFailure
                self.setStatus(f?.message ?? error.localizedDescription, error: f?.cancelled != true)
                self.logOutput(.failed(index: 0, message: f?.message ?? error.localizedDescription))
            }
        }
    }

    /// Gives the grids of a new run what depends on their query.
    private func connectResults() {
        for page in results.pages {
            GridLinks.disconnect(page.grid)
            // Only what reads may run a second time without being asked.
            let again = SQLText.isReadOnly(page.sql) && ["select", "with", "table", "values"].contains(SQLText.firstKeyword(page.sql) ?? "")
            page.grid.onLoadMore = again ? { [weak self, weak grid = page.grid] in if let grid { self?.loadMore(grid) } } : nil
            page.grid.onExportAll = again ? { [weak self, weak grid = page.grid] format in if let grid { self?.exportAll(grid, format) } } : nil
        }
    }

    func run(script: Bool) {
        guard !running else { return }
        guard let cfg = config else {
            setStatus("Select a connection first.", error: true)
            logOutput(.failed(index: 0, message: "Select a connection first.")); return
        }
        let text = editor.sqlText as NSString
        let sel = editor.sqlSelection
        let range = script ? NSRange(location: 0, length: text.length)
            : sel.length > 0 ? sel : SQLText.statementRange(at: sel.location, in: text as String) ?? NSRange(location: 0, length: 0)
        let sql = text.substring(with: range)
        let statements = SQLText.split(sql)
        let places = Self.places(in: sql, at: range.location)
        guard !statements.isEmpty else { setStatus("Nothing to run.", error: true); logOutput(.failed(index: 0, message: "Nothing to run.")); return }
        if cfg.readOnly, let bad = statements.first(where: { !SQLText.isReadOnly($0) }) {
            let refusal = "Connection \"\(cfg.name)\" is read-only; refusing \(SQLText.firstKeyword(bad)?.uppercased() ?? "statement")."
            setStatus(refusal, error: true)
            logOutput(.failed(index: 0, message: refusal))
            results.selectOutput()
            return
        }
        fillParameters(of: statements) { [weak self] values in
            guard let self else { return }
            guard let values else { self.setStatus("Cancelled.", error: false); return }
            let marks = self.config?.kind == .mysql
            // Without parameters the text runs as it was typed.
            let filled = values.isEmpty ? statements : statements.map { QueryParameters.fill($0, with: values, questionMarks: marks) }
            self.perform(Run(sql: values.isEmpty ? sql : Self.script(filled), statements: filled, typed: sql, places: places,
                             database: self.effectiveDatabase, limit: self.rowLimit))
        }
    }

    /// A statement as typed, and where, to show in the editor what the server says about it.
    private struct Place { var range: NSRange; var text: String }
    private static func places(in sql: String, at start: Int) -> [Place] {
        SQLText.segments(sql).filter(\.hasContent).map {
            Place(range: NSRange(location: start + $0.range.location, length: $0.range.length), text: (sql as NSString).substring(with: $0.range))
        }
    }

    /// Underlines what the server complains about; in a script, at least the statement that failed.
    private func markFailure(_ message: String, statement i: Int, of run: Run) {
        guard run.places.indices.contains(i) else { return }
        let place = run.places[i], text = editor.sqlText as NSString
        // Edited while it ran: the place is no longer known.
        guard NSMaxRange(place.range) <= text.length, text.substring(with: place.range) == place.text else { return }
        let first = NSRange(location: 0, length: min(place.range.length, (SQLText.firstKeyword(place.text) ?? " ").utf16.count))
        guard let at = SQLErrorPlace.range(of: message, in: place.text) ?? (run.places.count > 1 ? first : nil) else { return }
        editor.markError((NSRange(location: place.range.location + at.location, length: at.length), message))
    }

    /// Statements as one script again. A routine's body comes with `;` of its own.
    private static func script(_ statements: [String]) -> String {
        statements.contains { SQLText.split($0).count > 1 } ? "DELIMITER $$\n" + statements.joined(separator: "$$\n") + "$$" : statements.joined(separator: ";\n")
    }

    /// The last value of each parameter in this console.
    private var parameterValues: [String: String] = [:]

    /// Asks for the values of `:name` and `?` in the statements; `[:]` when there are none, nil when the user gives up.
    private func fillParameters(of statements: [String], then run: @escaping ([String: String]?) -> Void) {
        let names = QueryParameters.names(in: statements, questionMarks: config?.kind == .mysql)
        guard !names.isEmpty else { return run([:]) }
        DatabasePrompts.values(title: "Query Parameters", message: "Numbers, NULL and quoted text are used as they are. Other text is quoted for you.",
                               names: names.map { ($0.allSatisfy(\.isNumber) ? "Parameter \($0)" : ":\($0)", parameterValues[$0] ?? "") }, confirm: "Run", in: window) { [weak self] values in
            guard let values else { return run(nil) }
            let named = Dictionary(zip(names, values), uniquingKeysWith: { a, _ in a })
            self?.parameterValues.merge(named) { _, new in new }
            run(named)
        }
    }

    @objc private func explainTapped() { explain() }

    /// Shows how the server would run the statement under the cursor. It does not run it.
    func explain() {
        guard !running, config != nil else { return }
        let text = editor.sqlText as NSString, sel = editor.sqlSelection
        let range = sel.length > 0 ? sel : SQLText.statementRange(at: sel.location, in: text as String) ?? NSRange(location: 0, length: 0)
        let sql = text.substring(with: range)
        let statements = SQLText.split(sql)
        let places = Self.places(in: sql, at: range.location)
        guard statements.count == 1, ExplainPlan.canExplain(statements[0]) else {
            setStatus("Put the cursor in one SELECT, INSERT, UPDATE or DELETE statement to explain it.", error: true)
            return
        }
        fillParameters(of: statements) { [weak self] values in
            guard let self, let values else { return }
            let plan = ExplainPlan.statement(for: QueryParameters.fill(statements[0], with: values, questionMarks: self.config?.kind == .mysql))
            self.perform(Run(sql: plan, statements: [plan], places: places, isPlan: true, database: self.effectiveDatabase, limit: 1000))
        }
    }

    private struct Run {
        var sql: String
        var statements: [String]
        /// What the user typed, for the history; nil for a run the user did not type.
        var typed: String?
        /// Where its statements are in the editor; empty for a run the user did not type.
        var places: [Place] = []
        /// The grid to load again; nil for a run whose results replace the shown ones.
        var target: ResultsGridView?
        var isPlan = false
        var database: String?
        var limit: Int
        /// Said before the usual status when the run ends.
        var notice: String?
    }
    /// The current run; a run that was given up on finds it changed.
    private var runID = 0

    private func perform(_ run: Run) {
        guard !running, let id = connectionID else { return }
        let limit = run.limit, db = run.database
        running = true
        runID += 1
        let token = runID
        setStatus("Running…", error: false)
        editor.markError(nil)
        runTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.runID == token { self.running = false } }
            if run.target == nil, !(await self.confirmRun(run.isPlan ? [] : run.statements, replacesRows: run.isPlan)) {
                self.setStatus("Cancelled.", error: false); self.logOutput(.info("Cancelled.")); return
            }
            let started = Date()
            let statements = run.statements
            self.runningWrite = statements.contains { !SQLText.isReadOnly($0) }
            // The driver reports from its own task: events hop to the main queue in order.
            let collected = Collected()
            let onEvent: @Sendable (RunEvent) -> Void = { [weak self] e in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.runID == token else { return }
                        self.logOutput(e)
                        if case .failed(let i, let message) = e { self.markFailure(message, statement: i, of: run) }
                        guard case .finished(let i, let r) = e, statements.indices.contains(i) else { return }
                        for part in r.earlier + [r] where !part.columns.isEmpty { collected.results.append((statements[i], part)) }
                        if SQLText.changesSchema(statements[i]) { collected.changedSchema = true }
                        if let target = ScriptRunner.useTarget(statements[i]) { self.followUse(target) }
                        self.session.finished(statements[i])
                    }
                }
            }
            do {
                let r = try await self.session.execute(run.sql, maxRows: limit, database: db, on: id, onEvent: onEvent).result
                await Self.flushMainQueue()
                guard self.runID == token else { return }
                if collected.results.isEmpty, !r.columns.isEmpty { collected.results = [(statements.last ?? run.sql, r)] }
                self.show(collected.results, of: run, on: id)
                self.showStatus(r, limit: limit, notice: run.notice)
                if let typed = run.typed { self.service.store.addHistory(QueryHistoryEntry(sql: typed, database: db, elapsed: r.elapsed), for: id) }
                if collected.changedSchema { self.service.schemaChanged(id) }
                self.refreshSchema()
            } catch {
                await Self.flushMainQueue()
                guard self.runID == token else { return }
                let f = error as? SessionFailure ?? SessionFailure(message: error.localizedDescription, reported: false)
                // What ran before the failure is still worth seeing.
                self.show(collected.results, of: run, on: id)
                if collected.changedSchema { self.service.schemaChanged(id) }
                self.setStatus((run.notice.map { $0 + " · " } ?? "") + f.message, error: !f.cancelled)
                if !f.reported { self.logOutput(f.cancelled ? .info(f.message) : .failed(index: 0, message: f.message)) }
                if !f.cancelled { self.results.selectOutput() }
                if let typed = run.typed {
                    self.service.store.addHistory(QueryHistoryEntry(sql: typed, database: db, elapsed: Date().timeIntervalSince(started), failed: true), for: id)
                }
            }
        }
    }

    /// The results of a run, filled on the main actor as the statements finish.
    @MainActor private final class Collected { var results: [(sql: String, result: QueryResult)] = []; var changedSchema = false }

    /// Shows the results of a run. One without rows (an UPDATE) leaves the results of the last query on screen.
    private func show(_ found: [(sql: String, result: QueryResult)], of run: Run, on id: UUID) {
        guard let last = found.last else { return }
        let target = run.target, database = run.database
        analysis?.cancel()
        if let target { target.show(last.result, keepPosition: true); results.setLimit(run.limit, of: target) }
        else if run.isPlan { results.show([.init(title: "Plan", sql: "", limit: run.limit, result: ExplainPlan.readable(last.result))]); return }
        else {
            // A script may change the schema on its way: each result remembers its own.
            var db = database, used: [String?] = []
            for s in run.statements { if let t = ScriptRunner.useTarget(s) { db = t }; used.append(db) }
            results.show(found.enumerated().map { i, r in
                .init(title: SQLText.tableName(in: r.sql) ?? "Result \(i + 1)", sql: r.sql,
                      database: run.statements.lastIndex(of: r.sql).map { used[$0] } ?? database, limit: run.limit, result: r.result)
            })
        }
        let pages = target.map { t in results.pages.filter { $0.grid === t } } ?? results.pages
        // Whether the rows can be edited takes two more queries: the rows are already on screen.
        analysis = Task { [weak self] in
            for page in pages where SQLText.firstKeyword(page.sql) == "select" {
                guard let self, let conn = self.service.liveConnection(id) ?? self.session.connection else { return }
                let columns = page.grid.result.columns
                let editing: GridEditability
                switch await EditableTable.analyze(sql: page.sql, resultColumns: columns, defaultDatabase: page.database, connection: conn, schema: self.service.schema(for: id)) {
                case .success(let t): editing = .editable(t)
                case .failure(let e): editing = .readOnly(e.reason)
                }
                guard !Task.isCancelled else { return }
                page.grid.setEditing(editing)
                guard case .success(let from) = SingleTableSelect.parse(page.sql), let db = from.database ?? page.database else { continue }
                await GridLinks.connect(page.grid, to: TableSource(connection: id, database: db, table: from.table), service: self.service, conn: conn) { [weak self] table, condition in
                    self?.onOpenTable?(table, condition)
                }
            }
        }
    }

    /// Questions before a run: what it would throw away on screen, and what it would destroy on the server.
    private func confirmRun(_ statements: [String], replacesRows: Bool) async -> Bool {
        results.grids.forEach { $0.commitActiveEdit() }
        let mayShowRows = replacesRows || statements.contains { SQLText.mayReturnRows($0) }
        if mayShowRows, results.grids.contains(where: \.hasPendingChanges) {
            let q = DatabasePrompts.Question(title: "Discard the table changes?",
                message: "The grid has changes that were not submitted. A new result replaces them.", confirm: "Discard Changes")
            guard await DatabasePrompts.ask(q, in: window) == .confirm else { return false }
        }
        let risky = statements.compactMap { s in SQLText.risk(of: s).map { (s, $0) } }
        guard !risky.isEmpty else { return true }
        let list = risky.map { "-- \($0.1)\n\($0.0.trimmingCharacters(in: .whitespacesAndNewlines));" }.joined(separator: "\n\n")
        let name = config?.name ?? "this connection"
        let q = DatabasePrompts.Question(
            title: risky.count == 1 ? "Run this statement?" : "Run these \(risky.count) statements?",
            message: "On “\(name)”. Their effect on the data may not be undone.", details: list, confirm: "Run Anyway")
        return await DatabasePrompts.ask(q, in: window) == .confirm
    }

    /// Suspends until every block already queued on the main queue has run (pending run events applied).
    private static func flushMainQueue() async {
        await withCheckedContinuation { cont in DispatchQueue.main.async { cont.resume() } }
    }

    private func showStatus(_ r: QueryResult, limit: Int, notice: String?) {
        let ms = Int((r.elapsed * 1000).rounded())
        var parts: [String] = notice.map { [$0] } ?? []
        if !r.columns.isEmpty {
            parts.append("\(r.rows.count) row\(r.rows.count == 1 ? "" : "s")")
            if r.truncated { parts.append("truncated (limit \(limit))") }
        } else if let a = r.affectedRows {
            parts.append("\(a) row\(a == 1 ? "" : "s") affected")
        } else { parts.append("OK") }
        parts.append("\(ms) ms")
        if let m = r.message, m != "OK" { parts.append(m) }
        setStatus(parts.joined(separator: " · "), error: false)
    }

    private func setStatus(_ s: String, error: Bool) {
        // The status line is one line; the Output tab holds the full text.
        statusLabel.stringValue = s.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
        statusLabel.textColor = error ? DBChrome.poppy : DBChrome.secondary
        statusLabel.toolTip = s
        copyLoginButton.isHidden = !(error && s.contains("`vault login`"))
    }

    /// Offered next to the "Run `vault login`" message: puts the command on the pasteboard.
    @objc private func copyVaultLogin() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("vault login", forType: .string)
    }

    // MARK: History

    @objc private func showHistory() {
        guard let id = connectionID, let window else { return }
        let sheet = HistorySheet(entries: service.store.history(for: id))
        sheet.onPick = { [weak self] entry in
            self?.insertText(entry.sql)
            self?.focusEditor()
        }
        sheet.onClear = { [weak self] in self?.service.store.clearHistory(for: id) }
        sheet.present(in: window)
    }

    // MARK: Completion

    private func wireCompletion() {
        editor.completionSource = { [weak self] text, cursor, explicit, done in
            guard let self, let id = self.connectionID else { done([]); return }
            guard !SQLCompleter.isInsideText(text, cursor) else { done([]); return }
            let schema = self.service.schema(for: id)
            let db = self.effectiveDatabase
            Task { @MainActor in
                // Names come through the metadata session; it is opened here once the console itself is connected.
                var live = self.service.liveConnection(id)
                if live == nil, self.service.isConnected(id) { live = try? await self.service.connection(for: id) }
                if let live {
                    await schema.prefetch(live, database: db)
                    // Tables of other schemas named in the statement, and the schema in front of the cursor.
                    var wanted: [String: [String]] = [:]
                    for r in SQLCompleter.references(text: text, cursor: cursor) { if let d = r.database ?? db { wanted[d, default: []].append(r.table) } }
                    if let q = SQLCompleter.qualifier(text: text, cursor: cursor), schema.databases.contains(q) { wanted[q, default: []] += [] }
                    for (d, tables) in wanted { await schema.prefetch(live, database: d, referencing: tables) }
                    if SQLCompleter.joins(text: text, cursor: cursor) {
                        for (d, tables) in wanted { await schema.prefetchLinks(live, database: d, of: tables) }
                    }
                }
                done(SQLCompleter.completions(text: text, cursor: cursor, schema: schema, database: db).items)
            }
        }
    }
}
