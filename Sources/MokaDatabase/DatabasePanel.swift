import AppKit
import SwiftUI
import MokaCore
import MokaAgents

/// The "Database" tool window: connections tree on the left, SQL consoles on the right.
@MainActor
public final class DatabasePanel: NSView, ConnectionTreeDelegate {
    var onSelectionChange: (() -> Void)?
    var selectionAttachment: Attachment? { activeContent?.selectionAttachment }

    /// The tab the user works in: the one with the keyboard focus, or else the selected one of the last used pane.
    private var activeTabID: String? {
        if let responder = window?.firstResponder as? NSView,
           let tab = contents.first(where: { $0.value.superview != nil && responder.isDescendant(of: $0.value) }) { return tab.key }
        return panes.current
    }
    private var activeContent: DatabaseTabContent? { activeTabID.flatMap { contents[$0] } }
    private let store: ConnectionStore
    private let projectRoot: String?
    private var settings: AppSettings
    private let service: DatabaseService
    private let tree: ConnectionTreeView
    /// Which tabs each pane holds. The views below follow it.
    private(set) var panes = PaneTabs()
    /// The view of each open tab. A tab is in one pane only.
    private var contents: [String: DatabaseTabContent] = [:]
    private var areas: [Int: ConsolePane] = [:]
    private let paneTree = PaneTreeView()
    /// Tabs whose "unfinished work" question is on screen.
    private var closing: Set<String> = []
    private let split = PaneSplitView(sideBySide: true, position: .first(240))
    private var consoles: [ConsoleView] { panes.all.compactMap { contents[$0] as? ConsoleView } }
    private var consoleFiles: ConsoleFileStore!
    private var editorWindow: NSWindow?
    private var chooserWindow: NSWindow?
    private var observerToken: UUID?

