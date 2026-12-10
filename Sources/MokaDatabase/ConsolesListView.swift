import AppKit
import MokaCore

/// Saved SQL consoles of every connection, grouped by connection (most recently edited first).
/// Replaces the connections tree in the sidebar while the "Consoles" segment is selected.
@MainActor
final class ConsolesListView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    private enum Row { case header(String), console(ConsoleFile) }

    private let files: ConsoleFileStore
    private let connections: () -> [(id: UUID, name: String)]
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let emptyLabel = NSTextField(labelWithString: "No consoles yet.")
    private var rows: [Row] = []

    var onOpen: ((ConsoleFile) -> Void)?
    var onRename: ((ConsoleFile) -> Void)?
    var onDelete: ((ConsoleFile) -> Void)?
    var filterText: String = "" { didSet { if filterText != oldValue { reload() } } }

    /// Connection names and console names in display order.
    var visibleNamesForTesting: [String] {
        rows.map { if case .header(let n) = $0 { return n } else if case .console(let c) = $0 { return c.name } else { return "" } }
    }

    init(files: ConsoleFileStore, connections: @escaping () -> [(id: UUID, name: String)]) {
        self.files = files
        self.connections = connections
        super.init(frame: .zero)
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        table.addTableColumn(col)
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked)
        UIStyle.styleTable(table)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        let menu = NSMenu(); menu.delegate = self
        table.menu = menu
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        emptyLabel.font = UI.Font.ui(UI.Font.base)
        emptyLabel.textColor = DBChrome.secondary
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(emptyLabel)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: centerXAnchor), emptyLabel.topAnchor.constraint(equalTo: topAnchor, constant: 16),
        ])
        reload()
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Re-reads the consoles from disk, applying the current filter. Connections without a match are hidden.
    func reload() {
        let conns = connections()
        let all = files.allConsoles(connections: conns.map(\.id))
        var out: [Row] = []
        for c in conns {
            let matching = (all[c.id] ?? []).filter { files.matches($0, query: filterText) }
            guard !matching.isEmpty else { continue }
            out.append(.header(c.name))
            out.append(contentsOf: matching.map { .console($0) })
        }
        rows = out
        emptyLabel.stringValue = filterText.trimmingCharacters(in: .whitespaces).isEmpty ? "No consoles yet." : "No matching consoles."
        emptyLabel.isHidden = !rows.isEmpty
        table.reloadData()
    }

    private func file(at row: Int) -> ConsoleFile? {
        guard rows.indices.contains(row), case .console(let f) = rows[row] else { return nil }
        return f
    }

    @objc private func rowClicked() {
        guard let f = file(at: table.clickedRow) else { return }
        onOpen?(f)
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { if case .header = rows[row] { return true }; return false }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { file(at: row) != nil }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .header(let name):
            let l = NSTextField(labelWithString: name.uppercased())
            l.font = UI.Font.ui(UI.Font.base - 2, .semibold)
            l.textColor = DBChrome.secondary
            l.lineBreakMode = .byTruncatingTail
            return l
        case .console(let f):
            let cell = NSView()
            let name = NSTextField(labelWithString: f.name)
            name.font = UI.Font.ui(UI.Font.base)
            name.textColor = DBChrome.text
            name.lineBreakMode = .byTruncatingTail
            name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let db = NSTextField(labelWithString: f.database ?? "")
            db.font = UI.Font.ui(UI.Font.base - 1)
            db.textColor = DBChrome.secondary
            db.lineBreakMode = .byTruncatingTail
            db.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let when = NSTextField(labelWithString: Self.relative(f.modified))
            when.font = UI.Font.ui(UI.Font.base - 1)
            when.textColor = DBChrome.secondary
            when.alignment = .right
            when.setContentCompressionResistancePriority(.required, for: .horizontal)
            let stack = NSStackView(views: [name, db, NSView(), when])
            stack.orientation = .horizontal
            stack.spacing = 6
            stack.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 4)
            stack.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor), stack.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
                stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }
    }

    private static func relative(_ date: Date) -> String {
        guard date > .distantPast else { return "" }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f.localizedString(for: date, relativeTo: Date())
    }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let f = file(at: table.clickedRow) else { return }
        func add(_ title: String, _ sel: Selector) {
            let item = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            item.target = self; item.representedObject = f
            menu.addItem(item)
        }
        add("Open", #selector(openAction(_:)))
        add("Rename…", #selector(renameAction(_:)))
        add("Reveal in Finder", #selector(revealAction(_:)))
        menu.addItem(.separator())
        add("Delete", #selector(deleteAction(_:)))
    }
    private func target(_ s: Any?) -> ConsoleFile? { (s as? NSMenuItem)?.representedObject as? ConsoleFile }
    @objc private func openAction(_ s: Any?) { if let f = target(s) { onOpen?(f) } }
    @objc private func renameAction(_ s: Any?) { if let f = target(s) { onRename?(f) } }
    @objc private func deleteAction(_ s: Any?) { if let f = target(s) { onDelete?(f) } }
    @objc private func revealAction(_ s: Any?) {
        if let f = target(s) { NSWorkspace.shared.activateFileViewerSelecting([f.url]) }
    }
}
