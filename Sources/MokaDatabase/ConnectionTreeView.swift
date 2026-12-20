import AppKit
import MokaCore

@MainActor
final class DBNode: NSObject {
    enum Kind {
        case connection(UUID)
        case database(UUID, String)
        case table(UUID, String, TableInfo)
        case column(UUID, String, String, ColumnInfo)
        case consoles(UUID)
        case consoleFile(ConsoleFile)
        case info(String)
    }
    let kind: Kind
    var children: [DBNode] = []
    var loaded = false
    var loading = false
    weak var parent: DBNode?
    var totalSchemas: Int?
    init(_ kind: Kind) { self.kind = kind }

    var name: String {
        switch kind {
        case .connection: return ""
        case .database(_, let d): return d
        case .table(_, _, let t): return t.name
        case .column(_, _, _, let c): return c.name
        case .consoles: return "Query Consoles"
        case .consoleFile(let f): return f.name
        case .info(let s): return s
        }
    }

    var connectionID: UUID? {
        switch kind {
        case .connection(let id), .database(let id, _), .table(let id, _, _), .column(let id, _, _, _), .consoles(let id): return id
        case .consoleFile(let f): return f.connectionID
        case .info: return nil
        }
    }
    var isExpandable: Bool {
        switch kind {
        case .connection, .database, .table, .consoles: return true
        default: return false
        }
    }
}

@MainActor
protocol ConnectionTreeDelegate: AnyObject {
    func tree(_ tree: ConnectionTreeView, openConsoleFor connection: UUID, database: String?, sql: String?, run: Bool)
    func tree(_ tree: ConnectionTreeView, edit connection: UUID)
    func tree(_ tree: ConnectionTreeView, duplicate connection: UUID)
    func tree(_ tree: ConnectionTreeView, delete connection: UUID)
    func tree(_ tree: ConnectionTreeView, openConsoleFile file: ConsoleFile)
    func tree(_ tree: ConnectionTreeView, didRename file: ConsoleFile, to newFile: ConsoleFile)
    func tree(_ tree: ConnectionTreeView, didDelete file: ConsoleFile)
    func treeConnectionLoaded(_ id: UUID)
}

