import AppKit
import IDEmCore

/// PhpStorm/DataGrip-style "Schemas" picker: choose which schemas of a connection appear in the tree.
@MainActor
final class SchemaFilterSheet: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    var onDone: (([String]?) -> Void)?
    private let all: [String]
    private var checked: Set<String>
    private var allSchemas: Bool
    private var visible: [String]
    private let panel: NSPanel
    private let table = NSTableView()
    private let search = NSSearchField()
    private let allBox = NSButton(checkboxWithTitle: "All schemas", target: nil, action: nil)
    private let countLabel = NSTextField(labelWithString: "")

    init(connectionName: String, schemas: [String], selected: [String]?) {
        all = schemas
        allSchemas = selected == nil
        checked = Set(selected ?? schemas)
        visible = schemas
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
        super.init()
        panel.title = "Schemas — \(connectionName)"
        build(title: "Schemas — \(connectionName)")
    }

    // MARK: Pure logic (tested)

    /// nil when every schema is selected (store "all", so new schemas show up automatically).
    static func result(all: [String], checked: Set<String>, allSchemas: Bool) -> [String]? {
        if allSchemas || checked.isSuperset(of: all) { return nil }
        return all.filter { checked.contains($0) }
    }

    static func filter(_ schemas: [String], query: String) -> [String] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? schemas : schemas.filter { $0.localizedCaseInsensitiveContains(q) }
    }

    // MARK: UI

    private func build(title: String) {
        let root = ThemedView()
        root.fill = { $0.panel }
        panel.contentView = root

        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: 15, weight: .semibold)
        let hint = NSTextField(wrappingLabelWithString: "Only the checked schemas are shown in the database tree. With “All schemas”, new schemas appear automatically.")
        hint.font = .systemFont(ofSize: 12)
        hint.textColor = .secondaryLabelColor

        allBox.target = self
        allBox.action = #selector(allToggled)
        allBox.state = allSchemas ? .on : .off
        let selectAll = FlatButton(title: "Select All", style: .secondary, target: self, action: #selector(selectAllTapped))
        let selectNone = FlatButton(title: "Select None", style: .secondary, target: self, action: #selector(selectNoneTapped))
        search.placeholderString = "Filter schemas"
        search.delegate = self
        search.sendsSearchStringImmediately = true

        let col = NSTableColumn(identifier: .init("s"))
        table.addTableColumn(col)
        table.headerView = nil
        UIStyle.styleTable(table)
        table.dataSource = self
        table.delegate = self
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        let box = ThemedView()
        box.fill = { $0.editor }
        box.wantsLayer = true
        box.layer?.cornerRadius = 6
        box.layer?.borderWidth = 1
        box.layer?.borderColor = NSColor.separatorColor.cgColor

        countLabel.font = .systemFont(ofSize: 12)
        countLabel.textColor = .secondaryLabelColor
        let cancel = FlatButton(title: "Cancel", style: .secondary, target: self, action: #selector(cancelTapped))
        cancel.keyEquivalent = "\u{1b}"
        let ok = FlatButton(title: "OK", style: .primary, target: self, action: #selector(okTapped))
        ok.keyEquivalent = "\r"

        for v in [heading, hint, allBox, selectAll, selectNone, search, box, countLabel, cancel, ok] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        scroll.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(scroll)
        NSLayoutConstraint.activate([
            heading.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            heading.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            hint.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 6),
            hint.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            hint.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            allBox.topAnchor.constraint(equalTo: hint.bottomAnchor, constant: 14),
            allBox.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            selectNone.centerYAnchor.constraint(equalTo: allBox.centerYAnchor),
            selectNone.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            selectAll.centerYAnchor.constraint(equalTo: allBox.centerYAnchor),
            selectAll.trailingAnchor.constraint(equalTo: selectNone.leadingAnchor, constant: -8),
            search.topAnchor.constraint(equalTo: allBox.bottomAnchor, constant: 12),
            search.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            search.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            box.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 8),
            box.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            box.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            box.bottomAnchor.constraint(equalTo: ok.topAnchor, constant: -14),
            scroll.topAnchor.constraint(equalTo: box.topAnchor, constant: 2), scroll.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -2),
            scroll.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 2), scroll.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -2),
            countLabel.centerYAnchor.constraint(equalTo: ok.centerYAnchor),
            countLabel.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            ok.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            ok.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            ok.widthAnchor.constraint(greaterThanOrEqualToConstant: 80),
            cancel.trailingAnchor.constraint(equalTo: ok.leadingAnchor, constant: -8),
            cancel.centerYAnchor.constraint(equalTo: ok.centerYAnchor),
        ])
        updateCount()
    }

    func present(in window: NSWindow) {
        window.beginSheet(panel, completionHandler: nil)
        panel.makeFirstResponder(search)
    }

    private func updateCount() {
        let n = allSchemas ? all.count : checked.intersection(all).count
        countLabel.stringValue = "\(n) of \(all.count) schemas shown"
        table.reloadData()
    }

    @objc private func allToggled() {
        allSchemas = allBox.state == .on
        if allSchemas { checked = Set(all) }
        updateCount()
    }
    @objc private func selectAllTapped() { checked.formUnion(visible); allSchemas = checked.isSuperset(of: all); allBox.state = allSchemas ? .on : .off; updateCount() }
    @objc private func selectNoneTapped() { checked.subtract(visible); allSchemas = false; allBox.state = .off; updateCount() }
    @objc private func cancelTapped() { panel.sheetParent?.endSheet(panel) }
    @objc private func okTapped() {
        onDone?(Self.result(all: all, checked: checked, allSchemas: allSchemas))
        panel.sheetParent?.endSheet(panel)
    }

    func controlTextDidChange(_ obj: Notification) {
        visible = Self.filter(all, query: search.stringValue)
        table.reloadData()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { visible.count }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { FlatRowView() }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let name = visible[row]
        let b = NSButton(checkboxWithTitle: name, target: self, action: #selector(rowToggled(_:)))
        b.state = (allSchemas || checked.contains(name)) ? .on : .off
        b.tag = row
        b.font = .systemFont(ofSize: 13)
        return b
    }
    @objc private func rowToggled(_ sender: NSButton) {
        let name = visible[sender.tag]
        if allSchemas { allSchemas = false; allBox.state = .off; checked = Set(all) }
        if sender.state == .on { checked.insert(name) } else { checked.remove(name) }
        if checked.isSuperset(of: all) { allSchemas = true; allBox.state = .on }
        updateCount()
    }
}
