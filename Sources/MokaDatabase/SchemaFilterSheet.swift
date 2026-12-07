import AppKit
import MokaCore

/// PhpStorm/DataGrip-style "Schemas" picker: choose which schemas of a connection appear in the tree.
@MainActor
final class SchemaFilterSheet: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    var onDone: (([String]?) -> Void)?
    private let all: [String]
    private var checked: Set<String>
    private var allSchemas: Bool
    private var visible: [String]
    private let panel: NSPanel
    private let table = NSTableView()
    private let searchBox = FieldTextBox(placeholder: "Filter schemas", leadingSymbol: "magnifyingglass")
    private var search: NSTextField { searchBox.field }
    private let heading = NSTextField(labelWithString: "")
    private(set) var buttons: DialogButtonRow!
    var rootForTesting: NSView { panel.contentView! }
    var headingFontForTesting: NSFont { heading.font! }
    private let allBox = FlatToggleButton(title: "All schemas", target: nil, action: nil)
    private let countLabel = NSTextField(labelWithString: "")
    /// Controls only hold weak references to their target/delegate: keep the sheet alive while it's on screen.
    private static var presented: [SchemaFilterSheet] = []

    init(connectionName: String, schemas: [String], selected: [String]?) {
        all = schemas
        allSchemas = selected == nil
        checked = Set(selected ?? schemas)
        visible = schemas
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
        super.init()
        panel.isReleasedWhenClosed = false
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
        let root = RoastSheetRoot()
        root.fill = { $0.panel }
        panel.contentView = root
        let observer = RoastAppearanceObserver { [weak self, weak root] in
            guard let self, let root else { return }
            self.heading.font = UI.Font.sheetTitle(for: root)
        }
        root.roastObserver = observer

        heading.stringValue = title
        heading.font = UI.Font.sheetTitle(for: root)
        let hint = NSTextField(wrappingLabelWithString: "Only the checked schemas are shown in the database tree. With “All schemas”, new schemas appear automatically.")
        hint.font = UI.Font.ui(UI.Font.body)
        hint.textColor = .secondaryLabelColor

        allBox.target = self
        allBox.action = #selector(allToggled)
        allBox.state = allSchemas ? .on : .off
        let selectAll = FlatButton(title: "Select All", style: .secondary, target: self, action: #selector(selectAllTapped))
        let selectNone = FlatButton(title: "Select None", style: .secondary, target: self, action: #selector(selectNoneTapped))
        search.delegate = self
        search.setAccessibilityLabel("Filter schemas")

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
        box.layer?.cornerRadius = UI.Radius.medium
        box.layer?.borderWidth = 1
        box.layer?.borderColor = NSColor.separatorColor.cgColor

        countLabel.font = UI.Font.ui(UI.Font.body)
        countLabel.textColor = .secondaryLabelColor
        buttons = DialogButtonRow(confirm: "OK", target: self, confirmAction: #selector(okTapped), cancelAction: #selector(cancelTapped))
        let ok = buttons!
        let search = searchBox

        for v in [heading, hint, allBox, selectAll, selectNone, search, box, countLabel, ok] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        scroll.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(scroll)
        NSLayoutConstraint.activate([
            heading.topAnchor.constraint(equalTo: root.topAnchor, constant: 22),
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
        ])
        updateCount()
    }

    func present(in window: NSWindow) {
        Self.presented.append(self)
        window.beginSheet(panel) { [weak self] _ in
            guard let self else { return }
            Self.presented.removeAll { $0 === self }
        }
        panel.makeFirstResponder(search)
    }

    private func close() {
        search.delegate = nil
        panel.sheetParent?.endSheet(panel)
    }

    /// `reload`: refresh the checkboxes too (bulk changes). A single toggle only updates the counter.
    private func updateCount(reload: Bool = true) {
        let n = allSchemas ? all.count : checked.intersection(all).count
        countLabel.stringValue = "\(n) of \(all.count) schemas shown"
        if reload { table.reloadData() }
    }

    @objc private func allToggled() {
        allSchemas = allBox.state == .on
        if allSchemas { checked = Set(all) }
        updateCount()
    }
    @objc private func selectAllTapped() { checked.formUnion(visible); allSchemas = checked.isSuperset(of: all); allBox.state = allSchemas ? .on : .off; updateCount() }
    @objc private func selectNoneTapped() { checked.subtract(visible); allSchemas = false; allBox.state = .off; updateCount() }
    @objc private func cancelTapped() { close() }
    @objc private func okTapped() {
        let result = Self.result(all: all, checked: checked, allSchemas: allSchemas)
        close()
        onDone?(result)
    }

    func controlTextDidChange(_ obj: Notification) {
        visible = Self.filter(all, query: search.stringValue)
        table.reloadData()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { visible.count }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { FlatRowView() }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < visible.count else { return nil }
        let name = visible[row]
        let id = NSUserInterfaceItemIdentifier("schemaCheck")
        let b = (tableView.makeView(withIdentifier: id, owner: nil) as? NSButton) ?? {
            let b = NSButton(checkboxWithTitle: "", target: nil, action: nil)
            b.identifier = id
            b.font = UI.Font.ui(UI.Font.base)
            b.lineBreakMode = .byTruncatingTail
            return b
        }()
        b.title = name
        b.target = self
        b.action = #selector(rowToggled(_:))
        b.state = (allSchemas || checked.contains(name)) ? .on : .off
        return b
    }
    @objc private func rowToggled(_ sender: NSButton) {
        // Resolve by title, not row index: the list may have been filtered since the view was made.
        let name = sender.title
        guard all.contains(name) else { return }
        if allSchemas { allSchemas = false; allBox.state = .off; checked = Set(all) }
        if sender.state == .on { checked.insert(name) } else { checked.remove(name) }
        if checked.isSuperset(of: all) { allSchemas = true; allBox.state = .on }
        updateCount(reload: false)
    }
}
