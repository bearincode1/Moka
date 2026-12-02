import AppKit
import SwiftUI
import IDEmCore

/// The "Database" tool window: connections tree on the left, SQL consoles on the right.
@MainActor
public final class DatabasePanel: NSView, ConnectionTreeDelegate {
    private let store: ConnectionStore
    private let projectRoot: String
    private var settings: AppSettings
    private let service: DatabaseService
    private let tree: ConnectionTreeView
    private let tabs = NSTabView()
    private let split = NSSplitView()
    private var consoles: [ConsoleView] = []
    private var editorWindow: NSWindow?

    public init(store: ConnectionStore, projectRoot: String, settings: AppSettings) {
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
        store.onChange = { [weak self] in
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
        toolbar.edgeInsets = NSEdgeInsets(top: 2, left: 4, bottom: 2, right: 4)
        func button(_ symbol: String, _ tip: String, _ action: Selector) -> NSButton {
            let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip)!, target: self, action: action)
            b.bezelStyle = .texturedRounded; b.isBordered = false; b.toolTip = tip
            return b
        }
        let plus = NSButton(image: NSImage(systemSymbolName: "plus", accessibilityDescription: "Add")!, target: self, action: #selector(showAddMenu(_:)))
        plus.bezelStyle = .texturedRounded; plus.isBordered = false; plus.toolTip = "New connection"
        toolbar.addArrangedSubview(plus)
        toolbar.addArrangedSubview(button("arrow.clockwise", "Refresh", #selector(refreshTree)))
        toolbar.addArrangedSubview(button("bolt.slash", "Disconnect", #selector(disconnectSelected)))
        toolbar.addArrangedSubview(button("terminal", "New Console", #selector(newConsoleAction)))
        toolbar.addArrangedSubview(NSView())
        toolbar.translatesAutoresizingMaskIntoConstraints = false

        let left = NSView()
        tree.translatesAutoresizingMaskIntoConstraints = false
        left.addSubview(toolbar); left.addSubview(tree)
        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: left.topAnchor), toolbar.leadingAnchor.constraint(equalTo: left.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: left.trailingAnchor),
            tree.topAnchor.constraint(equalTo: toolbar.bottomAnchor), tree.leadingAnchor.constraint(equalTo: left.leadingAnchor),
            tree.trailingAnchor.constraint(equalTo: left.trailingAnchor), tree.bottomAnchor.constraint(equalTo: left.bottomAnchor),
        ])
        let lw = left.widthAnchor.constraint(greaterThanOrEqualToConstant: 180); lw.priority = .defaultHigh; lw.isActive = true

        let right = NSView()
        tabs.translatesAutoresizingMaskIntoConstraints = false
        let closeBtn = NSButton(image: NSImage(systemSymbolName: "xmark.circle", accessibilityDescription: "Close console")!, target: self, action: #selector(closeConsole))
        closeBtn.isBordered = false; closeBtn.toolTip = "Close console"
        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        right.addSubview(tabs); right.addSubview(closeBtn)
        NSLayoutConstraint.activate([
            tabs.topAnchor.constraint(equalTo: right.topAnchor), tabs.bottomAnchor.constraint(equalTo: right.bottomAnchor),
            tabs.leadingAnchor.constraint(equalTo: right.leadingAnchor), tabs.trailingAnchor.constraint(equalTo: right.trailingAnchor),
            closeBtn.topAnchor.constraint(equalTo: right.topAnchor, constant: 2), closeBtn.trailingAnchor.constraint(equalTo: right.trailingAnchor, constant: -6),
        ])
        let rw = right.widthAnchor.constraint(greaterThanOrEqualToConstant: 320); rw.priority = .defaultHigh; rw.isActive = true

        split.isVertical = true
        split.dividerStyle = .thin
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

    /// Side by side when wide (bottom dock); stacked tree-over-console when narrow (right dock, like PhpStorm).
    public override func layout() {
        super.layout()
        let wantVertical = bounds.width >= 700
        if split.isVertical != wantVertical || !didPosition, bounds.width > 0, bounds.height > 0 {
            split.isVertical = wantVertical
            split.adjustSubviews()
            didPosition = true
            if wantVertical { split.setPosition(240, ofDividerAt: 0) } else { split.setPosition(max(160, bounds.height * 0.38), ofDividerAt: 0) }
        }
    }
    private var didPosition = false

    // MARK: Public API

    public func apply(settings: AppSettings) {
        self.settings = settings
        consoles.forEach { $0.applySettings(settings) }
    }

    public func shutdown() async {
        for c in consoles { c.removeFromSuperview() }
        await service.shutdown()
    }

    // MARK: Toolbar actions

    @objc private func showAddMenu(_ sender: NSButton) {
        let menu = NSMenu()
        let items: [(String, Selector)] = [("New MySQL Connection…", #selector(newMySQL)), ("New ClickHouse Connection…", #selector(newClickHouse)),
                                           ("Import from .env", #selector(importEnv))]
        for (t, a) in items { let i = NSMenuItem(title: t, action: a, keyEquivalent: ""); i.target = self; menu.addItem(i) }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height), in: sender)
    }

    @objc private func newMySQL() { presentEditor(ConnectionConfig(name: "MySQL", kind: .mysql, host: "127.0.0.1", port: 3306, user: "root"), password: nil, isNew: true) }
    @objc private func newClickHouse() { presentEditor(ConnectionConfig(name: "ClickHouse", kind: .clickhouse, host: "127.0.0.1", port: 8123, user: "default"), password: nil, isNew: true) }

    @objc private func importEnv() {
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

    @objc private func closeConsole() {
        guard let item = tabs.selectedTabViewItem, let c = item.view as? ConsoleView else { return }
        tabs.removeTabViewItem(item)
        consoles.removeAll { $0 === c }
    }

    // MARK: Consoles

    /// Connections configured for this project.
    public var connectionIDs: [UUID] { store.connections.map(\.id) }

    /// Opens a SQL console for a connection, optionally pre-filled and executed.
    public func openConsole(connection id: UUID, database: String? = nil, sql: String? = nil, run: Bool = false) {
        let console = ConsoleView(service: service, settings: settings, connectionID: id, database: database, initialSQL: sql ?? "")
        let item = NSTabViewItem(identifier: UUID().uuidString)
        item.view = console
        item.label = console.title
        console.onTitleChange = { [weak item] t in item?.label = t }
        tabs.addTabViewItem(item)
        tabs.selectTabViewItem(item)
        consoles.append(console)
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

    private func presentEditor(_ config: ConnectionConfig, password: String?, isNew: Bool) {
        let model = ConnectionEditorModel(config: config, password: password)
        var hosting: NSHostingController<ConnectionEditorView>!
        let close: () -> Void = { [weak self] in
            if let w = self?.editorWindow, let parent = w.sheetParent { parent.endSheet(w) } else { self?.editorWindow?.close() }
            self?.editorWindow = nil
        }
        let view = ConnectionEditorView(model: model, onSave: { [weak self] in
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
        hosting = NSHostingController(rootView: view)
        let w = NSWindow(contentViewController: hosting)
        w.styleMask = [.titled]
        w.title = isNew ? "New Connection" : "Edit Connection"
        editorWindow = w
        if let parent = window { parent.beginSheet(w) } else { w.center(); w.makeKeyAndOrderFront(nil) }
    }
}
