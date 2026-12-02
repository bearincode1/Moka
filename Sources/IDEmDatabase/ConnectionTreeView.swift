import AppKit
import IDEmCore

@MainActor
final class DBNode: NSObject {
    enum Kind {
        case connection(UUID)
        case database(UUID, String)
        case table(UUID, String, TableInfo)
        case column(UUID, String, String, ColumnInfo)
        case info(String)
    }
    let kind: Kind
    var children: [DBNode] = []
    var loaded = false
    var loading = false
    weak var parent: DBNode?
    init(_ kind: Kind) { self.kind = kind }

    var connectionID: UUID? {
        switch kind {
        case .connection(let id), .database(let id, _), .table(let id, _, _), .column(let id, _, _, _): return id
        case .info: return nil
        }
    }
    var isExpandable: Bool {
        switch kind {
        case .connection, .database, .table: return true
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
    func treeConnectionLoaded(_ id: UUID)
}

@MainActor
final class ConnectionTreeView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
    private let service: DatabaseService
    private let outline = NSOutlineView()
    private let scroll = NSScrollView()
    private var roots: [DBNode] = []
    weak var delegate: ConnectionTreeDelegate?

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

    // MARK: Data

    var selectedConnectionID: UUID? {
        let row = outline.selectedRow
        return row >= 0 ? (outline.item(atRow: row) as? DBNode)?.connectionID : nil
    }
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
        l.font = .systemFont(ofSize: 12)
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
        outline.reloadItem(node, reloadChildren: true)
        Task { [weak self] in
            guard let self else { return }
            var kids: [DBNode] = []
            do {
                let conn = try await self.service.connection(for: id)
                let schema = self.service.schema(for: id)
                switch node.kind {
                case .connection:
                    let dbs = try await conn.databases()
                    schema.setDatabases(dbs)
                    kids = dbs.map { DBNode(.database(id, $0)) }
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
                kids = [DBNode(.info("Error: \(error.localizedDescription)"))]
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

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let n = item as? DBNode else { return roots.count }
        return n.children.count
    }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let n = item as? DBNode else { return roots[index] }
        return n.children[index]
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
            tf.font = .systemFont(ofSize: 13)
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
        func symbol(_ name: String, _ tint: NSColor) -> NSImage? {
            let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular).applying(.init(paletteColors: [tint]))
            return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        }
        switch n.kind {
        case .connection(let cid):
            let cfg = service.store.connection(id: cid)
            title = cfg?.name ?? "?"
            let tech = cfg.map { DataSourceTechnology.forKind($0.kind) } ?? .mysql
            image = tech.icon(size: 16, connected: service.isConnected(cid))
            dot = ConnectionTreeView.colorFor(cfg?.color)
            if cfg?.readOnly == true { sub = "read-only" }
        case .database(_, let db): title = db; image = symbol("cylinder", DBChrome.secondary)
        case .table(_, _, let t):
            title = t.name
            image = t.kind == .view ? symbol("eye", DBChrome.secondary) : symbol("tablecells", DBChrome.secondary)
            if let r = t.rowsEstimate, t.kind == .table { sub = "~\(r)" }
        case .column(_, _, _, let c):
            title = c.name
            image = c.key == "PRI" ? symbol("key.fill", DBChrome.gold) : symbol("list.bullet", DBChrome.secondary)
            sub = c.type
        case .info(let s): title = s; image = symbol("info.circle", DBChrome.secondary)
        }
        let attr = NSMutableAttributedString()
        if let dot { attr.append(NSAttributedString(string: "● ", attributes: [.foregroundColor: dot, .font: NSFont.systemFont(ofSize: 13)])) }
        let isInfo: Bool = { if case .info = n.kind { return true }; return false }()
        attr.append(NSAttributedString(string: title, attributes: [.foregroundColor: isInfo ? DBChrome.secondary : DBChrome.text, .font: NSFont.systemFont(ofSize: 13)]))
        if let sub { attr.append(NSAttributedString(string: "  \(sub)", attributes: [.foregroundColor: DBChrome.secondary, .font: NSFont.systemFont(ofSize: 12)])) }
        cell.textField?.attributedStringValue = attr
        cell.imageView?.image = image
        cell.imageView?.contentTintColor = nil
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
        case .connection, .database:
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
            menu.addItem(.separator())
            add("Edit…", #selector(editAction(_:)))
            add("Duplicate", #selector(duplicateAction(_:)))
            add("Delete", #selector(deleteAction(_:)))
        case .database:
            add("New Console", #selector(newConsole(_:)))
            add("Refresh", #selector(refreshAction(_:)))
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
    @objc private func showDDL(_ s: Any?) {
        guard let n = node(s), case .table(let id, let db, let t) = n.kind else { return }
        delegate?.tree(self, openConsoleFor: id, database: db, sql: "SHOW CREATE TABLE \(db.sqlIdent).\(t.name.sqlIdent)", run: true)
    }
    @objc private func copyName(_ s: Any?) {
        guard let n = node(s) else { return }
        let name: String
        switch n.kind {
        case .connection(let id): name = service.store.connection(id: id)?.name ?? ""
        case .database(_, let d): name = d
        case .table(_, _, let t): name = t.name
        case .column(_, _, _, let c): name = c.name
        case .info(let s): name = s
        }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(name, forType: .string)
    }
}

extension ConnectionTreeDelegate {
    func treeConnectionLoaded(_ id: UUID) {}
}
