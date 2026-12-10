import AppKit
import SwiftUI
import MokaCore
import MokaAgents

/// The "Database" tool window: connections tree on the left, SQL consoles on the right.
@MainActor
public final class DatabasePanel: NSView, ConnectionTreeDelegate, NSSplitViewDelegate {
    var onSelectionChange: (() -> Void)?
    var selectionAttachment: Attachment? { activeConsoleID.flatMap(console(for:))?.selectionAttachment }

    private var activeConsoleID: UUID? {
        if let responder = window?.firstResponder as? NSView,
           let console = consoles.first(where: { !$0.isHidden && responder.isDescendant(of: $0) }) {
            return consoleIDs[ObjectIdentifier(console)]
        }
        return consolePanes[activeConsolePane].tabs.selectedID
    }
    private let store: ConnectionStore
    private let projectRoot: String?
    private var settings: AppSettings
    private let service: DatabaseService
    private let tree: ConnectionTreeView
    private let consoleSplit = ThemedSplitView()
    private let consolePanes = [ConsolePane(), ConsolePane()]
    private var activeConsolePane = 0
    private let split = ThemedSplitView()
    private var consoles: [ConsoleView] = []
    private var consoleFiles: ConsoleFileStore!
    private var consoleIDs: [ObjectIdentifier: UUID] = [:]
    private var editorWindow: NSWindow?
    private var chooserWindow: NSWindow?
    private var observerToken: UUID?

