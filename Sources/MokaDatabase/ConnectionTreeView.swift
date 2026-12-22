import AppKit
import MokaCore

@MainActor
final class DBNode: NSObject {
    enum Kind {
        case connection(UUID)
        case database(UUID, String)
        case table(UUID, String, TableInfo)
        case column(UUID, String, String, ColumnInfo)
        /// "Indexes" and the like; its children come with it.
        case folder(UUID, String, String)
        case index(UUID, String, IndexInfo)
        case foreignKey(UUID, String, ForeignKey)
        case trigger(UUID, String, TriggerInfo)
        case routine(UUID, String, RoutineInfo)
        case consoles(UUID)
        case consoleFile(ConsoleFile)
        case info(String)
    }
    let kind: Kind
    var children: [DBNode] = [] { didSet { filtered = nil; parent?.filtered = nil } }
    /// The children that match the search, and the search they match: the outline asks for them one by one.
    var filtered: (term: String, nodes: [DBNode])?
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
        case .folder(_, _, let n): return n
        case .index(_, _, let i): return i.name
        case .foreignKey(_, _, let k): return k.name
        case .trigger(_, _, let t): return t.name
        case .routine(_, _, let r): return r.name
        case .consoles: return "Query Consoles"
        case .consoleFile(let f): return f.name
        case .info(let s): return s
        }
    }

    var connectionID: UUID? {
        switch kind {
        case .connection(let id), .database(let id, _), .table(let id, _, _), .column(let id, _, _, _), .consoles(let id),
             .folder(let id, _, _), .index(let id, _, _), .foreignKey(let id, _, _), .trigger(let id, _, _), .routine(let id, _, _): return id
        case .consoleFile(let f): return f.connectionID
        case .info: return nil
        }
    }
    var isExpandable: Bool {
        switch kind {
        case .connection, .database, .table, .consoles, .folder: return true
        default: return false
        }
    }
    /// The schema of the node, if it is inside one.
    var database: String? {
        switch kind {
        case .database(_, let d), .table(_, let d, _), .column(_, let d, _, _), .folder(_, let d, _), .index(_, let d, _),
             .foreignKey(_, let d, _), .trigger(_, let d, _), .routine(_, let d, _): return d
        default: return nil
        }
    }

    /// A folder with its nodes, or nothing when there are none.
    static func folder(_ title: String, _ id: UUID, _ db: String, _ children: [DBNode]) -> [DBNode] {
        guard !children.isEmpty else { return [] }
        let n = DBNode(.folder(id, db, title))
        children.forEach { $0.parent = n }
        n.children = children
        n.loaded = true
        return [n]
    }
}

