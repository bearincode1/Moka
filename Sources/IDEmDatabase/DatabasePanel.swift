import AppKit
import SwiftUI
import IDEmCore

/// The "Database" tool window: connections tree on the left, SQL consoles on the right.
@MainActor
public final class DatabasePanel: NSView, ConnectionTreeDelegate {
    private let store: ConnectionStore
    private let projectRoot: String?
    private var settings: AppSettings
    private let service: DatabaseService
    private let tree: ConnectionTreeView
    private let tabBar = ConsoleTabBar()
    private let consoleHost = ThemedView()
    private let emptyLabel = NSTextField(labelWithString: "No console open.\nDouble-click a table or choose New Query Console.")
    private let split = ThemedSplitView()
    private var consoles: [ConsoleView] = []
    private var consoleIDs: [ObjectIdentifier: UUID] = [:]
    private var editorWindow: NSWindow?
    private var chooserWindow: NSWindow?
    private var observerToken: UUID?

    private lazy var plusButton = ToolbarIconButton(symbol: "plus", tip: "New", target: self, action: #selector(showAddMenu(_:)))
    private lazy var refreshButton = ToolbarIconButton(symbol: "arrow.clockwise", tip: "Refresh", target: self, action: #selector(refreshTree))
    private lazy var disconnectButton = ToolbarIconButton(symbol: "bolt.slash", tip: "Disconnect", target: self, action: #selector(disconnectSelected))
    private lazy var consoleButton = ToolbarIconButton(symbol: "terminal", tip: "New Query Console", target: self, action: #selector(newConsoleAction))
    private lazy var windowButton = ToolbarIconButton(symbol: "macwindow", tip: "Open in New Window", target: self, action: #selector(openInNewWindowAction))
    private lazy var collapseButton = ToolbarIconButton(symbol: "rectangle.compress.vertical", tip: "Collapse All", target: self, action: #selector(collapseAll))

    /// Shown as the "Open in New Window" toolbar button; hidden while nil.
    public var onOpenInNewWindow: (() -> Void)? { didSet { windowButton.isHidden = onOpenInNewWindow == nil } }
    /// Width of the connections tree when the panel is laid out side by side.
    public var sidebarWidth: CGFloat = 240

    public init(store: ConnectionStore, projectRoot: String?, settings: AppSettings) {
        self.store = store
        self.projectRoot = projectRoot
        self.settings = settings
        self.service = DatabaseService(store: store)
        self.tree = ConnectionTreeView(service: service)
        super.init(frame: .zero)
        tree.delegate = self
        service.onStateChange = { [weak self] id in
            self?.tree.connectionStateChanged(id)
        }
        observerToken = store.addObserver { [weak self] in
            DispatchQueue.main.async { self?.storeChanged() }
        }
        buildLayout()
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Layout

    private func buildLayout() {
        let toolbar = NSStackView()
        toolbar.orientation = .horizontal
        toolbar.spacing = 2
        toolbar.edgeInsets = NSEdgeInsets(top: 3, left: 6, bottom: 3, right: 6)
        let spacer = NSView(); spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        for v in [plusButton, refreshButton, disconnectButton, consoleButton, collapseButton, spacer, windowButton] as [NSView] { toolbar.addArrangedSubview(v) }
        windowButton.isHidden = true
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        let toolbarBox = ThemedView()
        toolbarBox.bottomBorder = true
        toolbarBox.translatesAutoresizingMaskIntoConstraints = false
        toolbarBox.addSubview(toolbar)

        let left = ThemedView()
        left.fill = { $0.panel }
        tree.translatesAutoresizingMaskIntoConstraints = false
        left.addSubview(toolbarBox); left.addSubview(tree)
        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: toolbarBox.topAnchor), toolbar.bottomAnchor.constraint(equalTo: toolbarBox.bottomAnchor),
            toolbar.leadingAnchor.constraint(equalTo: toolbarBox.leadingAnchor), toolbar.trailingAnchor.constraint(equalTo: toolbarBox.trailingAnchor),
            toolbarBox.topAnchor.constraint(equalTo: left.topAnchor), toolbarBox.leadingAnchor.constraint(equalTo: left.leadingAnchor),
            toolbarBox.trailingAnchor.constraint(equalTo: left.trailingAnchor),
            tree.topAnchor.constraint(equalTo: toolbarBox.bottomAnchor, constant: 2), tree.leadingAnchor.constraint(equalTo: left.leadingAnchor),
            tree.trailingAnchor.constraint(equalTo: left.trailingAnchor), tree.bottomAnchor.constraint(equalTo: left.bottomAnchor),
        ])
        let lw = left.widthAnchor.constraint(greaterThanOrEqualToConstant: 180); lw.priority = .defaultHigh; lw.isActive = true

        let right = ThemedView()
        right.fill = { $0.editor }
        tabBar.onSelect = { [weak self] id in self?.showConsole(id: id) }
        tabBar.onClose = { [weak self] id in self?.closeConsole(id: id) }
        consoleHost.fill = { $0.editor }
        consoleHost.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.alignment = .center
        emptyLabel.textColor = DBChrome.secondary
        emptyLabel.font = .systemFont(ofSize: 13)
        emptyLabel.maximumNumberOfLines = 3
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        consoleHost.addSubview(emptyLabel)
        right.addSubview(tabBar); right.addSubview(consoleHost)
        NSLayoutConstraint.activate([
            tabBar.topAnchor.constraint(equalTo: right.topAnchor), tabBar.leadingAnchor.constraint(equalTo: right.leadingAnchor),
            tabBar.trailingAnchor.constraint(equalTo: right.trailingAnchor),
            consoleHost.topAnchor.constraint(equalTo: tabBar.bottomAnchor), consoleHost.leadingAnchor.constraint(equalTo: right.leadingAnchor),
            consoleHost.trailingAnchor.constraint(equalTo: right.trailingAnchor), consoleHost.bottomAnchor.constraint(equalTo: right.bottomAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: consoleHost.centerXAnchor), emptyLabel.centerYAnchor.constraint(equalTo: consoleHost.centerYAnchor),
        ])
        let rw = right.widthAnchor.constraint(greaterThanOrEqualToConstant: 320); rw.priority = .defaultHigh; rw.isActive = true

        split.isVertical = true
        split.translatesAutoresizingMaskIntoConstraints = false
        split.addArrangedSubview(left)
        split.addArrangedSubview(right)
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
            split.adjustSubviews()
            didPosition = true
            if wantVertical { split.setPosition(sidebarWidth, ofDividerAt: 0) } else { split.setPosition(max(160, bounds.height * 0.38), ofDividerAt: 0) }
        }
    }
    private var didPosition = false

    // MARK: Public API

    public func apply(settings: AppSettings) {
        self.settings = settings
        consoles.forEach { $0.applySettings(settings) }
    }

    public func shutdown() async {
        if let t = observerToken { store.removeObserver(t); observerToken = nil }
        for c in consoles { c.removeFromSuperview() }
        await service.shutdown()
    }

    // MARK: Toolbar actions

    @objc private func showAddMenu(_ sender: NSButton) {
        let menu = NSMenu()
        func add(_ t: String, _ a: Selector) { let i = NSMenuItem(title: t, action: a, keyEquivalent: ""); i.target = self; menu.addItem(i) }
        add("Data Source…", #selector(newDataSource))
        add("Import from .env", #selector(importEnv))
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

    @objc private func refreshTree() { tree.refreshSelection() }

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
        let console = ConsoleView(service: service, settings: settings, connectionID: id, database: database, initialSQL: sql ?? "")
        let tabID = UUID()
        console.translatesAutoresizingMaskIntoConstraints = false
        consoleHost.addSubview(console)
        NSLayoutConstraint.activate([
            console.topAnchor.constraint(equalTo: consoleHost.topAnchor), console.bottomAnchor.constraint(equalTo: consoleHost.bottomAnchor),
            console.leadingAnchor.constraint(equalTo: consoleHost.leadingAnchor), console.trailingAnchor.constraint(equalTo: consoleHost.trailingAnchor),
        ])
        consoles.append(console)
        consoleIDs[ObjectIdentifier(console)] = tabID
        tabBar.add(.init(id: tabID, title: console.title))
        console.onTitleChange = { [weak self] t in self?.tabBar.setTitle(t, for: tabID) }
        showConsole(id: tabID)
        Task {
            do {
                _ = try await service.connection(for: id)
                console.refreshSchema()
                if run { console.run(script: true) } else { console.focusEditor() }
            } catch {
                if run { console.run(script: true) } // surfaces the error in the status line
            }
        }
    }

    private func console(for id: UUID) -> ConsoleView? { consoles.first { consoleIDs[ObjectIdentifier($0)] == id } }

    private func showConsole(id: UUID) {
        tabBar.select(id, notify: false)
        for c in consoles { c.isHidden = consoleIDs[ObjectIdentifier(c)] != id }
        emptyLabel.isHidden = !consoles.isEmpty
        if let c = console(for: id) { c.focusEditor() }
    }

    private func closeConsole(id: UUID) {
        guard let c = console(for: id) else { return }
        c.removeFromSuperview()
        consoles.removeAll { $0 === c }
        consoleIDs[ObjectIdentifier(c)] = nil
        tabBar.remove(id)
        if let sel = tabBar.selectedID { showConsole(id: sel) } else { emptyLabel.isHidden = false }
    }

    // MARK: Tree delegate

    func tree(_ tree: ConnectionTreeView, openConsoleFor connection: UUID, database: String?, sql: String?, run: Bool) {
        openConsole(connection: connection, database: database, sql: sql, run: run)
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
            if model.passwordDidChange || isNew {
                if model.password.isEmpty { PasswordStore.delete(for: cfg.id) } else { PasswordStore.save(model.password, for: cfg.id) }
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
