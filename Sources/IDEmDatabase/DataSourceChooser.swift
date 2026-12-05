import AppKit
import IDEmCore

/// "New Data Source" chooser: search field + list of technologies (available first, "Coming later" greyed out).
@MainActor
final class DataSourceChooserView: ThemedView, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    enum Row: Equatable { case header(String), tech(DataSourceTechnology) }

    private let search = FlatTextBox(placeholder: "Search", symbol: "magnifyingglass")
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private(set) var rows: [Row] = []
    var onPick: ((DataSourceTechnology) -> Void)?
    var onCancel: (() -> Void)?
    private lazy var selectButton = FlatButton(title: "Select", style: .primary, target: self, action: #selector(pickSelected))
    private lazy var cancelButton = FlatButton(title: "Cancel", style: .secondary, target: self, action: #selector(cancel))

    static func rows(for query: String) -> [Row] {
        let r = DataSourceTechnology.filter(query)
        var out: [Row] = r.available.map { .tech($0) }
        if !r.comingLater.isEmpty { out.append(.header("Coming later")); out += r.comingLater.map { .tech($0) } }
        return out
    }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 360, height: 420))
        fill = { $0.panel }
        search.field.delegate = self
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c")); col.resizingMask = .autoresizingMask
        table.addTableColumn(col)
        table.headerView = nil
        UIStyle.styleTable(table)
        table.dataSource = self; table.delegate = self
        table.target = self; table.doubleAction = #selector(pickSelected)
        table.floatsGroupRows = false
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        let cancel = cancelButton; cancel.keyEquivalent = "\u{1b}"
        for v in [search, scroll, selectButton, cancelButton] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 360), heightAnchor.constraint(equalToConstant: 420),
            search.topAnchor.constraint(equalTo: topAnchor, constant: 12), search.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            search.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 8), scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor), scroll.bottomAnchor.constraint(equalTo: selectButton.topAnchor, constant: -12),
            selectButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12), selectButton.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            cancelButton.trailingAnchor.constraint(equalTo: selectButton.leadingAnchor, constant: -8), cancelButton.bottomAnchor.constraint(equalTo: selectButton.bottomAnchor),
        ])
        rebuild()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.initialFirstResponder = search.field
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            window?.makeFirstResponder(search.field)
        }
    }

    /// Test hooks.
    func setQuery(_ q: String) { search.field.stringValue = q; rebuild() }
    var selectedTechnology: DataSourceTechnology? {
        guard table.selectedRow >= 0, rows.indices.contains(table.selectedRow), case .tech(let t) = rows[table.selectedRow], t.isAvailable else { return nil }
        return t
    }

    private func rebuild() {
        rows = Self.rows(for: search.field.stringValue)
        table.reloadData()
        if let first = rows.firstIndex(where: { isSelectable($0) }) { table.selectRowIndexes([first], byExtendingSelection: false) }
        selectButton.isEnabled = selectedTechnology != nil
    }
    private func isSelectable(_ r: Row) -> Bool { if case .tech(let t) = r { return t.isAvailable }; return false }

    @objc func pickSelected() { if let t = selectedTechnology { onPick?(t) } }
    @objc func cancel() { onCancel?() }

    private func move(_ delta: Int) {
        var i = table.selectedRow + delta
        while rows.indices.contains(i) { if isSelectable(rows[i]) { table.selectRowIndexes([i], byExtendingSelection: false); table.scrollRowToVisible(i); return }; i += delta }
    }

    // MARK: Search field

    func controlTextDidChange(_ obj: Notification) { rebuild() }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        case #selector(NSResponder.insertNewline(_:)): pickSelected(); return true
        case #selector(NSResponder.moveDown(_:)): move(1); return true
        case #selector(NSResponder.moveUp(_:)): move(-1); return true
        case #selector(NSResponder.cancelOperation(_:)): cancel(); return true
        default: return false
        }
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { if case .header = rows[row] { return true }; return false }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { isSelectable(rows[row]) }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        if case .tech = rows[row] { return FlatRowView() }
        return nil
    }
    func tableViewSelectionDidChange(_ notification: Notification) { selectButton.isEnabled = selectedTechnology != nil }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .header = rows[row] { return 28 }
        return 30
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = NSTableCellView()
        let tf = NSTextField(labelWithString: "")
        tf.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(tf); cell.textField = tf
        switch rows[row] {
        case .header(let s):
            tf.stringValue = s
            tf.font = .systemFont(ofSize: UI.Font.caption, weight: .semibold)
            tf.textColor = DBChrome.secondary
            NSLayoutConstraint.activate([tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 14), tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor, constant: 4)])
        case .tech(let t):
            let iv = NSImageView(image: t.icon(size: 18, enabled: t.isAvailable))
            iv.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(iv); cell.imageView = iv
            tf.stringValue = t.name
            tf.font = .systemFont(ofSize: UI.Font.base)
            tf.textColor = t.isAvailable ? DBChrome.text : DBChrome.secondary
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 14), iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 18), iv.heightAnchor.constraint(equalToConstant: 18),
                tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 8), tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
        }
        return cell
    }
}

/// Presents the chooser as a sheet on `parent` (or a centred window when there is none).
@MainActor
enum DataSourceChooser {
    static func present(from parent: NSWindow?, onPick: @escaping (DataSourceTechnology) -> Void) -> NSWindow {
        let view = DataSourceChooserView()
        let w = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        w.title = "New Data Source"
        w.contentView = view
        w.isReleasedWhenClosed = false
        let close: () -> Void = { [weak w] in
            guard let w else { return }
            if let p = w.sheetParent { p.endSheet(w) }
            w.orderOut(nil)
        }
        view.onCancel = close
        view.onPick = { t in close(); DispatchQueue.main.async { onPick(t) } }
        if let parent { parent.beginSheet(w) } else { w.center(); w.makeKeyAndOrderFront(nil) }
        return w
    }
}
