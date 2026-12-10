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
final class ConsoleView: NSView, NSMenuDelegate {
    let service: DatabaseService
    private(set) var connectionID: UUID?
    private(set) var database: String?
    private var settings: AppSettings

    private let editor: SQLEditorHost
    private let grid = ResultsGridView()
    let outputLog = OutputLog()
    private let outputView = OutputView()
    private let resultTabs = FlatTabBar(titles: ["Results", "Output"])
    private let resultsPane = ThemedView()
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
    var handlesKeyboardShortcuts: (() -> Bool)?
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

    /// True when the text or schema changed since the file was loaded or last written: only then does `saveNow` write, so a
    /// host that closes with an untouched buffer never overwrites edits made to the same console in another host.
    private var dirty = false

    @objc private func sqlChanged() { dirty = true; scheduleSave() }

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
    private let copyLoginButton = NSButton(title: "Copy `vault login`", target: nil, action: nil)
    func copyLoginForTesting() { copyVaultLogin() }
    var copyLoginVisibleForTesting: Bool { !copyLoginButton.isHidden }
    var statusTextForTesting: String { statusLabel.stringValue }
    var selectedResultsTabForTesting: String { resultTabs.selectedIndex == 0 ? "Results" : "Output" }
    var outputTextsForTesting: [String] { outputLog.entries.map(\.text) }
    func waitForRunForTesting() async { await runTask?.value }
    func cancelForTesting() { cancel() }
    func showOutputForTesting() { showOutputTab() }
    func clearOutputForTesting() { outputView.clearButtonForTesting.performClick(nil) }
    func clickOutputEntryForTesting(_ i: Int) { outputView.clickEntryForTesting(i) }

    // MARK: Output

    /// Appends to the output log and refreshes the Output tab. Main actor only.
    private func logOutput(_ e: RunEvent) {
        outputLog.append(e)
        outputView.reload(outputLog)
    }

    private func showOutputTab() { resultTabs.select(1, notify: true) }

    private func showResultsPane(_ index: Int) {
        grid.isHidden = index != 0
        outputView.isHidden = index != 1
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
        copyLoginButton.isBordered = false
        copyLoginButton.font = UI.Font.ui(UI.Font.caption)
        copyLoginButton.contentTintColor = UI.Status.danger
        copyLoginButton.target = self; copyLoginButton.action = #selector(copyVaultLogin)
        copyLoginButton.isHidden = true
        copyLoginButton.setContentHuggingPriority(.required, for: .horizontal)
        copyLoginButton.translatesAutoresizingMaskIntoConstraints = false
        statusBox.addSubview(copyLoginButton)
        statusLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        NSLayoutConstraint.activate([
            copyLoginButton.trailingAnchor.constraint(equalTo: statusBox.trailingAnchor, constant: -10),
            copyLoginButton.centerYAnchor.constraint(equalTo: statusBox.centerYAnchor),
            statusLabel.leadingAnchor.constraint(equalTo: statusBox.leadingAnchor, constant: 10),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: copyLoginButton.leadingAnchor, constant: -8),
            statusLabel.centerYAnchor.constraint(equalTo: statusBox.centerYAnchor),
            statusBox.heightAnchor.constraint(equalToConstant: UI.Control.small),
        ])