    private lazy var plusButton = FolioIconButton(symbol: "plus", tip: "New", target: self, action: #selector(showAddMenu(_:)))
    private lazy var refreshButton = FolioIconButton(symbol: "arrow.clockwise", tip: "Refresh", target: self, action: #selector(refreshTree))
    private lazy var disconnectButton = FolioIconButton(symbol: "bolt.slash", tip: "Disconnect", target: self, action: #selector(disconnectSelected))
    private lazy var ddlButton = FolioIconButton(symbol: "doc.plaintext", tip: "Show DDL of the Selected Table", target: self, action: #selector(showDDLAction))
    private lazy var consoleButton = FolioIconButton(symbol: "terminal", tip: "New Query Console", target: self, action: #selector(newConsoleAction))
    private lazy var windowButton = FolioIconButton(symbol: "macwindow", tip: "Open in New Window", target: self, action: #selector(openInNewWindowAction))
    private lazy var collapseButton = FolioIconButton(symbol: "rectangle.compress.vertical", tip: "Collapse All", target: self, action: #selector(collapseAll))

    /// Shown as the "Open in New Window" toolbar button; hidden while nil.
    public var onOpenInNewWindow: (() -> Void)? { didSet { windowButton.isHidden = onOpenInNewWindow == nil } }
    /// Width of the connections tree beside the consoles, until the user chooses one.
    public var sidebarWidth: CGFloat = 240 { didSet { placeTree() } }
    private let treeSearch = ChromeSearchField()
    /// Connections / Consoles: a Folio tab strip (quiet text tabs, the active one in ink).
    private let viewSwitch = FolioTabStrip(titles: ["Connections", "Consoles"])
    private var consolesList: ConsolesListView!

    @objc private func treeSearchChanged() {
        if consolesList.isHidden { tree.filterText = treeSearch.stringValue } else { consolesList.filterText = treeSearch.stringValue }
    }
    var viewSwitchForTesting: FolioTabStrip { viewSwitch }

    /// Swaps the connections tree for the list of saved consoles (and back).
    func showConsolesList(_ show: Bool) {
        viewSwitch.select(show ? 1 : 0, notify: false)
        consolesList.isHidden = !show
        tree.isHidden = show
        treeSearch.placeholderString = show ? "Filter consoles by name or SQL" : "Filter schemas and tables"
        treeSearch.stringValue = show ? consolesList.filterText : tree.filterText
        if show { consolesList.reload() }
    }
    private func refreshConsolesList() { if !consolesList.isHidden { consolesList.reload() } }
    var openConsoleCountForTesting: Int { consoles.count }
    var consolesForTesting: [ConsoleView] { consoles }
    var treeForTesting: ConnectionTreeView { tree }
    var serviceForTesting: DatabaseService { service }
    var splitForTesting: PaneSplitView { split }
    var disconnectButtonForTesting: NSButton { disconnectButton }
    func areaForTesting(_ pane: Int) -> ConsolePane? { areas[pane] }
    func contentForTesting(_ tab: String) -> DatabaseTabContent? { contents[tab] }
    func newConsoleForTesting() { newConsoleAction() }
    func showTabForTesting(of content: DatabaseTabContent) { contents.first { $0.value === content }.map { showTab($0.key) } }
    func disconnectForTesting() { disconnectSelected() }
    var ddlButtonForTesting: NSButton { ddlButton }
    var consolesListForTesting: ConsolesListView { consolesList }
    func deleteConsoleForTesting(_ f: ConsoleFile) { tree.performDeleteConsole(f) }
    @objc private func chooseSchemasTapped() {
        guard let id = tree.selectedConnectionID ?? (store.connections.count == 1 ? store.connections.first?.id : nil) else { NSSound.beep(); return }
        tree.chooseSchemas(for: id)
    }
    /// Expands every connection (tests / automation).
    func expandConnections() { tree.expandRoots() }


    public init(store: ConnectionStore, projectRoot: String?, settings: AppSettings) {
        self.store = store
        self.projectRoot = projectRoot
        self.settings = settings
        self.service = DatabaseService(store: store)
        self.tree = ConnectionTreeView(service: service)
        super.init(frame: .zero)
        tree.delegate = self
        tree.onConsolesChanged = { [weak self] in self?.refreshConsolesList() }
        tree.onSelectionChange = { [weak self] in self?.updateToolbar() }
        consoleFiles = store.consoleFiles
        tree.consoleFiles = consoleFiles
        service.onSchemaChange = { [weak self] id in self?.tree.schemaChanged(id) }
        service.onStateChange = { [weak self] id in
            self?.tree.connectionStateChanged(id)
            self?.updateToolbar()
        }
        observerToken = store.addObserver { [weak self] in
            DispatchQueue.main.async { self?.storeChanged() }
        }
        buildLayout()
        DispatchQueue.main.async { [weak self] in self?.restoreTabs() }
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Layout

    private func buildLayout() {
        let toolbar = NSStackView()
        toolbar.orientation = .horizontal
        toolbar.spacing = 2
        toolbar.edgeInsets = NSEdgeInsets(top: 3, left: 6, bottom: 3, right: 6)
        let spacer = NSView(); spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        for v in [plusButton, refreshButton, disconnectButton, ddlButton, consoleButton, collapseButton, spacer, windowButton] as [NSView] { toolbar.addArrangedSubview(v) }
        windowButton.isHidden = true
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        // Stack views hug at 750 by default, which beats a divider drag (~500): let the tree column be resized.
        toolbar.setHuggingPriority(.defaultLow, for: .horizontal)
        toolbar.setClippingResistancePriority(.defaultLow, for: .horizontal)
        let toolbarBox = ThemedView()
        toolbarBox.bottomBorder = true
        toolbarBox.translatesAutoresizingMaskIntoConstraints = false
        toolbarBox.addSubview(toolbar)

        let left = ThemedView()
        left.fill = { $0.panel }
        tree.translatesAutoresizingMaskIntoConstraints = false
        // Speed search (filters schemas/tables) and the schema filter button.
        treeSearch.placeholderString = "Filter schemas and tables"
        treeSearch.sendsSearchStringImmediately = true
        treeSearch.target = self
        treeSearch.action = #selector(treeSearchChanged)
        treeSearch.translatesAutoresizingMaskIntoConstraints = false
        let schemasButton = FolioIconButton(symbol: "line.3.horizontal.decrease.circle", tip: "Choose schemas to show…", target: self, action: #selector(chooseSchemasTapped))
        toolbar.insertArrangedSubview(schemasButton, at: 5)
        viewSwitch.onSelect = { [weak self] i in self?.showConsolesList(i == 1) }
        viewSwitch.hairlineEdge = .none
        viewSwitch.translatesAutoresizingMaskIntoConstraints = false
        consolesList = ConsolesListView(files: consoleFiles, connections: { [weak self] in
            self?.store.connections.map { (id: $0.id, name: $0.name) } ?? []
        })
        consolesList.isHidden = true
        consolesList.onOpen = { [weak self] f in self?.openConsoleFile(f) }
        consolesList.onRename = { [weak self] f in self?.tree.renameConsole(f) }
        consolesList.onDelete = { [weak self] f in self?.tree.deleteConsole(f) }
        consolesList.translatesAutoresizingMaskIntoConstraints = false
        left.addSubview(toolbarBox); left.addSubview(viewSwitch); left.addSubview(treeSearch); left.addSubview(tree); left.addSubview(consolesList)
        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: toolbarBox.topAnchor), toolbar.bottomAnchor.constraint(equalTo: toolbarBox.bottomAnchor),
            toolbar.leadingAnchor.constraint(equalTo: toolbarBox.leadingAnchor), toolbar.trailingAnchor.constraint(equalTo: toolbarBox.trailingAnchor),
            toolbarBox.topAnchor.constraint(equalTo: left.topAnchor), toolbarBox.leadingAnchor.constraint(equalTo: left.leadingAnchor),
            toolbarBox.trailingAnchor.constraint(equalTo: left.trailingAnchor),
            viewSwitch.topAnchor.constraint(equalTo: toolbarBox.bottomAnchor),
            viewSwitch.leadingAnchor.constraint(equalTo: left.leadingAnchor, constant: -8),
            viewSwitch.trailingAnchor.constraint(equalTo: left.trailingAnchor),
            consolesList.topAnchor.constraint(equalTo: treeSearch.bottomAnchor, constant: 4), consolesList.leadingAnchor.constraint(equalTo: left.leadingAnchor),
            consolesList.trailingAnchor.constraint(equalTo: left.trailingAnchor), consolesList.bottomAnchor.constraint(equalTo: left.bottomAnchor),
            treeSearch.topAnchor.constraint(equalTo: viewSwitch.bottomAnchor, constant: 6),
            treeSearch.leadingAnchor.constraint(equalTo: left.leadingAnchor, constant: 8),
            treeSearch.trailingAnchor.constraint(equalTo: left.trailingAnchor, constant: -8),
            tree.topAnchor.constraint(equalTo: treeSearch.bottomAnchor, constant: 4), tree.leadingAnchor.constraint(equalTo: left.leadingAnchor),
            tree.trailingAnchor.constraint(equalTo: left.trailingAnchor), tree.bottomAnchor.constraint(equalTo: left.bottomAnchor),
        ])
        paneTree.viewForPane = { [weak self] pane in self?.area(forPane: pane) ?? NSView() }
        paneTree.onFractionChange = { [weak self] path, fraction in
            self?.panes.setFraction(fraction, at: path)
            self?.rememberTabs()
        }
        split.setPanes(left, paneTree)
        split.minimums = (160, 200)
        split.onUserMove = { [weak self] position in
            switch position {
            case .first(let width): DatabaseLayout.treeWidth = width
            case .fraction(let share): DatabaseLayout.treeShare = share
            case .second: break
            }
            self?.placeTree()
        }
        split.frame = bounds
        split.autoresizingMask = [.width, .height]
        addSubview(split)
        placeTree()
        showPanes()
        updateToolbar()
    }

    /// Side by side when wide (bottom dock / standalone window); stacked tree-over-console when narrow (right dock, like PhpStorm).
    public override func layout() {
        super.layout()
        placeTree()
    }

    private func placeTree() {
        let wide = bounds.width == 0 || bounds.width >= 700
        split.sideBySide = wide
        split.minimums = wide ? (160, 200) : (100, 120)
        split.defaultPosition = wide ? .first(sidebarWidth) : .fraction(0.38)
        split.position = wide ? .first(DatabaseLayout.treeWidth ?? sidebarWidth) : .fraction(DatabaseLayout.treeShare)
    }

    // MARK: Public API

    public func apply(settings: AppSettings) {
        self.settings = settings
        contents.values.forEach { $0.applySettings(settings) }
    }

    /// Writes every console to disk now. Quitting does not wait for the delayed save.
    public func saveConsoles() {
        contents.values.forEach { $0.saveNow() }
        store.flushHistory()
    }

    /// Asks before table changes or open transactions are lost with the window; false when the user wants to keep them.
    public func confirmClose() -> Bool {
        saveConsoles()
        let lost = panes.all.compactMap { id -> String? in
            guard let c = contents[id] else { return nil }
            let work = c.unfinishedWork()
            return work.isEmpty ? nil : "\(c.title): \(work.joined(separator: ", "))"
        }
        guard !lost.isEmpty else { return true }
        return DatabasePrompts.askNow(.init(title: "Discard unfinished database work?",
            message: "Closing discards table changes that were not submitted and rolls back open transactions.",
            details: lost.joined(separator: "\n"), confirm: "Discard and Close")) == .confirm
    }

    public func shutdown() async {
        if let t = observerToken { store.removeObserver(t); observerToken = nil }
        saveConsoles()
        for c in contents.values { c.removeFromSuperview() }
        await service.shutdown()
    }

    // MARK: Toolbar actions

    @objc private func showAddMenu(_ sender: NSButton) {
        let menu = NSMenu()
        func add(_ t: String, _ a: Selector) { let i = NSMenuItem(title: t, action: a, keyEquivalent: ""); i.target = self; menu.addItem(i) }
        add("Data Source…", #selector(newDataSource))
        add("Import from .env", #selector(importEnv))
        add("Import from DataGrip / PhpStorm…", #selector(importJetBrains))
        if tree.selectedConnectionID != nil { add("Duplicate", #selector(duplicateSelected)) }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 2), in: sender)
    }

    /// Opens the "New Data Source" chooser (also used by the standalone window's toolbar).
    @objc public func newDataSource() {
        if chooserWindow != nil || editorWindow != nil { return }
        chooserWindow = DataSourceChooser.present(from: window) { [weak self] tech in
            self?.chooserWindow = nil
            self?.openEditor(for: tech)
        }
        if let w = chooserWindow {
            NotificationCenter.default.addObserver(forName: NSWindow.didEndSheetNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if self?.chooserWindow === w, !w.isVisible { self?.chooserWindow = nil } }
            }
        }
    }

    /// Opens the connection editor prefilled for a technology (what picking an item in the chooser does).
    func openEditor(for tech: DataSourceTechnology) {
        guard let cfg = tech.makeConfig() else { return }
        presentEditor(cfg, password: nil, isNew: true, technology: tech)
    }

    @objc private func duplicateSelected() { if let id = tree.selectedConnectionID { self.tree(tree, duplicate: id) } }
    @objc private func collapseAll() { tree.collapseAll() }
    @objc private func openInNewWindowAction() { onOpenInNewWindow?() }

    @objc private func importEnv() {
        var root = projectRoot
        if root == nil {
            let open = NSOpenPanel()
            open.canChooseDirectories = true; open.canChooseFiles = false
            open.message = "Choose a project folder containing a .env file"
            guard open.runModal() == .OK, let url = open.url else { return }
            root = url.path
        }
        guard let projectRoot = root else { return }
        let found = store.importFromDotEnv(root: projectRoot)
        if found.isEmpty {
            DatabasePrompts.tell("No Database Settings Found",
                "Looked for DB_*, DATABASE_URL and CLICKHOUSE_* in .env / .env.local under \(projectRoot).", in: window)
            return
        }
        var added = 0
        for (cfg, pw) in found {
            if store.connections.contains(where: { $0.kind == cfg.kind && $0.host == cfg.host && $0.port == cfg.port && $0.user == cfg.user && $0.database == cfg.database }) { continue }
            if let pw { PasswordStore.save(pw, for: cfg.id) }
            store.upsert(cfg)
            added += 1
        }
        DatabasePrompts.tell(added == 0 ? "Connections Already Exist" : "Imported \(added) Connection\(added == 1 ? "" : "s")",
            added == 0 ? "Nothing was imported." : "Passwords were stored in the Keychain.", in: window)
    }

    @objc private func importJetBrains() {
        guard let window else { return }
        let sheet = JetBrainsImportSheet(sources: JetBrainsImport.sources(projectRoot: projectRoot), existing: store.connections)
        sheet.onImport = { [weak self, weak window] model in
            guard let self else { return }
            let result = model.performImport()
            for cfg in result.configs { self.store.upsert(cfg) }
            DatabasePrompts.tell("Import Finished", JetBrainsImportModel.summary(imported: result.configs.count, copied: result.copied,
                needPassword: result.needPassword, skipped: result.skipped), in: window)
        }
        sheet.present(in: window)
    }

    @objc private func refreshTree() { tree.refreshSelection() }
    @objc private func showDDLAction() { tree.showSelectedDDL() }
    /// The data source a toolbar button acts on: the one selected in the tree, else that of the tab in use, else the only one.
    private var targetConnection: UUID? {
        if let id = tree.selectedConnectionID { return id }
        if let id = activeContent?.connectionID, store.connection(id: id) != nil { return id }
        return store.connections.count == 1 ? store.connections.first?.id : nil
    }

    private func updateToolbar() {
        ddlButton.isEnabled = tree.selectedTable != nil
        disconnectButton.isEnabled = targetConnection.map(service.isConnected) ?? false
        consoleButton.isEnabled = !store.connections.isEmpty
    }

    @objc private func disconnectSelected() {
        guard let id = targetConnection else { NSSound.beep(); return }
        disconnect(id)
    }

    /// Closes every session of a data source, after asking about the open transactions that would be lost.
    private func disconnect(_ id: UUID) {
        let busy = contents.values.filter { $0.connectionID == id && $0.losesWorkOnDisconnect }.map(\.title).sorted()
        Task { [weak self] in
            guard let self else { return }
            if !busy.isEmpty {
                let q = DatabasePrompts.Question(title: "Disconnect and roll back?",
                    message: "These consoles have changes that are not committed. Disconnecting rolls them back.",
                    details: busy.joined(separator: "\n"), confirm: "Disconnect")
                guard await DatabasePrompts.ask(q, in: self.window) == .confirm else { return }
            }
            await self.service.disconnect(id)
        }
    }

    @objc private func newConsoleAction() {
        guard let id = targetConnection ?? store.connections.first(where: { service.isConnected($0.id) })?.id ?? store.connections.first?.id else { return }
        openConsole(connection: id, database: tree.selectedConnectionID == id ? tree.selectedDatabase : nil, sql: nil, run: false)
    }

    // MARK: Consoles

    /// Connections configured for this project.
    public var connectionIDs: [UUID] { store.connections.map(\.id) }

    /// Opens the rows of a table.
    public func openTable(connection id: UUID, database: String, table: String) {
        openTable(TableSource(connection: id, database: database, table: table))
    }

    /// Opens a SQL console for a connection, optionally pre-filled and executed.
    public func openConsole(connection id: UUID, database: String? = nil, sql: String? = nil, run: Bool = false) {
        // A plain "New Console" is a persistent, auto-saved file (DataGrip); a generated query is kept once the user edits it.
        if sql == nil {
            let file = consoleFiles.create(connection: id, database: database)
            tree.reloadConsoles(for: id)
            refreshConsolesList()
            openConsoleFile(file)
            return
        }
        addConsoleTab(connection: id, database: database, sql: sql ?? "", file: nil, run: run)
    }

    /// Opens (or focuses) a saved console.
    public func openConsoleFile(_ file: ConsoleFile) {
        // Renamed or deleted on disk since the list was built: do nothing (never recreate the file).
        guard consoleFiles.exists(file) else { refreshConsolesList(); tree.reloadConsoles(for: file.connectionID); return }
        if let tab = tabID(of: file) { showTab(tab); return }
        addConsoleTab(connection: file.connectionID, database: file.database, sql: consoleFiles.read(file), file: file, run: false)
    }

    private func tabID(of file: ConsoleFile) -> String? {
        contents.first { ($0.value as? ConsoleView)?.consoleFile?.url == file.url }?.key
    }

    private func makeConsole(connection id: UUID?, database: String?, sql: String, file: ConsoleFile?) -> ConsoleView {
        let console = ConsoleView(service: service, settings: settings, connectionID: id, database: database, initialSQL: sql)
        if let file { console.attach(file: file, store: consoleFiles) }
        // A copied or generated query becomes a saved console when the user edits it.
        console.makeFile = { [weak self] c in
            guard let self, let id = c.connectionID else { return nil }
            let file = self.consoleFiles.create(connection: id, database: c.database)
            self.tree.reloadConsoles(for: id)
            DispatchQueue.main.async { self.refreshConsolesList(); self.rememberTabs() }
            return file
        }
        console.onSaved = { [weak self] in self?.refreshConsolesList() }
        console.onOpenTable = { [weak self] table, condition in self?.openTable(table, condition: condition) }
        return console
    }

    // MARK: Tables and definitions

    /// Shows the rows of a table. A tab that shows the same rows already comes to the front instead.
    @discardableResult
    func openTable(_ table: TableSource, condition: String? = nil, order: String = "") -> TableDataView {
        let wanted = condition ?? ""
        let open = panes.all.first { id in
            guard let t = contents[id] as? TableDataView, t.source == table else { return false }
            return condition == nil || t.query.condition == wanted
        }
        if let open, let view = contents[open] as? TableDataView { showTab(open); return view }
        let view = makeTable(table, condition: wanted, order: order)
        addTab(view)
        return view
    }

    private func makeTable(_ table: TableSource, condition: String, order: String) -> TableDataView {
        let view = TableDataView(service: service, settings: settings, source: table, condition: condition, order: order)
        view.onOpenTable = { [weak self] table, condition in self?.openTable(table, condition: condition) }
        view.onOpenConsole = { [weak self] sql in self?.openConsole(connection: table.connection, database: table.database, sql: sql) }
        view.onQueryChange = { [weak self] in self?.rememberTabs() }
        return view
    }

    /// Shows the CREATE statement of something in a schema.
    func openDefinition(_ source: DefinitionView.Source) {
        if let open = panes.all.first(where: { (contents[$0] as? DefinitionView)?.source == source }) { return showTab(open) }
        let view = DefinitionView(service: service, settings: settings, source: source)
        view.onOpenConsole = { [weak self] sql in self?.openConsole(connection: source.connection, database: source.database, sql: sql) }
        addTab(view)
    }

    private func addTab(_ content: DatabaseTabContent) {
        let tab = UUID().uuidString
        adopt(content, as: tab)
        panes.open(tab, in: activePane)
        showTab(tab)
    }

    private func addConsoleTab(connection id: UUID?, database: String?, sql: String, file: ConsoleFile?, run: Bool) {
        let console = makeConsole(connection: id, database: database, sql: sql, file: file)
        addTab(console)
        if run { console.run(script: true) }
    }

    /// Keeps the view of a new tab and listens to it.
    private func adopt(_ content: DatabaseTabContent, as tab: String) {
        contents[tab] = content
        content.handlesKeyboardShortcuts = { [weak self] in self?.activeTabID == tab }
        content.onSelectionChange = { [weak self] in
            guard let self, self.activeTabID == tab else { return }
            self.onSelectionChange?()
        }
        content.onTitleChange = { [weak self] _ in
            guard let self else { return }
            self.showPanes()
            if self.activeTabID == tab { self.onSelectionChange?() }
        }
    }

    // MARK: Panes

    private var activePane: Int { activeTabID.flatMap { panes.panes(showing: $0).first } ?? panes.focused }

    private func area(forPane pane: Int) -> ConsolePane {
        if let area = areas[pane] { return area }
        let area = ConsolePane(pane: pane)
        areas[pane] = area
        area.tabs.onSelect = { [weak self] id in self?.showTab(id) }
        area.tabs.onClose = { [weak self] id in self?.closeTab(id) }
        area.tabs.menuForTab = { [weak self] id in self?.menu(forTab: id) }
        area.tabs.dragged = { [weak self, weak area] id in
            guard let self, let window = self.window, area != nil else { return nil }
            return DraggedConsoleTab(id: id, pane: pane, window: window.windowNumber)
        }
        area.onDrop = { [weak self] tab, target in self?.drop(tab, on: target, ofPane: pane) ?? false }
        return area
    }

    /// Makes the views show what `panes` says.
    private func showPanes() {
        for (pane, area) in areas where !panes.tree.contains(pane) {
            area.show([], selected: nil, content: nil)
            areas[pane] = nil
        }
        paneTree.show(panes.tree)
        let titles = tabTitles()
        for pane in panes.tree.panes {
            let area = area(forPane: pane), selected = panes.selected(in: pane)
            area.tabs.isPaneFocused = !panes.tree.isSplit || pane == panes.focused
            area.show(panes.tabs(in: pane).compactMap { id in contents[id].map { .init(id: id, title: titles[id] ?? $0.title, symbol: $0.tabSymbol) } },
                      selected: selected, content: selected.flatMap { contents[$0] })
        }
        updateToolbar()
    }

    /// Consoles of one connection that have no name yet would all read the same: the second and later ones get a number.
    private func tabTitles() -> [String: String] {
        var out: [String: String] = [:], seen: [String: Int] = [:]
        for id in panes.tree.panes.flatMap({ panes.tabs(in: $0) }) where out[id] == nil {
            guard let title = contents[id]?.title else { continue }
            seen[title, default: 0] += 1
            out[id] = seen[title] == 1 ? title : "\(title) \(seen[title]!)"
        }
        return out
    }

    private func showTab(_ id: String) {
        guard let content = contents[id], let pane = panes.panes(showing: id).first else { return }
        panes.select(id, in: pane)
        showPanes()
        content.shown()
        content.focusContent()
        rememberTabs()
        onSelectionChange?()
    }

    private var focusObservation: NSKeyValueObservation?
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusObservation = window?.observe(\.firstResponder) { [weak self] _, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.paneGainedFocus() } }
        }
    }

    /// The user clicked into another pane: its strip becomes the active one.
    private func paneGainedFocus() {
        guard let id = activeTabID, let pane = panes.panes(showing: id).first else { return }
        contents[id]?.shown()
        guard pane != panes.focused else { return }
        panes.focus(pane)
        for (p, area) in areas { area.tabs.isPaneFocused = !panes.tree.isSplit || p == pane }
        updateToolbar()
        onSelectionChange?()
    }

    func menu(forTab id: String) -> NSMenu? {
        guard let pane = panes.panes(showing: id).first else { return nil }
        let here = panes.tabs(in: pane)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(ActionMenuItem("Close") { [weak self] in self?.closeTab(id) })
        menu.addItem(ActionMenuItem("Close Others", enabled: here.count > 1) { [weak self] in here.filter { $0 != id }.forEach { self?.closeTab($0) } })
        menu.addItem(ActionMenuItem("Close All") { [weak self] in here.forEach { self?.closeTab($0) } })
        menu.addItem(.separator())
        let copies = contents[id] is ConsoleView
        for (name, edge) in [("Right", PaneTree.Edge.right), ("Down", .bottom)] {
            let room = paneTree.hasRoom(toSplit: pane, at: edge)
            if copies { menu.addItem(ActionMenuItem("Split \(name)", enabled: room) { [weak self] in self?.splitTab(id, at: edge, move: false) }) }
            // Moving its only tab away would leave the pane empty.
            menu.addItem(ActionMenuItem("Split and Move \(name)", enabled: room && here.count > 1) { [weak self] in self?.splitTab(id, at: edge, move: true) })
        }
        if let next = panes.tree.next(after: pane) {
            menu.addItem(ActionMenuItem("Move to Next Split") { [weak self] in
                self?.panes.move(id, from: pane, to: next)
                self?.showTab(id)
            })
        }
        return menu
    }

    /// Opens a pane beside the tab's with the tab in it, or with a copy of its query: a console has one view, so the copy is
    /// a console of its own that has not run anything.
    private func splitTab(_ id: String, at edge: PaneTree.Edge, move: Bool) {
        guard let pane = panes.panes(showing: id).first, paneTree.hasRoom(toSplit: pane, at: edge) else { return }
        if move {
            guard panes.tabs(in: pane).count > 1 else { return }
            panes.split(pane, at: edge, with: id, move: true)
            showTab(id)
        } else if let console = contents[id] as? ConsoleView {
            let copy = makeConsole(connection: console.connectionID, database: console.database, sql: console.sqlText, file: nil)
            let tab = UUID().uuidString
            adopt(copy, as: tab)
            panes.split(pane, at: edge, with: tab, move: false)
            showTab(tab)
        }
    }

    /// A tab dropped on `pane`: on its strip it goes to that place, in the middle it joins the pane, at an edge it opens a
    /// new one there.
    func drop(_ tab: DraggedConsoleTab, on target: TabDropTarget, ofPane pane: Int) -> Bool {
        guard contents[tab.id] != nil, panes.tabs(in: tab.pane).contains(tab.id) else { return false }
        switch target {
        case .strip(let index): panes.move(tab.id, from: tab.pane, to: pane, at: index)
        case .center:
            guard pane != tab.pane else { return false }
            panes.move(tab.id, from: tab.pane, to: pane)
        case .edge(let edge):
            // Its only tab dropped at its own edge: nothing would change.
            if pane == tab.pane, panes.tabs(in: pane).count == 1 { return false }
            guard paneTree.hasRoom(toSplit: pane, at: edge) else { return false }
            panes.split(pane, at: edge, with: tab.id, move: false)
            panes.close(tab.id, in: tab.pane)
        }
        showTab(tab.id)
        return true
    }

    // MARK: Closing tabs

    /// Closes a tab, after asking about table changes, a running statement or an open transaction.
    func closeTab(_ id: String) {
        guard let content = contents[id], !closing.contains(id) else { return }
        guard !content.unfinishedWork().isEmpty else { return removeTab(id) }
        closing.insert(id)
        showTab(id)
        Task { [weak self] in
            let close = await content.confirmClose()
            self?.closing.remove(id)
            if close { self?.removeTab(id) }
        }
    }

    private func removeTab(_ id: String) {
        guard let content = contents[id] else { return }
        content.saveNow()
        let hadFocus = activeTabID == id
        panes.close(id)
        contents[id] = nil
        showPanes()
        content.removeFromSuperview()
        Task { await content.endSession() }
        if hadFocus, let next = panes.current { showTab(next) } else { rememberTabs(); onSelectionChange?() }
    }

    // MARK: Open tabs, remembered

    /// The panes and what each tab shows, saved with the store's path.
    private struct SavedTabs: Codable {
        struct Item: Codable {
            var connection: UUID
            var console: String?
            var table: Table?
        }
        struct Table: Codable { var source: TableSource; var condition: String; var order: String }
        var panes: PaneTabs
        var items: [String: Item]
    }
    private var openTabsKey: String { "MokaDatabaseTabs:" + store.fileURL.path }
    private var restored = false

    private func rememberTabs() {
        guard restored else { return }
        var items: [String: SavedTabs.Item] = [:]
        for (id, c) in contents {
            if let f = (c as? ConsoleView)?.consoleFile { items[id] = .init(connection: f.connectionID, console: f.name) }
            if let t = c as? TableDataView { items[id] = .init(connection: t.source.connection, table: .init(source: t.source, condition: t.query.condition, order: t.query.order)) }
        }
        var kept = panes
        kept.keep(only: Set(items.keys))
        guard let data = try? JSONEncoder().encode(SavedTabs(panes: kept, items: items)) else { return }
        DatabaseLayout.defaults.set(data, forKey: openTabsKey)
    }

    /// Opens the tabs of the last time, each in its pane. No server is contacted for it: a tab connects when the user goes
    /// into it.
    private func restoreTabs() {
        defer { restored = true; rememberTabs() }
        guard contents.isEmpty, let data = DatabaseLayout.defaults.data(forKey: openTabsKey),
              let saved = try? JSONDecoder().decode(SavedTabs.self, from: data), saved.panes.isConsistent else { return }
        for (id, item) in saved.items {
            guard store.connection(id: item.connection) != nil else { continue }
            if let t = item.table { adopt(makeTable(t.source, condition: t.condition, order: t.order), as: id); continue }
            guard let name = item.console,
                  let file = consoleFiles.console(connection: item.connection, name: name) else { continue }
            adopt(makeConsole(connection: file.connectionID, database: file.database, sql: consoleFiles.read(file), file: file), as: id)
        }
        panes = saved.panes
        panes.keep(only: Set(contents.keys))
        for id in contents.keys where !panes.isOpen(id) { contents[id] = nil }
        showPanes()
        onSelectionChange?()
    }

    // MARK: Tree delegate

    func tree(_ tree: ConnectionTreeView, openConsoleFor connection: UUID, database: String?, sql: String?, run: Bool) {
        openConsole(connection: connection, database: database, sql: sql, run: run)
    }
    func tree(_ tree: ConnectionTreeView, openConsoleFile file: ConsoleFile) { openConsoleFile(file) }
    func tree(_ tree: ConnectionTreeView, didRename file: ConsoleFile, to newFile: ConsoleFile) {
        consoles.first { $0.consoleFile?.url == file.url }?.renamed(to: newFile)
        rememberTabs()
        refreshConsolesList()
    }
    func tree(_ tree: ConnectionTreeView, didDelete file: ConsoleFile) {
        if let tab = tabID(of: file) {
            (contents[tab] as? ConsoleView)?.detachWithoutSaving()
            removeTab(tab)
        }
        refreshConsolesList()
    }
    func tree(_ tree: ConnectionTreeView, openTable table: TableSource, condition: String?) { openTable(table, condition: condition) }
    func tree(_ tree: ConnectionTreeView, showDefinition source: DefinitionView.Source) { openDefinition(source) }
    func tree(_ tree: ConnectionTreeView, importInto table: TableSource) { openTable(table).importCSV() }
    func tree(_ tree: ConnectionTreeView, edit connection: UUID) {
        guard let cfg = store.connection(id: connection) else { return }
        presentEditor(cfg, password: PasswordStore.load(for: connection), isNew: false)
    }
    func tree(_ tree: ConnectionTreeView, duplicate connection: UUID) {
        guard var cfg = store.connection(id: connection) else { return }
        let pw = PasswordStore.load(for: connection)
        cfg.id = UUID(); cfg.name += " copy"
        if let pw { PasswordStore.save(pw, for: cfg.id) }
        store.upsert(cfg)
    }
    func tree(_ tree: ConnectionTreeView, delete connection: UUID) {
        guard let cfg = store.connection(id: connection) else { return }
        Task { [weak self] in
            guard let self else { return }
            let q = DatabasePrompts.Question(title: "Delete “\(cfg.name)”?",
                message: "The connection and its saved password are removed. The database itself is not touched.", confirm: "Delete")
            guard await DatabasePrompts.ask(q, in: self.window) == .confirm else { return }
            await self.service.disconnect(connection)
            self.store.remove(id: connection)
        }
    }
    func tree(_ tree: ConnectionTreeView, disconnect connection: UUID) { disconnect(connection) }
    func treeConnectionLoaded(_ id: UUID) {
        contents.values.filter { $0.connectionID == id }.forEach { $0.refreshSchema() }
    }

    private func storeChanged() {
        tree.reload()
        refreshConsolesList()
        contents.values.forEach { $0.reloadConnections() }
        updateToolbar()
    }

    // MARK: Editor sheet

    private func presentEditor(_ config: ConnectionConfig, password: String?, isNew: Bool, technology: DataSourceTechnology? = nil) {
        let model = ConnectionEditorModel(config: config, password: password, technology: technology)
        let close: () -> Void = { [weak self] in
            if let w = self?.editorWindow, let parent = w.sheetParent { parent.endSheet(w) }
            self?.editorWindow?.orderOut(nil)
            self?.editorWindow = nil
        }
        let vc = ConnectionEditorController(model: model, onSave: { [weak self] in
            guard let self else { return }
            let cfg = model.config
            if let pw = model.passwordToStore {
                if model.passwordDidChange || isNew { PasswordStore.save(pw, for: cfg.id) }
            } else if model.auth != .password || model.passwordDidChange || isNew {
                // Vault and No auth keep nothing in the Keychain; a stale password is removed.
                PasswordStore.delete(for: cfg.id)
            }
            let wasConnected = self.service.isConnected(cfg.id)
            self.store.upsert(cfg)
            close()
            if wasConnected { Task { await self.service.disconnect(cfg.id) } }
        }, onCancel: close)
        let w = NSWindow(contentViewController: vc)
        w.styleMask = [.titled]
        w.title = isNew ? "New Data Source" : "Edit Data Source"
        w.isReleasedWhenClosed = false
        editorWindow = w
        if let parent = window { parent.beginSheet(w) } else { w.center(); w.makeKeyAndOrderFront(nil) }
    }
}