@MainActor
final class ConnectionTreeView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
    private let service: DatabaseService
    private let outline = NSOutlineView()
    private let scroll = NSScrollView()
    private var roots: [DBNode] = []
    weak var delegate: ConnectionTreeDelegate?
    /// Persistent query consoles shown under each connection.
    var consoleFiles: ConsoleFileStore?
    /// Called after a console was renamed or deleted on disk (the Consoles list reloads).
    var onConsolesChanged: (() -> Void)?

    private func consolesNode(for id: UUID) -> DBNode? {
        guard let files = consoleFiles?.list(connection: id), !files.isEmpty else { return nil }
        let n = DBNode(.consoles(id))
        n.children = files.map { let c = DBNode(.consoleFile($0)); c.parent = n; return c }
        n.loaded = true
        return n
    }

    /// Re-reads the console list of a connection (after create / rename / delete).
    func reloadConsoles(for id: UUID) {
        guard let conn = roots.first(where: { $0.connectionID == id }), conn.loaded else { return }
        let wasExpanded = conn.children.first.map { outline.isItemExpanded($0) } ?? true
        conn.children.removeAll { if case .consoles = $0.kind { return true }; return false }
        if let cn = consolesNode(for: id) { cn.parent = conn; conn.children.insert(cn, at: 0) }
        outline.reloadItem(conn, reloadChildren: true)
        if wasExpanded, let first = conn.children.first, case .consoles = first.kind { outline.expandItem(first) }
    }

    init(service: DatabaseService) {
        self.service = service
        super.init(frame: .zero)
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        outline.addTableColumn(col)
        outline.outlineTableColumn = col
        outline.headerView = nil
        outline.dataSource = self
        outline.delegate = self
        UIStyle.styleTable(outline)
        outline.rowSizeStyle = .custom
        outline.indentationPerLevel = 14
        outline.floatsGroupRows = false
        scroll.drawsBackground = false
        outline.target = self
        outline.doubleAction = #selector(doubleClicked)
        let menu = NSMenu(); menu.delegate = self
        outline.menu = menu
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        reload()
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Row text colours are resolved per appearance, so a theme flip only needs the rows redrawn.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        guard outline.numberOfRows > 0 else { return }
        outline.reloadData(forRowIndexes: IndexSet(0..<outline.numberOfRows), columnIndexes: IndexSet(integer: 0))
    }
    /// The row glyphs are template images (Folio line icons where one exists), tinted per row; for tests.
    func rowImageForTesting(row: Int) -> NSImageView? {
        (outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView)?.imageView
    }

    // MARK: Data

    var selectedConnectionID: UUID? {
        let row = outline.selectedRow
        return row >= 0 ? (outline.item(atRow: row) as? DBNode)?.connectionID : nil
    }
    func expandRoots() { for r in roots { outline.expandItem(r) } }
    func collapseAll() { for r in roots { outline.collapseItem(r, collapseChildren: true) } }

    func reload() {
        let expanded = Set(roots.filter { outline.isItemExpanded($0) }.compactMap { $0.connectionID })
        let old = Dictionary(roots.compactMap { n in n.connectionID.map { ($0, n) } }, uniquingKeysWith: { a, _ in a })
        roots = service.store.connections.map { cfg in old[cfg.id] ?? DBNode(.connection(cfg.id)) }
        outline.reloadData()
        for r in roots where expanded.contains(r.connectionID!) { outline.expandItem(r) }
        updateEmptyState()
    }

    private lazy var emptyLabel: NSTextField = {
        let l = NSTextField(wrappingLabelWithString: "No data sources\nClick + to add one, or import from .env")
        l.alignment = .center
        l.textColor = .secondaryLabelColor
        l.font = UI.Font.ui(UI.Font.body)
        l.translatesAutoresizingMaskIntoConstraints = false
        addSubview(l)
        NSLayoutConstraint.activate([l.centerXAnchor.constraint(equalTo: centerXAnchor), l.topAnchor.constraint(equalTo: topAnchor, constant: 40),
                                     l.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -24)])
        return l
    }()

    private func updateEmptyState() { emptyLabel.isHidden = !roots.isEmpty }

    func connectionStateChanged(_ id: UUID) {
        guard let node = roots.first(where: { $0.connectionID == id }) else { return }
        if !service.isConnected(id) { node.children = []; node.loaded = false; node.loading = false; outline.collapseItem(node) }
        outline.reloadItem(node, reloadChildren: true)
    }

    func refreshSelection() {
        let row = outline.selectedRow
        let node = row >= 0 ? outline.item(atRow: row) as? DBNode : nil
        var target = node
        while let t = target, !t.isExpandable { target = t.parent }
        guard let t = target ?? roots.first else { return }
        resetNode(t)
    }

    private func resetNode(_ n: DBNode) {
        if case .connection(let id) = n.kind { service.schema(for: id).clear() }
        n.loaded = false; n.children = []
        outline.reloadItem(n, reloadChildren: true)
        if outline.isItemExpanded(n) { load(n) }
    }

    private func load(_ node: DBNode) {
        guard !node.loaded, !node.loading, let id = node.connectionID else { return }
        node.loading = true
        node.children = [DBNode(.info("Loading…"))]
        // Saved consoles are local: list them right away, without waiting for the server.
        if case .connection(let cid) = node.kind, let cn = consolesNode(for: cid) { cn.parent = node; node.children.insert(cn, at: 0) }
        outline.reloadItem(node, reloadChildren: true)
        Task { [weak self] in
            guard let self else { return }
            var kids: [DBNode] = []
            var used: DatabaseConnection?
            do {
                let conn = try await self.service.connection(for: id)
                used = conn
                let schema = self.service.schema(for: id)
                switch node.kind {
                case .connection:
                    let dbs = try await conn.databases()
                    schema.setDatabases(dbs)
                    node.totalSchemas = dbs.count
                    let cfg = self.service.store.connection(id: id)
                    kids = dbs.filter { cfg?.showsSchema($0) ?? true }.map { DBNode(.database(id, $0)) }
                    if kids.isEmpty && !dbs.isEmpty { kids = [DBNode(.info("All schemas hidden — right-click › Schemas…"))] }
                    if let cn = self.consolesNode(for: id) { kids.insert(cn, at: 0) }
                case .database(_, let db):
                    let ts = try await conn.tables(in: db)
                    schema.setTables(ts, in: db)
                    kids = ts.map { DBNode(.table(id, db, $0)) }
                case .table(_, let db, let t):
                    let cs = try await conn.columns(of: t.name, in: db)
                    schema.setColumns(cs, of: t.name, in: db)
                    kids = cs.map { DBNode(.column(id, db, t.name, $0)) }
                default: break
                }
                if kids.isEmpty { kids = [DBNode(.info("(empty)"))] }
                node.loaded = true
            } catch {
                if let dead = used, DatabaseClient.isConnectionLost(error) { await self.service.markDead(id, ifCurrent: dead) }
                kids = [DBNode(.info("Error: \(error.localizedDescription)"))]
                // Consoles are local files: still reachable when the server is down.
                if case .connection(let cid) = node.kind, let cn = self.consolesNode(for: cid) { kids.insert(cn, at: 0) }
            }
            node.loading = false
            kids.forEach { $0.parent = node }
            node.children = kids
            self.outline.reloadItem(node, reloadChildren: true)
            if !self.outline.isItemExpanded(node) { self.outline.expandItem(node) }
            if case .connection(let cid) = node.kind { self.delegate?.treeConnectionLoaded(cid) }
        }
    }

    // MARK: Outline

    /// Speed search: filters schemas and tables by name (case-insensitive) in the loaded tree.
    var filterText = "" {
        didSet {
            guard filterText != oldValue else { return }
            outline.reloadData()
            if !filterText.isEmpty { for r in roots { outline.expandItem(r, expandChildren: false) }; expandMatches() }
        }
    }

    private func matches(_ n: DBNode) -> Bool {
        guard !filterText.isEmpty else { return true }
        switch n.kind {
        case .database:
            return n.name.localizedCaseInsensitiveContains(filterText) || n.children.contains { matches($0) }
        case .table: return n.name.localizedCaseInsensitiveContains(filterText)
        default: return true
        }
    }

    private func visibleChildren(_ n: DBNode) -> [DBNode] {
        guard !filterText.isEmpty else { return n.children }
        if case .database = n.kind, n.name.localizedCaseInsensitiveContains(filterText) { return n.children }
        return n.children.filter { matches($0) }
    }

    private func expandMatches() {
        for r in roots { for d in visibleChildren(r) where d.loaded && d.children.contains(where: { matches($0) }) { outline.expandItem(d) } }
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let n = item as? DBNode else { return roots.count }
        return visibleChildren(n).count
    }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let n = item as? DBNode else { return roots[index] }
        return visibleChildren(n)[index]
    }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? DBNode)?.isExpandable ?? false }

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { FlatRowView() }
    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat { 24 }

    func outlineViewItemWillExpand(_ notification: Notification) {
        guard let n = notification.userInfo?["NSObject"] as? DBNode else { return }
        load(n)
    }

    static func colorFor(_ name: String?) -> NSColor? {
        switch name {
        case "red": return .systemRed
        case "orange": return .systemOrange
        case "yellow": return .systemYellow
        case "green": return .systemGreen
        case "blue": return .systemBlue
        case "purple": return .systemPurple
        case "gray": return .systemGray
        default: return nil
        }
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let n = item as? DBNode else { return nil }
        let id = NSUserInterfaceItemIdentifier("cellv")
        let cell: NSTableCellView
        if let c = outlineView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView { cell = c }
        else {
            cell = NSTableCellView(); cell.identifier = id
            let img = NSImageView(); img.translatesAutoresizingMaskIntoConstraints = false
            let tf = NSTextField(labelWithString: ""); tf.translatesAutoresizingMaskIntoConstraints = false
            tf.lineBreakMode = .byTruncatingTail
            tf.font = UI.Font.ui(13)
            cell.addSubview(img); cell.addSubview(tf)
            cell.imageView = img; cell.textField = tf
            NSLayoutConstraint.activate([
                img.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                img.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                img.widthAnchor.constraint(equalToConstant: 16),
                tf.leadingAnchor.constraint(equalTo: img.trailingAnchor, constant: 4),
                tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
        }
        var title = "", sub: String? = nil
        var image: NSImage?
        var dot: NSColor?
        var tint: NSColor? = DBChrome.secondary
        /// A template glyph (Folio line icon where one exists); the image view tints it.
        func symbol(_ name: String, _ color: NSColor) -> NSImage? {
            tint = color
            return FolioIconButton.glyph(name, size: 13)
        }
        var mono = false
        switch n.kind {
        case .connection(let cid):
            let cfg = service.store.connection(id: cid)
            title = cfg?.name ?? "?"
            let tech = cfg.map { DataSourceTechnology.forKind($0.kind) } ?? .mysql
            image = tech.icon(size: 16, connected: service.isConnected(cid)); tint = nil
            dot = ConnectionTreeView.colorFor(cfg?.color)
            if cfg?.readOnly == true { sub = "read-only" }
            if let f = cfg?.schemaFilter, let total = n.totalSchemas {
                sub = [sub, "\(f.count) of \(total) schemas"].compactMap { $0 }.joined(separator: " · ")
            }
        case .database(_, let db):
            title = db
            image = symbol("cylinder", DBChrome.secondary); mono = true
        case .table(_, _, let t):
            title = t.name
            image = t.kind == .view ? symbol("eye", DBChrome.secondary) : symbol("tablecells", DBChrome.secondary); mono = true
            if let r = t.rowsEstimate, t.kind == .table { sub = "~\(r)" }
        case .column(_, _, _, let c):
            title = c.name
            image = c.key == "PRI" ? symbol("key", DBChrome.gold) : symbol("list.bullet", DBChrome.secondary)
            sub = c.type; mono = true
        case .consoles: title = "Query Consoles"; image = symbol("folder", DBChrome.secondary); sub = "\(n.children.count)"
        case .consoleFile(let f):
            title = f.name
            image = symbol("terminal", DBChrome.secondary)
            sub = f.database
        case .info(let s): title = s; image = symbol("info.circle", DBChrome.secondary)
        }
        let attr = NSMutableAttributedString()
        if let dot { attr.append(NSAttributedString(string: "● ", attributes: [.foregroundColor: dot, .font: UI.Font.ui(13)])) }
        let isInfo: Bool = { if case .info = n.kind { return true }; return false }()
        // Connection and console names in Instrument Sans; schema, table and column names (SQL names) in IBM Plex Mono.
        let titleFont = mono ? UI.Font.monoUI(12.5) : UI.Font.ui(13, dot != nil ? .medium : .regular)
        attr.append(NSAttributedString(string: title, attributes: [.foregroundColor: isInfo ? DBChrome.secondary : DBChrome.text, .font: titleFont]))
        if let sub { attr.append(NSAttributedString(string: "  \(sub)", attributes: [.foregroundColor: DBChrome.dynamic { $0.mutedText }, .font: UI.Font.monoUI(11)])) }
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        attr.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: attr.length))
        cell.textField?.attributedStringValue = attr
        cell.textField?.maximumNumberOfLines = 1
        cell.textField?.cell?.wraps = false
        cell.textField?.cell?.truncatesLastVisibleLine = true
        cell.toolTip = title
        cell.imageView?.image = image
        cell.imageView?.contentTintColor = tint
        return cell
    }

    // MARK: Actions

    private func clickedNode() -> DBNode? {
        let r = outline.clickedRow >= 0 ? outline.clickedRow : outline.selectedRow
        return r >= 0 ? outline.item(atRow: r) as? DBNode : nil
    }

    @objc private func doubleClicked() {
        guard let n = clickedNode() else { return }
        switch n.kind {
        case .table: openTableData(n)
        case .consoleFile(let f): delegate?.tree(self, openConsoleFile: f)
        case .connection, .database, .consoles:
            if outline.isItemExpanded(n) { outline.collapseItem(n) } else { outline.expandItem(n) }
        default: break
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let n = clickedNode() else { return }
        func add(_ t: String, _ a: Selector) { let i = NSMenuItem(title: t, action: a, keyEquivalent: ""); i.target = self; i.representedObject = n; menu.addItem(i) }
        switch n.kind {
        case .connection(let id):
            if service.isConnected(id) { add("Disconnect", #selector(disconnectAction(_:))) } else { add("Connect", #selector(connectAction(_:))) }
            add("Refresh", #selector(refreshAction(_:)))
            menu.addItem(.separator())
            add("New Console", #selector(newConsole(_:)))
            add("Schemas…", #selector(schemasAction(_:)))
            menu.addItem(.separator())
            add("Edit…", #selector(editAction(_:)))
            add("Duplicate", #selector(duplicateAction(_:)))
            add("Delete", #selector(deleteAction(_:)))
        case .database:
            add("New Console", #selector(newConsole(_:)))
            add("Refresh", #selector(refreshAction(_:)))
            add("Hide Schema", #selector(hideSchemaAction(_:)))
            add("Schemas…", #selector(schemasAction(_:)))
            menu.addItem(.separator())
            add("Copy Name", #selector(copyName(_:)))
        case .table:
            add("Open Table Data", #selector(openTableDataAction(_:)))
            add("Show DDL", #selector(showDDL(_:)))
            add("New Console", #selector(newConsole(_:)))
            menu.addItem(.separator())
            add("Refresh", #selector(refreshAction(_:)))
            add("Copy Name", #selector(copyName(_:)))
        case .column:
            add("Copy Name", #selector(copyName(_:)))
        case .consoles:
            add("New Console", #selector(newConsole(_:)))
        case .consoleFile:
            add("Open", #selector(openConsoleFileAction(_:)))
            add("Rename…", #selector(renameConsoleAction(_:)))
            add("Reveal in Finder", #selector(revealConsoleAction(_:)))
            menu.addItem(.separator())
            add("Delete", #selector(deleteConsoleAction(_:)))
        case .info: break
        }
    }

    private func node(_ s: Any?) -> DBNode? { (s as? NSMenuItem)?.representedObject as? DBNode }

    @objc private func connectAction(_ s: Any?) {
        guard let n = node(s), let id = n.connectionID else { return }
        outline.expandItem(n)
        _ = id
    }
    @objc private func disconnectAction(_ s: Any?) {
        guard let id = node(s)?.connectionID else { return }
        Task { await service.disconnect(id) }
    }
    @objc private func refreshAction(_ s: Any?) { if let n = node(s) { resetNode(n) } }
    @objc private func editAction(_ s: Any?) { if let id = node(s)?.connectionID { delegate?.tree(self, edit: id) } }
    @objc private func duplicateAction(_ s: Any?) { if let id = node(s)?.connectionID { delegate?.tree(self, duplicate: id) } }
    @objc private func deleteAction(_ s: Any?) { if let id = node(s)?.connectionID { delegate?.tree(self, delete: id) } }

    // MARK: Console files

    @objc private func openConsoleFileAction(_ s: Any?) {
        if let n = node(s), case .consoleFile(let f) = n.kind { delegate?.tree(self, openConsoleFile: f) }
    }
    @objc private func revealConsoleAction(_ s: Any?) {
        if let n = node(s), case .consoleFile(let f) = n.kind { NSWorkspace.shared.activateFileViewerSelecting([f.url]) }
    }
    @objc private func renameConsoleAction(_ s: Any?) {
        if let n = node(s), case .consoleFile(let f) = n.kind { renameConsole(f) }
    }
    /// Asks for a new name and renames the console (also used by the Consoles list).
    func renameConsole(_ f: ConsoleFile) {
        guard let store = consoleFiles else { return }
        guard let r = FormPanel(title: "Rename console", fields: [.text("Name", initial: f.name)], confirm: "Rename").runModal() else { return }
        if let renamed = store.rename(f, to: r[0]) {
            delegate?.tree(self, didRename: f, to: renamed)
            reloadConsoles(for: f.connectionID)
            onConsolesChanged?()
        } else { NSSound.beep() }
    }
    @objc private func deleteConsoleAction(_ s: Any?) {
        if let n = node(s), case .consoleFile(let f) = n.kind { deleteConsole(f) }
    }
    /// Confirms and deletes the console (also used by the Consoles list).
    func deleteConsole(_ f: ConsoleFile) {
        guard consoleFiles != nil else { return }
        let a = NSAlert()
        a.messageText = "Delete console “\(f.name)”?"
        a.informativeText = "The query text is deleted."
        a.addButton(withTitle: "Delete"); a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        performDeleteConsole(f)
    }
    /// Deletes without asking: closes the open tab, removes the file, then refreshes the tree and the Consoles list.
    func performDeleteConsole(_ f: ConsoleFile) {
        guard let store = consoleFiles else { return }
        delegate?.tree(self, didDelete: f)
        store.delete(f)
        reloadConsoles(for: f.connectionID)
        onConsolesChanged?()
    }

    // MARK: Schema filter

    @objc private func schemasAction(_ s: Any?) { if let id = node(s)?.connectionID { chooseSchemas(for: id) } }

    @objc private func hideSchemaAction(_ s: Any?) {
        guard let n = node(s), case .database(let id, let db) = n.kind, var cfg = service.store.connection(id: id) else { return }
        let all = service.schema(for: id).databases
        var shown = cfg.schemaFilter ?? all
        shown.removeAll { $0 == db }
        cfg.schemaFilter = shown
        service.store.upsert(cfg)
        reloadConnection(id)
    }


    /// Opens the Schemas sheet (PhpStorm Data Source › Schemas): pick which schemas the tree shows.
    func chooseSchemas(for id: UUID) {
        guard let window, let cfg = service.store.connection(id: id) else { return }
        func show(_ dbs: [String]) {
            let sheet = SchemaFilterSheet(connectionName: cfg.name, schemas: dbs, selected: cfg.schemaFilter)
            sheet.onDone = { [weak self] selection in
                guard let self, var c = self.service.store.connection(id: id) else { return }
                c.schemaFilter = selection
                self.service.store.upsert(c)
                self.reloadConnection(id)
            }
            sheet.present(in: window)
        }
        // Use the schema list we already have; only go to the server when nothing is loaded yet.
        let cached = service.schema(for: id).databases
        if !cached.isEmpty { show(cached); return }
        Task { [weak self] in
            guard let self else { return }
            var used: DatabaseConnection?
            do {
                let conn = try await self.service.connection(for: id)
                used = conn
                let dbs = try await conn.databases()
                self.service.schema(for: id).setDatabases(dbs)
                show(dbs)
            } catch {
                if let dead = used, DatabaseClient.isConnectionLost(error) { await self.service.markDead(id, ifCurrent: dead) }
                let a = NSAlert(); a.messageText = "Can't load schemas"; a.informativeText = error.localizedDescription
                a.beginSheetModal(for: window, completionHandler: nil)
            }
        }
    }

    private func reloadConnection(_ id: UUID) {
        guard let n = roots.first(where: { $0.connectionID == id }) else { return }
        resetNode(n)
        outline.expandItem(n)
    }

    @objc private func newConsole(_ s: Any?) {
        guard let n = node(s), let id = n.connectionID else { return }
        var db: String?
        switch n.kind { case .database(_, let d), .table(_, let d, _): db = d; default: break }
        delegate?.tree(self, openConsoleFor: id, database: db, sql: nil, run: false)
    }
    @objc private func openTableDataAction(_ s: Any?) { if let n = node(s) { openTableData(n) } }
    private func openTableData(_ n: DBNode) {
        guard case .table(let id, let db, let t) = n.kind else { return }
        delegate?.tree(self, openConsoleFor: id, database: db, sql: "SELECT * FROM \(db.sqlIdent).\(t.name.sqlIdent) LIMIT 200", run: true)
    }
    @objc private func showDDL(_ s: Any?) { if let n = node(s) { openDDL(n) } }
    private func openDDL(_ n: DBNode) {
        guard case .table(let id, let db, let t) = n.kind else { return }
        delegate?.tree(self, openConsoleFor: id, database: db, sql: "SHOW CREATE TABLE \(db.sqlIdent).\(t.name.sqlIdent)", run: true)
    }
    /// The selected table, or the table of a selected column.
    var selectedTable: DBNode? {
        let row = outline.selectedRow
        var n = row >= 0 ? outline.item(atRow: row) as? DBNode : nil
        while let c = n {
            if case .table = c.kind { return c }
            n = c.parent
        }
        return nil
    }
    /// Shows the DDL of the selected table (the panel's toolbar button).
    func showSelectedDDL() { if let t = selectedTable { openDDL(t) } }
    var onSelectionChange: (() -> Void)?
    func outlineViewSelectionDidChange(_ notification: Notification) { onSelectionChange?() }
    @objc private func copyName(_ s: Any?) {
        guard let n = node(s) else { return }
        let name: String
        switch n.kind {
        case .connection(let id): name = service.store.connection(id: id)?.name ?? ""
        case .database(_, let d): name = d
        case .table(_, _, let t): name = t.name
        case .column(_, _, _, let c): name = c.name
        case .consoles, .consoleFile, .info: name = n.name
        }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(name, forType: .string)
    }
}

extension ConnectionTreeDelegate {
    func treeConnectionLoaded(_ id: UUID) {}
}