    private lazy var plusButton = ToolbarIconButton(symbol: "plus", tip: "New", target: self, action: #selector(showAddMenu(_:)))
    private lazy var refreshButton = ToolbarIconButton(symbol: "arrow.clockwise", tip: "Refresh", target: self, action: #selector(refreshTree))
    private lazy var disconnectButton = ToolbarIconButton(symbol: "bolt.slash", tip: "Disconnect", target: self, action: #selector(disconnectSelected))
    private lazy var ddlButton = ToolbarIconButton(symbol: "doc.plaintext", tip: "Show DDL of the Selected Table", target: self, action: #selector(showDDLAction))
    private lazy var consoleButton = ToolbarIconButton(symbol: "terminal", tip: "New Query Console", target: self, action: #selector(newConsoleAction))
    private lazy var windowButton = ToolbarIconButton(symbol: "macwindow", tip: "Open in New Window", target: self, action: #selector(openInNewWindowAction))
    private lazy var collapseButton = ToolbarIconButton(symbol: "rectangle.compress.vertical", tip: "Collapse All", target: self, action: #selector(collapseAll))

    /// Shown as the "Open in New Window" toolbar button; hidden while nil.
    public var onOpenInNewWindow: (() -> Void)? { didSet { windowButton.isHidden = onOpenInNewWindow == nil } }
    /// Width of the connections tree when the panel is laid out side by side.
    public var sidebarWidth: CGFloat = 240 { didSet { leftWidthPref?.constant = sidebarWidth } }
    private weak var leftPane: NSView?
    private let treeSearch = ChromeSearchField()
    private let viewSwitch = NSSegmentedControl(labels: ["Connections", "Consoles"], trackingMode: .selectOne, target: nil, action: nil)
    private var consolesList: ConsolesListView!

    @objc private func treeSearchChanged() {
        if consolesList.isHidden { tree.filterText = treeSearch.stringValue } else { consolesList.filterText = treeSearch.stringValue }
    }
    @objc private func viewSwitchChanged() { showConsolesList(viewSwitch.selectedSegment == 1) }

    /// Swaps the connections tree for the list of saved consoles (and back).
    func showConsolesList(_ show: Bool) {
        viewSwitch.selectedSegment = show ? 1 : 0
        consolesList.isHidden = !show
        tree.isHidden = show
        treeSearch.placeholderString = show ? "Filter consoles by name or SQL" : "Filter schemas and tables"
        treeSearch.stringValue = show ? consolesList.filterText : tree.filterText
        if show { consolesList.reload() }
    }
    private func refreshConsolesList() { if !consolesList.isHidden { consolesList.reload() } }
    var openConsoleCountForTesting: Int { consoles.count }
    var ddlButtonForTesting: NSButton { ddlButton }
    var consolesListForTesting: ConsolesListView { consolesList }
    func deleteConsoleForTesting(_ f: ConsoleFile) { tree.performDeleteConsole(f) }
    @objc private func chooseSchemasTapped() {
        guard let id = tree.selectedConnectionID ?? (store.connections.count == 1 ? store.connections.first?.id : nil) else { NSSound.beep(); return }
        tree.chooseSchemas(for: id)
    }
    private var leftWidthPref: NSLayoutConstraint!
    private var leftHeightPref: NSLayoutConstraint!
    /// Test hook: moves the divider and returns the resulting tree width.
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
        tree.onSelectionChange = { [weak self] in self?.updateDDLButton() }
        consoleFiles = store.consoleFiles
        tree.consoleFiles = consoleFiles
        service.onStateChange = { [weak self] id in
            self?.tree.connectionStateChanged(id)
        }
        observerToken = store.addObserver { [weak self] in
            DispatchQueue.main.async { self?.storeChanged() }
        }
        buildLayout()
        DispatchQueue.main.async { [weak self] in self?.restoreOpenConsoles() }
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
        updateDDLButton()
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
        let schemasButton = ToolbarIconButton(symbol: "line.3.horizontal.decrease.circle", tip: "Choose schemas to show…", target: self, action: #selector(chooseSchemasTapped))
        toolbar.insertArrangedSubview(schemasButton, at: 5)
        viewSwitch.target = self
        viewSwitch.action = #selector(viewSwitchChanged)
        viewSwitch.selectedSegment = 0
        viewSwitch.controlSize = .small
        viewSwitch.segmentStyle = .rounded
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
            viewSwitch.topAnchor.constraint(equalTo: toolbarBox.bottomAnchor, constant: 6),
            viewSwitch.leadingAnchor.constraint(equalTo: left.leadingAnchor, constant: 8),
            viewSwitch.trailingAnchor.constraint(equalTo: left.trailingAnchor, constant: -8),
            consolesList.topAnchor.constraint(equalTo: treeSearch.bottomAnchor, constant: 4), consolesList.leadingAnchor.constraint(equalTo: left.leadingAnchor),
            consolesList.trailingAnchor.constraint(equalTo: left.trailingAnchor), consolesList.bottomAnchor.constraint(equalTo: left.bottomAnchor),
            treeSearch.topAnchor.constraint(equalTo: viewSwitch.bottomAnchor, constant: 6),
            treeSearch.leadingAnchor.constraint(equalTo: left.leadingAnchor, constant: 8),
            treeSearch.trailingAnchor.constraint(equalTo: left.trailingAnchor, constant: -8),
            tree.topAnchor.constraint(equalTo: treeSearch.bottomAnchor, constant: 4), tree.leadingAnchor.constraint(equalTo: left.leadingAnchor),
            tree.trailingAnchor.constraint(equalTo: left.trailingAnchor), tree.bottomAnchor.constraint(equalTo: left.bottomAnchor),
        ])
        let lw = left.widthAnchor.constraint(greaterThanOrEqualToConstant: 160); lw.priority = .defaultHigh; lw.isActive = true

        consoleSplit.isVertical = true
        consoleSplit.dividerStyle = .thin
        for pane in consolePanes {
            pane.tabs.onSelect = { [weak self] id in self?.showConsole(id: id) }
            pane.tabs.onClose = { [weak self] id in self?.closeConsole(id: id) }
            pane.tabs.onSplit = { [weak self] id, isVertical, move in
                self?.splitConsole(id: id, isVertical: isVertical, move: move)
            }
            consoleSplit.addArrangedSubview(pane)
        }
        consolePanes[1].isHidden = true
        let minWidth = consoleSplit.widthAnchor.constraint(greaterThanOrEqualToConstant: 320)
        minWidth.priority = .defaultHigh
        minWidth.isActive = true

        split.isVertical = true
        split.translatesAutoresizingMaskIntoConstraints = false
        split.addArrangedSubview(left)
        split.addArrangedSubview(consoleSplit)
        split.delegate = self
        leftPane = left
        // Soft size preferences (below a divider drag's ~490): they hold the tree size, and are updated after each drag.
        leftWidthPref = left.widthAnchor.constraint(equalToConstant: sidebarWidth)
        leftWidthPref.priority = NSLayoutConstraint.Priority(400)
        leftHeightPref = left.heightAnchor.constraint(equalToConstant: 300)
        leftHeightPref.priority = NSLayoutConstraint.Priority(400)
        addSubview(split)
        NSLayoutConstraint.activate([
            split.topAnchor.constraint(equalTo: topAnchor), split.bottomAnchor.constraint(equalTo: bottomAnchor),
            split.leadingAnchor.constraint(equalTo: leadingAnchor), split.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        split.setHoldingPriority(.defaultHigh, forSubviewAt: 0)
    }

    /// Side by side when wide (bottom dock / standalone window); stacked tree-over-console when narrow (right dock, like PhpStorm).
    public override func layout() {
        super.layout()
        let wantVertical = bounds.width >= 700
        if split.isVertical != wantVertical || !didPosition, bounds.width > 0, bounds.height > 0 {
            split.isVertical = wantVertical
            leftWidthPref.isActive = wantVertical
            leftHeightPref.constant = max(160, bounds.height * 0.38)
            leftHeightPref.isActive = !wantVertical
            split.adjustSubviews()
            didPosition = true
            let target = wantVertical ? sidebarWidth : leftHeightPref.constant
            DispatchQueue.main.async { [weak self] in self?.split.setPosition(target, ofDividerAt: 0) }
        }
    }
    private var didPosition = false

    // MARK: Resizable tree column

    public func splitViewDidResizeSubviews(_ notification: Notification) {
        guard let left = leftPane, split.inLiveResize || NSEvent.pressedMouseButtons != 0 else { return }
        if split.isVertical, left.frame.width > 120 { leftWidthPref.constant = left.frame.width; sidebarWidth = left.frame.width }
        if !split.isVertical, left.frame.height > 80 { leftHeightPref.constant = left.frame.height }
    }
    public func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt i: Int) -> CGFloat { 160 }
    public func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt i: Int) -> CGFloat {
        (splitView.isVertical ? splitView.bounds.width : splitView.bounds.height) - 200
    }
    /// Wider grab area than the 1px drawn divider.
    public func splitView(_ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect, forDrawnRect drawnRect: NSRect, ofDividerAt i: Int) -> NSRect {
        splitView.isVertical ? drawnRect.insetBy(dx: -4, dy: 0) : drawnRect.insetBy(dx: 0, dy: -4)
    }

    // MARK: Public API

    public func apply(settings: AppSettings) {
        self.settings = settings
        consoles.forEach { $0.applySettings(settings) }
    }

    public func shutdown() async {
        if let t = observerToken { store.removeObserver(t); observerToken = nil }
        for c in consoles { c.saveNow(); c.removeFromSuperview() }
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
        let alert = NSAlert()
        if found.isEmpty {
            alert.messageText = "No database settings found"
            alert.informativeText = "Looked for DB_*, DATABASE_URL and CLICKHOUSE_* in .env / .env.local under \(projectRoot)."
            alert.runModal()
            return
        }
        var added = 0
        for (cfg, pw) in found {
            if store.connections.contains(where: { $0.kind == cfg.kind && $0.host == cfg.host && $0.port == cfg.port && $0.user == cfg.user && $0.database == cfg.database }) { continue }
            if let pw { PasswordStore.save(pw, for: cfg.id) }
            store.upsert(cfg)
            added += 1
        }
        alert.messageText = added == 0 ? "Connections already exist" : "Imported \(added) connection\(added == 1 ? "" : "s")"
        alert.informativeText = added == 0 ? "" : "Passwords were stored in the Keychain."
        alert.runModal()
    }

    @objc private func importJetBrains() {
        guard let window else { return }
        let sheet = JetBrainsImportSheet(sources: JetBrainsImport.sources(projectRoot: projectRoot), existing: store.connections)
        sheet.onImport = { [weak self, weak window] model in
            guard let self else { return }
            let result = model.performImport()
            for cfg in result.configs { self.store.upsert(cfg) }
            guard let window else { return }
            let alert = NSAlert()
            alert.messageText = "Import finished"
            alert.informativeText = JetBrainsImportModel.summary(imported: result.configs.count, copied: result.copied, needPassword: result.needPassword, skipped: result.skipped)
            alert.beginSheetModal(for: window)
        }
        sheet.present(in: window)
    }

    @objc private func refreshTree() { tree.refreshSelection() }
    @objc private func showDDLAction() { tree.showSelectedDDL() }
    private func updateDDLButton() { ddlButton.isEnabled = tree.selectedTable != nil }

    @objc private func disconnectSelected() {
        let ids = store.connections.map(\.id).filter { service.isConnected($0) }
        Task { for id in ids { await service.disconnect(id) } }
    }

    @objc private func newConsoleAction() {
        guard let first = store.connections.first else { return }
        openConsole(connection: store.connections.first(where: { service.isConnected($0.id) })?.id ?? first.id, database: nil, sql: nil, run: false)
    }

    // MARK: Consoles

    /// Connections configured for this project.
    public var connectionIDs: [UUID] { store.connections.map(\.id) }

    /// Opens a SQL console for a connection, optionally pre-filled and executed.
    public func openConsole(connection id: UUID, database: String? = nil, sql: String? = nil, run: Bool = false) {
        // A plain "New Console" is a persistent, auto-saved file (DataGrip); generated queries (table data, DDL) are throwaway.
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
        if let open = consoles.first(where: { $0.consoleFile?.url == file.url }), let tab = consoleIDs[ObjectIdentifier(open)] {
            showConsole(id: tab); return
        }
        addConsoleTab(connection: file.connectionID, database: file.database, sql: consoleFiles.read(file), file: file, run: false)
        rememberOpenConsoles()
    }

    private var openConsolesKey: String { "MokaOpenConsoles:" + store.fileURL.path }

    private func rememberOpenConsoles() {
        let list = consoles.compactMap { c in c.consoleFile.map { "\($0.connectionID.uuidString)|\($0.name)" } }
        UserDefaults.standard.set(list, forKey: openConsolesKey)
    }

    private func restoreOpenConsoles() {
        guard consoles.isEmpty, let list = UserDefaults.standard.stringArray(forKey: openConsolesKey) else { return }
        for entry in list {
            let parts = entry.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2, let id = UUID(uuidString: parts[0]), store.connection(id: id) != nil,
                  let f = consoleFiles.console(connection: id, name: parts[1]) else { continue }
            openConsoleFile(f)
        }
    }

    private func addConsoleTab(connection id: UUID?, database: String?, sql: String, file: ConsoleFile?, run: Bool,
                               inPane paneIndex: Int? = nil) {
        let console = ConsoleView(service: service, settings: settings, connectionID: id, database: database, initialSQL: sql)
        if let file {
            console.attach(file: file, store: consoleFiles)
            console.onSaved = { [weak self] in self?.refreshConsolesList() }
        }
        let tabID = UUID()
        let pane = paneIndex ?? paneIndexForActiveConsole
        consoles.append(console)
        consoleIDs[ObjectIdentifier(console)] = tabID
        consolePanes[pane].add(console, id: tabID)
        console.handlesKeyboardShortcuts = { [weak self] in self?.activeConsoleID == tabID }
        console.onSelectionChange = { [weak self] in
            guard let self, self.activeConsoleID == tabID else { return }
            self.onSelectionChange?()
        }
        console.onTitleChange = { [weak self] title in
            guard let self, let index = self.consolePaneIndex(for: tabID) else { return }
            self.consolePanes[index].tabs.setTitle(title, for: tabID)
            if self.activeConsoleID == tabID { self.onSelectionChange?() }
        }
        showConsole(id: tabID)
        guard let id else { return }
        Task { [weak self, weak console] in
            guard let self else { return }
            do {
                _ = try await self.service.connection(for: id)
                guard let console, self.console(for: tabID) === console else { return }
                console.refreshSchema()
                if run { console.run(script: true) }
            } catch {
                if run, let console, self.console(for: tabID) === console { console.run(script: true) }
            }
        }
    }

    private func console(for id: UUID) -> ConsoleView? { consoles.first { consoleIDs[ObjectIdentifier($0)] == id } }

    private func consolePaneIndex(for id: UUID) -> Int? {
        consolePanes.firstIndex { $0.tabs.tabs.contains { $0.id == id } }
    }

    private var paneIndexForActiveConsole: Int {
        activeConsoleID.flatMap(consolePaneIndex(for:)) ?? activeConsolePane
    }

    private func showConsole(id: UUID) {
        guard let index = consolePaneIndex(for: id), let console = console(for: id) else { return }
        activeConsolePane = index
        consolePanes[index].tabs.select(id, notify: false)
        consolePanes[index].refreshVisibility()
        console.focusEditor()
        onSelectionChange?()
    }

    private func splitConsole(id: UUID, isVertical: Bool, move: Bool) {
        guard let source = consolePaneIndex(for: id), let console = console(for: id) else { return }
        let target = 1 - source
        let needsDividerPosition = consolePanes[1].isHidden || consoleSplit.isVertical != isVertical
        consoleSplit.isVertical = isVertical
        consolePanes[1].isHidden = false
        if move {
            consolePanes[source].remove(console, id: id)
            consolePanes[target].add(console, id: id)
            showConsole(id: id)
        } else {
            // Duplicate the SQL as a scratch console. Explicit execution is still required.
            addConsoleTab(connection: console.connectionID, database: console.database, sql: console.sqlText,
                          file: nil, run: false, inPane: target)
        }
        if needsDividerPosition {
            consoleSplit.adjustSubviews()
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.consolePanes[1].isHidden else { return }
                self.consoleSplit.layoutSubtreeIfNeeded()
                let bounds = self.consoleSplit.bounds
                self.consoleSplit.setPosition((self.consoleSplit.isVertical ? bounds.width : bounds.height) / 2, ofDividerAt: 0)
            }
        }
    }

    private func closeConsole(id: UUID) {
        guard let index = consolePaneIndex(for: id), let c = console(for: id) else { return }
        let wasActive = activeConsoleID == id
        c.saveNow()
        defer { rememberOpenConsoles() }
        consolePanes[index].remove(c, id: id)
        consoles.removeAll { $0 === c }
        consoleIDs[ObjectIdentifier(c)] = nil
        if consolePanes[1].tabs.tabs.isEmpty {
            consolePanes[1].isHidden = true
            activeConsolePane = 0
            consoleSplit.adjustSubviews()
        }
        if wasActive, let next = consolePanes[index].tabs.selectedID ?? consolePanes[1 - index].tabs.selectedID {
            showConsole(id: next)
        } else {
            onSelectionChange?()
        }
    }

    // MARK: Tree delegate

    func tree(_ tree: ConnectionTreeView, openConsoleFor connection: UUID, database: String?, sql: String?, run: Bool) {
        openConsole(connection: connection, database: database, sql: sql, run: run)
    }
    func tree(_ tree: ConnectionTreeView, openConsoleFile file: ConsoleFile) { openConsoleFile(file) }
    func tree(_ tree: ConnectionTreeView, didRename file: ConsoleFile, to newFile: ConsoleFile) {
        consoles.first { $0.consoleFile?.url == file.url }?.renamed(to: newFile)
        rememberOpenConsoles()
        refreshConsolesList()
    }
    func tree(_ tree: ConnectionTreeView, didDelete file: ConsoleFile) {
        if let c = consoles.first(where: { $0.consoleFile?.url == file.url }), let tab = consoleIDs[ObjectIdentifier(c)] {
            c.detachWithoutSaving()
            closeConsole(id: tab)
        }
        refreshConsolesList()
    }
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
        let alert = NSAlert()
        alert.messageText = "Delete connection \"\(cfg.name)\"?"
        alert.informativeText = "The saved password is removed from the Keychain."
        alert.addButton(withTitle: "Delete"); alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            await service.disconnect(connection)
            store.remove(id: connection)
        }
    }
    func treeConnectionLoaded(_ id: UUID) {
        consoles.filter { $0.connectionID == id }.forEach { $0.refreshSchema() }
    }

    private func storeChanged() {
        tree.reload()
        refreshConsolesList()
        for c in consoles { c.reloadConnections() }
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


@MainActor
private final class ConsolePane: ThemedView {
    let tabs = ConsoleTabBar()
    private let host = ThemedView()
    private let emptyLabel = NSTextField(labelWithString: "No console open.\nDouble-click a table or choose New Query Console.")
    private var views: [UUID: ConsoleView] = [:]

    init() {
        super.init(frame: .zero)
        fill = { $0.editor }
        host.fill = { $0.editor }
        host.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.alignment = .center
        emptyLabel.textColor = DBChrome.secondary
        emptyLabel.font = UI.Font.ui(UI.Font.base)
        emptyLabel.maximumNumberOfLines = 3
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(emptyLabel)
        addSubview(tabs)
        addSubview(host)
        NSLayoutConstraint.activate([
            tabs.topAnchor.constraint(equalTo: topAnchor), tabs.leadingAnchor.constraint(equalTo: leadingAnchor),
            tabs.trailingAnchor.constraint(equalTo: trailingAnchor),
            host.topAnchor.constraint(equalTo: tabs.bottomAnchor), host.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.trailingAnchor.constraint(equalTo: trailingAnchor), host.bottomAnchor.constraint(equalTo: bottomAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: host.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: host.centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func add(_ console: ConsoleView, id: UUID) {
        views[id] = console
        console.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(console)
        NSLayoutConstraint.activate([
            console.topAnchor.constraint(equalTo: host.topAnchor), console.bottomAnchor.constraint(equalTo: host.bottomAnchor),
            console.leadingAnchor.constraint(equalTo: host.leadingAnchor), console.trailingAnchor.constraint(equalTo: host.trailingAnchor),
        ])
        tabs.add(.init(id: id, title: console.title))
        refreshVisibility()
    }

    func remove(_ console: ConsoleView, id: UUID) {
        console.removeFromSuperview()
        views[id] = nil
        tabs.remove(id)
        refreshVisibility()
    }

    func refreshVisibility() {
        for (id, console) in views { console.isHidden = id != tabs.selectedID }
        emptyLabel.isHidden = !views.isEmpty
    }
}