@MainActor
protocol ConnectionTreeDelegate: AnyObject {
    func tree(_ tree: ConnectionTreeView, openConsoleFor connection: UUID, database: String?, sql: String?, run: Bool)
    func tree(_ tree: ConnectionTreeView, openTable table: TableSource, condition: String?)
    func tree(_ tree: ConnectionTreeView, showDefinition source: DefinitionView.Source)
    func tree(_ tree: ConnectionTreeView, importInto table: TableSource)
    func tree(_ tree: ConnectionTreeView, edit connection: UUID)
    func tree(_ tree: ConnectionTreeView, duplicate connection: UUID)
    func tree(_ tree: ConnectionTreeView, delete connection: UUID)
    func tree(_ tree: ConnectionTreeView, disconnect connection: UUID)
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
    /// The schema of the selected row, if it has one.
    var selectedDatabase: String? {
        let row = outline.selectedRow
        return row >= 0 ? (outline.item(atRow: row) as? DBNode)?.database : nil
    }
    func selectConnectionForTesting(_ id: UUID) {
        guard let node = roots.first(where: { $0.connectionID == id }) else { return }
        outline.selectRowIndexes([outline.row(forItem: node)], byExtendingSelection: false)
    }
    /// The names in the rows on screen.
    var rowNamesForTesting: [String] { rowsForTesting.map(\.name) }
    private var rowsForTesting: [(name: String, node: DBNode)] {
        (0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) as? DBNode }.map { n in
            if case .connection(let id) = n.kind { return (service.store.connection(id: id)?.name ?? "", n) }
            return (n.name, n)
        }
    }
    private func rowForTesting(_ name: String) -> DBNode? { rowsForTesting.first { $0.name == name }?.node }
    func expandForTesting(_ name: String) { rowForTesting(name).map { outline.expandItem($0) } }
    func doubleClickForTesting(_ name: String) { selectForTesting(name); doubleClicked() }
    func menuForTesting(_ name: String) -> NSMenu { selectForTesting(name); let m = NSMenu(); menuNeedsUpdate(m); return m }
    private func selectForTesting(_ name: String) {
        if let n = rowForTesting(name) { outline.selectRowIndexes([outline.row(forItem: n)], byExtendingSelection: false) }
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

    private lazy var empty: EmptyState = {
        let e = EmptyState(symbol: "cylinder", title: "No data sources", hint: "Click + to add one, or import from .env")
        e.center(in: self, of: self)
        return e
    }()

    private func updateEmptyState() { empty.isHidden = !roots.isEmpty }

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

    /// The tables of a data source changed (a statement ran): what is open is read again and stays open.
    func schemaChanged(_ id: UUID) {
        guard let root = roots.first(where: { $0.connectionID == id }), root.loaded else { return }
        root.loaded = false
        guard outline.isItemExpanded(root) else { root.children = []; return }
        reopen = Set(openNames(in: root))
        load(root, keepShown: true)
    }
    /// Schemas and tables to open again when they are loaded.
    private var reopen: Set<String> = []
    private func openName(_ n: DBNode) -> String? {
        switch n.kind {
        case .database(let id, let d): return "\(id)\u{0}\(d)"
        case .table(let id, let d, let t): return "\(id)\u{0}\(d)\u{0}\(t.name)"
        default: return nil
        }
    }
    private func openNames(in n: DBNode) -> [String] {
        n.children.filter { outline.isItemExpanded($0) }.flatMap { [openName($0)].compactMap { $0 } + openNames(in: $0) }
    }

    private func resetNode(_ n: DBNode) {
        // Anything remembered about the data source may be what the user wants to see again.
        if let id = n.connectionID { service.schema(for: id).clear() }
        n.loaded = false; n.children = []
        outline.reloadItem(n, reloadChildren: true)
        if outline.isItemExpanded(n) { load(n) }
    }

    /// `keepShown`: what is on screen stays until the new children are here.
    private func load(_ node: DBNode, keepShown: Bool = false) {
        guard !node.loaded, !node.loading, let id = node.connectionID else { return }
        node.loading = true
        if !keepShown {
            node.children = [DBNode(.info("Loading…"))]
            // Saved consoles are local: list them right away, without waiting for the server.
            if case .connection(let cid) = node.kind, let cn = consolesNode(for: cid) { cn.parent = node; node.children.insert(cn, at: 0) }
            outline.reloadItem(node, reloadChildren: true)
        }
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
                    let details = try await schema.details(of: t.name, in: db, from: conn)
                    kids = details.columns.map { DBNode(.column(id, db, t.name, $0)) }
                    kids += DBNode.folder("Indexes", id, db, details.indexes.map { DBNode(.index(id, db, $0)) })
                    kids += DBNode.folder("Foreign Keys", id, db, details.foreignKeys.map { DBNode(.foreignKey(id, db, $0)) })
                    let triggers = ((try? await conn.triggers(in: db)) ?? []).filter { $0.table == t.name }
                    kids += DBNode.folder("Triggers", id, db, triggers.map { DBNode(.trigger(id, db, $0)) })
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
            for k in kids { if let name = self.openName(k), self.reopen.remove(name) != nil { self.outline.expandItem(k) } }
            if case .connection(let cid) = node.kind { self.delegate?.treeConnectionLoaded(cid) }
            if case .database(_, let db) = node.kind, node.loaded, let used { await self.addRoutines(to: node, id: id, database: db, from: used) }
        }
    }

    /// Procedures, functions and events go after the tables, which do not wait for them.
    private func addRoutines(to node: DBNode, id: UUID, database: String, from conn: DatabaseConnection) async {
        guard let all = try? await conn.routines(in: database), !all.isEmpty, node.loaded else { return }
        func nodes(_ kinds: [RoutineInfo.Kind]) -> [DBNode] { all.filter { kinds.contains($0.kind) }.map { DBNode(.routine(id, database, $0)) } }
        let folders = DBNode.folder("Routines", id, database, nodes([.procedure, .function])) + DBNode.folder("Events", id, database, nodes([.event]))
        folders.forEach { $0.parent = node }
        node.children = node.children.filter { if case .info = $0.kind { return false }; return true } + folders
        outline.reloadItem(node, reloadChildren: true)
    }

    // MARK: Outline

    /// Speed search: filters schemas and tables by name (case-insensitive) in the loaded tree.
    var filterText = "" {
        didSet {
            guard filterText != oldValue else { return }
            if oldValue.isEmpty { openBeforeFilter = openNodes(in: roots) }
            outline.reloadData()
            if filterText.isEmpty {
                // The outline forgets the rows that a search hid.
                openBeforeFilter.forEach { outline.expandItem($0) }
                openBeforeFilter = []
            } else { for r in roots { outline.expandItem(r, expandChildren: false) }; expandMatches() }
        }
    }
    /// What was open when the search began, parents first.
    private var openBeforeFilter: [DBNode] = []
    private func openNodes(in nodes: [DBNode]) -> [DBNode] {
        nodes.filter { outline.isItemExpanded($0) }.flatMap { [$0] + openNodes(in: $0.children) }
    }

    private func matches(_ n: DBNode) -> Bool {
        guard !filterText.isEmpty else { return true }
        switch n.kind {
        case .database:
            return n.name.localizedCaseInsensitiveContains(filterText) || n.children.contains { matches($0) }
        case .table, .routine: return n.name.localizedCaseInsensitiveContains(filterText)
        // The folders of a schema follow their routines; those of a table show with it.
        case .folder: return n.children.contains { matches($0) }
        default: return true
        }
    }

    private func visibleChildren(_ n: DBNode) -> [DBNode] {
        guard !filterText.isEmpty else { return n.children }
        if let f = n.filtered, f.term == filterText { return f.nodes }
        var nodes = n.children
        if case .database = n.kind, n.name.localizedCaseInsensitiveContains(filterText) {} else { nodes = nodes.filter { matches($0) } }
        n.filtered = (filterText, nodes)
        return nodes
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
        case "red": return DBChrome.poppy
        case "orange": return DBChrome.dynamic { $0.tangerine }
        case "yellow": return DBChrome.gold
        case "green": return DBChrome.green
        case "blue": return DBChrome.lagoon
        case "purple": return DBChrome.dynamic { $0.plum }
        case "gray": return DBChrome.secondary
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
        case .folder(_, _, let name): title = name; image = symbol("folder", DBChrome.secondary); sub = "\(n.children.count)"
        case .index(_, _, let i):
            title = i.name; mono = true
            image = symbol(i.name == "PRIMARY" ? "key" : "arrow.up.arrow.down", i.name == "PRIMARY" ? DBChrome.gold : DBChrome.secondary)
            sub = "(\(i.columns.joined(separator: ", ")))" + (i.unique && i.name != "PRIMARY" ? " unique" : "")
        case .foreignKey(_, _, let k):
            title = k.columns.joined(separator: ", "); image = symbol("arrow.turn.down.right", DBChrome.secondary); mono = true
            sub = "→ \(k.referencedDatabase == k.database ? "" : k.referencedDatabase + ".")\(k.referencedTable) (\(k.referencedColumns.joined(separator: ", ")))" + (k.rules.map { " " + $0.lowercased() } ?? "")
        case .trigger(_, _, let t): title = t.name; image = symbol("bolt", DBChrome.secondary); sub = t.event.lowercased(); mono = true
        case .routine(_, _, let r):
            title = r.name; mono = true
            image = symbol(r.kind == .event ? "clock" : "curlybraces", DBChrome.secondary)
            sub = r.kind == .function ? r.returns.map { "→ \($0)" } ?? "function" : r.kind.rawValue.lowercased()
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
        // Connection and console names in Inter; schema, table and column names (SQL names) in JetBrains Mono.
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
        case .routine, .trigger: showDefinition(n)
        case .foreignKey(let id, _, let k):
            delegate?.tree(self, openTable: TableSource(connection: id, database: k.referencedDatabase, table: k.referencedTable), condition: nil)
        case .connection, .database, .consoles, .folder:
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
            if case .table(let id, let db, let t) = n.kind, t.kind == .table {
                if service.store.connection(id: id)?.readOnly != true { add("Import from CSV…", #selector(importAction(_:))) }
                let item = NSMenuItem(title: "Generate SQL", action: nil, keyEquivalent: "")
                let sub = NSMenu()
                for template in SQLTemplate.allCases {
                    sub.addItem(ActionMenuItem(template.title) { [weak self] in self?.generate(template, table: t.name, database: db, connection: id) })
                }
                item.submenu = sub
                menu.addItem(item)
            }
            menu.addItem(.separator())
            add("Refresh", #selector(refreshAction(_:)))
            add("Copy Name", #selector(copyName(_:)))
        case .routine, .trigger:
            add("Show DDL", #selector(showDDL(_:)))
            add("Copy Name", #selector(copyName(_:)))
        case .foreignKey:
            add("Open Referenced Table", #selector(openTableDataAction(_:)))
            add("Copy Name", #selector(copyName(_:)))
        case .column, .index:
            add("Copy Name", #selector(copyName(_:)))
        case .folder: break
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
        if let n = node(s) { connect(n) }
    }
    /// Opens the connection and its schemas. An open row that shows an error, or an empty one, is loaded again.
    private func connect(_ n: DBNode) {
        guard !n.loading else { return }
        if outline.isItemExpanded(n) { n.loaded = false; load(n) } else { n.loaded = false; outline.expandItem(n) }
    }
    @objc private func disconnectAction(_ s: Any?) {
        if let id = node(s)?.connectionID { delegate?.tree(self, disconnect: id) }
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
        guard let r = FormPanel(title: "Rename Console", fields: [.text("Name", initial: f.name)], confirm: "Rename").runModal() else { return }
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
        Task { [weak self] in
            let q = DatabasePrompts.Question(title: "Delete “\(f.name)”?", message: "The console's query text is deleted.", confirm: "Delete")
            guard await DatabasePrompts.ask(q, in: self?.window) == .confirm else { return }
            self?.performDeleteConsole(f)
        }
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
                DatabasePrompts.tell("Can’t Load the Schemas", error.localizedDescription, in: window)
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
        delegate?.tree(self, openConsoleFor: id, database: n.database, sql: nil, run: false)
    }
    @objc private func openTableDataAction(_ s: Any?) { if let n = node(s) { openTableData(n) } }
    private func openTableData(_ n: DBNode) {
        switch n.kind {
        case .table(let id, let db, let t): delegate?.tree(self, openTable: TableSource(connection: id, database: db, table: t.name), condition: nil)
        case .foreignKey(let id, _, let k):
            delegate?.tree(self, openTable: TableSource(connection: id, database: k.referencedDatabase, table: k.referencedTable), condition: nil)
        default: break
        }
    }
    @objc private func showDDL(_ s: Any?) { if let n = node(s) { showDefinition(n) } }
    private func showDefinition(_ n: DBNode) {
        guard let id = n.connectionID, let db = n.database else { return }
        let object: SchemaObject
        switch n.kind {
        case .table(_, _, let t): object = .table(t.name)
        case .routine(_, _, let r): object = .routine(r)
        case .trigger(_, _, let t): object = .trigger(t.name)
        default: return
        }
        delegate?.tree(self, showDefinition: .init(connection: id, database: db, object: object))
    }
    @objc private func importAction(_ s: Any?) {
        guard let n = node(s), case .table(let id, let db, let t) = n.kind else { return }
        delegate?.tree(self, importInto: TableSource(connection: id, database: db, table: t.name))
    }
    /// Opens a console with a statement for the table. The user reads it and runs it.
    private func generate(_ template: SQLTemplate, table: String, database: String, connection id: UUID) {
        Task { [weak self] in
            guard let self else { return }
            var columns: [ColumnInfo] = []
            if template.needsColumns, let conn = try? await self.service.connection(for: id) {
                columns = (try? await self.service.schema(for: id).details(of: table, in: database, from: conn).columns) ?? []
            }
            self.delegate?.tree(self, openConsoleFor: id, database: database, sql: template.sql(table: table, columns: columns), run: false)
        }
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
    func showSelectedDDL() { if let t = selectedTable { showDefinition(t) } }
    var onSelectionChange: (() -> Void)?
    func outlineViewSelectionDidChange(_ notification: Notification) { onSelectionChange?() }
    @objc private func copyName(_ s: Any?) {
        guard let n = node(s) else { return }
        let name: String
        switch n.kind {
        case .connection(let id): name = service.store.connection(id: id)?.name ?? ""
        case .database(_, let d): name = d
        case .table(_, _, let t): name = t.name
        default: name = n.name
        }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(name, forType: .string)
    }
}

extension ConnectionTreeDelegate {
    func treeConnectionLoaded(_ id: UUID) {}
}

/// Statements the tree writes for a table, to be read, completed and run in a console.
enum SQLTemplate: CaseIterable {
    case select, insert, update, delete, rename, truncate, drop
    var title: String {
        switch self {
        case .select: return "SELECT"
        case .insert: return "INSERT"
        case .update: return "UPDATE"
        case .delete: return "DELETE"
        case .rename: return "Rename Table"
        case .truncate: return "Truncate Table"
        case .drop: return "Drop Table"
        }
    }
    var needsColumns: Bool { [.select, .insert, .update, .delete].contains(self) }

    /// Values are parameters, which the console asks for.
    func sql(table: String, columns: [ColumnInfo]) -> String {
        let t = SQLCompleter.quoted(table)
        let names = columns.map { SQLCompleter.quoted($0.name) }
        func value(_ c: ColumnInfo) -> String { ":" + (c.name.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil ? c.name : "value") }
        let keys = columns.filter { $0.key == "PRI" }
        let row = keys.isEmpty ? ":condition" : keys.map { "\(SQLCompleter.quoted($0.name)) = \(value($0))" }.joined(separator: " AND ")
        let written = columns.filter { !$0.isGenerated }
        switch self {
        case .select: return "SELECT \(names.isEmpty ? "*" : names.joined(separator: ", "))\nFROM \(t)\nLIMIT 100;\n"
        case .insert:
            let own = written.filter { !$0.isAutoIncrement }
            return "INSERT INTO \(t) (\(own.map { SQLCompleter.quoted($0.name) }.joined(separator: ", ")))\nVALUES (\(own.map(value).joined(separator: ", ")));\n"
        case .update:
            return "UPDATE \(t)\nSET \(written.filter { $0.key != "PRI" }.map { "\(SQLCompleter.quoted($0.name)) = \(value($0))" }.joined(separator: ",\n    "))\nWHERE \(row);\n"
        case .delete: return "DELETE FROM \(t)\nWHERE \(row);\n"
        case .rename: return "RENAME TABLE \(t) TO new_name;\n"
        case .truncate: return "TRUNCATE TABLE \(t);\n"
        case .drop: return "DROP TABLE \(t);\n"
        }
    }
}