        split.isVertical = false
        split.dividerStyle = .thin
        split.translatesAutoresizingMaskIntoConstraints = false
        editor.translatesAutoresizingMaskIntoConstraints = false
        grid.translatesAutoresizingMaskIntoConstraints = false
        resultsPane.translatesAutoresizingMaskIntoConstraints = false
        resultTabs.translatesAutoresizingMaskIntoConstraints = false
        outputView.translatesAutoresizingMaskIntoConstraints = false
        outputView.isHidden = true
        resultsPane.addSubview(grid); resultsPane.addSubview(outputView); resultsPane.addSubview(resultTabs)
        NSLayoutConstraint.activate([
            resultTabs.topAnchor.constraint(equalTo: resultsPane.topAnchor), resultTabs.leadingAnchor.constraint(equalTo: resultsPane.leadingAnchor),
            resultTabs.trailingAnchor.constraint(equalTo: resultsPane.trailingAnchor),
            grid.topAnchor.constraint(equalTo: resultTabs.bottomAnchor), grid.bottomAnchor.constraint(equalTo: resultsPane.bottomAnchor),
            grid.leadingAnchor.constraint(equalTo: resultsPane.leadingAnchor), grid.trailingAnchor.constraint(equalTo: resultsPane.trailingAnchor),
            outputView.topAnchor.constraint(equalTo: resultTabs.bottomAnchor), outputView.bottomAnchor.constraint(equalTo: resultsPane.bottomAnchor),
            outputView.leadingAnchor.constraint(equalTo: resultsPane.leadingAnchor), outputView.trailingAnchor.constraint(equalTo: resultsPane.trailingAnchor),
        ])
        resultTabs.onSelect = { [weak self] i in self?.showResultsPane(i) }
        outputView.onSelectStatement = { [weak self] sql in self?.selectStatementInEditor(sql) }
        outputView.onClear = { [weak self] in
            guard let self else { return }
            self.outputLog.clear(); self.outputView.reload(self.outputLog)
        }
        split.addArrangedSubview(editor)
        split.addArrangedSubview(resultsPane)
        editor.heightAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true
        resultsPane.heightAnchor.constraint(greaterThanOrEqualToConstant: 80 + UI.Control.header).isActive = true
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
        let wasLive = service.isConnected(id)
        Task { [weak self] in
            do {
                _ = try await self?.service.connection(for: id)
                if !wasLive { self?.logConnected(id) }
                self?.refreshSchema()
            } catch {
                self?.setStatus(error.localizedDescription, error: true)
                self?.logOutput(.failed(index: 0, message: error.localizedDescription))
            }
        }
    }

    private func logConnected(_ id: UUID) {
        if let name = service.store.connection(id: id)?.name { logOutput(.info("Connected to \(name)")) }
    }

    private func databaseChanged() {
        database = dbPopup.selectedObject as? String
        dirty = true
        if let d = database { logOutput(.info("Database changed to \(d)")) }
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
        logOutput(.info("Cancelled."))
        Task { [weak self] in
            await conn.cancelCurrentQuery()
            if let failure = (conn as? MySQLDriver)?.takeCancelFailure() {
                self?.setStatus(failure, error: true)
                self?.logOutput(.failed(index: 0, message: failure))
            }
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard handlesKeyboardShortcuts?() ?? true else { return false }
        // ⌘↩ submits pending grid edits while the grid has focus (instead of running the statement).
        if event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command, event.keyCode == 36 || event.keyCode == 76,
           grid.containsFirstResponder, grid.hasPendingChanges {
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
            setStatus("Select a connection first.", error: true)
            logOutput(.failed(index: 0, message: "Select a connection first.")); return
        }
        let text = editor.sqlText as NSString
        let sel = editor.sqlSelection
        let sql: String
        if script { sql = text as String }
        else if sel.length > 0 { sql = text.substring(with: sel) }
        else { sql = SQLText.statement(at: sel.location, in: text as String) ?? "" }
        let statements = SQLText.split(sql)
        guard !statements.isEmpty else { setStatus("Nothing to run.", error: true); logOutput(.failed(index: 0, message: "Nothing to run.")); return }
        if cfg.readOnly, let bad = statements.first(where: { !SQLText.isReadOnly($0) }) {
            let refusal = "Connection \"\(cfg.name)\" is read-only; refusing \(SQLText.firstKeyword(bad)?.uppercased() ?? "statement")."
            setStatus(refusal, error: true)
            logOutput(.failed(index: 0, message: refusal))
            showOutputTab()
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
                if !(await self.confirmDiscardEdits()) { self.setStatus("Cancelled.", error: false); self.logOutput(.info("Cancelled.")); return }
            }
            if confirmWrites, let unsafe = statements.first(where: { SQLText.isUnsafeWrite($0) }) {
                let ok = await self.confirmUnsafe(unsafe)
                if !ok { self.setStatus("Cancelled.", error: false); self.logOutput(.info("Cancelled.")); return }
            }
            let started = Date()
            // The driver reports from its own task: events hop to the main queue in order, and a flag notes a reported failure.
            let sawFailure = FailureFlag()
            let anyFinished = FailureFlag()
            let onEvent: @Sendable (RunEvent) -> Void = { [weak self] e in
                if case .failed = e { sawFailure.set() }
                if case .finished = e { anyFinished.set() }
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.logOutput(e) } }
            }
            var used: DatabaseConnection?
            var retryThrew = false
            do {
                let wasLive = self.service.isConnected(id)
                let isVault = self.service.store.connection(id: id)?.auth == .vault
                var conn: DatabaseConnection
                do { conn = try await self.service.connection(for: id) }
                catch where isVault && DatabaseClient.isCredentialRejection(error) {
                    // The server refused freshly fetched Vault credentials: fetch again once more before giving up.
                    conn = try await self.service.connection(for: id)
                }
                used = conn
                if !wasLive { self.logConnected(id) }
                let r: QueryResult
                do {
                    r = try await conn.execute(sql, maxRows: limit, database: db, onEvent: onEvent)
                } catch where !anyFinished.isSet && DatabaseClient.isCredentialRejection(error) && self.service.store.connection(id: id)?.auth == .vault {
                    // Vault credentials expired while connected: fetch fresh ones and run once more, but only when no statement has run yet (never replay a script); a second rejection is shown as is.
                    let stale = conn
                    used = nil
                    do { conn = try await self.service.reconnect(id, replacing: stale) }
                    catch { retryThrew = true; throw error }
                    used = conn
                    r = try await conn.execute(sql, maxRows: limit, database: db, onEvent: onEvent)
                }
                await Self.flushMainQueue()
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
                if !r.columns.isEmpty { self.resultTabs.select(0, notify: true) }
                self.showStatus(r)
                if let n = self.pendingNotice { self.pendingNotice = nil; self.statusLabel.stringValue = n + " · " + self.statusLabel.stringValue; self.statusLabel.toolTip = self.statusLabel.stringValue }
                if confirmWrites { self.service.store.addHistory(QueryHistoryEntry(sql: sql, database: db, elapsed: r.elapsed), for: id) }
                self.refreshSchema()
            } catch {
                var msg = error.localizedDescription
                if let dead = used, DatabaseClient.isConnectionLost(error) {
                    // The socket is gone; never re-run the statement (the server may have run it). The next run connects fresh.
                    await self.service.markDead(id, ifCurrent: dead)
                    msg += " Run again to reconnect."
                }
                self.setStatus(msg, error: true)
                if !sawFailure.isSet || retryThrew { onEvent(.failed(index: 0, message: msg)) }
                await Self.flushMainQueue()
                self.showOutputTab()
                if confirmWrites { self.service.store.addHistory(QueryHistoryEntry(sql: sql, database: db, elapsed: Date().timeIntervalSince(started), failed: true), for: id) }
            }
        }
    }

    /// Suspends until every block already queued on the main queue has run (pending run events applied).
    private static func flushMainQueue() async {
        await withCheckedContinuation { cont in DispatchQueue.main.async { cont.resume() } }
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
        // The status line is one line; the Output tab holds the full text.
        statusLabel.stringValue = s.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
        statusLabel.textColor = error ? UI.Status.danger : DBChrome.secondary
        statusLabel.toolTip = s
        copyLoginButton.isHidden = !(error && s.contains("`vault login`"))
    }

    /// Offered next to the "Run `vault login`" message: puts the command on the pasteboard.
    @objc private func copyVaultLogin() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("vault login", forType: .string)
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

/// Set from the driver's task when a `.failed` event was reported.
private final class FailureFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
