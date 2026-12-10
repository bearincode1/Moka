import AppKit
import MokaCore

/// Selection and import logic of the "Import from DataGrip / PhpStorm" sheet (no UI, testable).
struct JetBrainsImportModel {
    struct Row {
        var source: Int
        var candidate: JetBrainsCandidate
        var isDuplicate: Bool
        var isChecked: Bool
        var isSupported: Bool { candidate.config != nil }
    }
    struct Result {
        var configs: [ConnectionConfig]
        var copied: Int
        var needPassword: Int
    }

    private(set) var sources: [JetBrainsSource]
    private(set) var rows: [Row] = []
    private var existing: [ConnectionConfig]
    var copyPasswords = true

    init(sources: [(JetBrainsSource, [JetBrainsCandidate])], existing: [ConnectionConfig]) {
        self.sources = []
        self.existing = existing
        for s in sources { append(s.0, s.1) }
    }

    /// Adds a source's rows. A source whose directory is already listed is ignored. A row that matches an existing
    /// Moka connection or an earlier row is flagged as a duplicate ("Already in Moka") and starts unticked.
    mutating func append(_ source: JetBrainsSource, _ candidates: [JetBrainsCandidate]) {
        let dir = source.directory.standardizedFileURL.path
        guard !sources.contains(where: { $0.directory.standardizedFileURL.path == dir }) else { return }
        let idx = sources.count
        sources.append(source)
        for c in candidates {
            let earlier = rows.compactMap(\.candidate.config)
            let dup = c.config.map { JetBrainsImport.isDuplicate($0, of: existing + earlier) } ?? false
            rows.append(Row(source: idx, candidate: c, isDuplicate: dup, isChecked: c.config != nil && !dup))
        }
    }

    mutating func setChecked(_ on: Bool, row: Int) {
        guard rows.indices.contains(row), rows[row].isSupported else { return }
        rows[row].isChecked = on
    }

    var canImport: Bool { rows.contains { $0.isChecked && $0.isSupported } }

    func selectedConfigs() -> [(ConnectionConfig, uuid: String)] {
        rows.compactMap { r in r.isChecked ? r.candidate.config.map { ($0, r.candidate.uuid) } : nil }
    }

    /// Fresh Moka ids; passwords are copied only for user-and-password connections when `copyPasswords` is on.
    func performImport(lookupPassword: (String) -> String? = { PasswordStore.loadJetBrains(uuid: $0) },
                       savePassword: (String, UUID) -> Void = { PasswordStore.save($0, for: $1) }) -> Result {
        var out: [ConnectionConfig] = []
        var copied = 0, need = 0
        var done: [ConnectionConfig] = []
        for (cfg, uuid) in selectedConfigs() {
            if JetBrainsImport.isDuplicate(cfg, of: done) { continue }
            done.append(cfg)
            var c = cfg
            c.id = UUID()
            if c.auth == .password {
                if copyPasswords, let pw = lookupPassword(uuid) {
                    savePassword(pw, c.id); copied += 1
                } else { need += 1 }
            }
            out.append(c)
        }
        return Result(configs: out, copied: copied, needPassword: need)
    }

    static func summary(imported: Int, copied: Int, needPassword: Int) -> String {
        var s = "Imported \(imported) connection\(imported == 1 ? "" : "s")."
        if copied > 0 || needPassword > 0 {
            s += " \(copied) password\(copied == 1 ? "" : "s") copied; \(needPassword) \(needPassword == 1 ? "needs" : "need") a password."
        }
        return s
    }

    static func folderSource(_ folder: URL) -> JetBrainsSource {
        JetBrainsSource(title: folder.lastPathComponent, directory: folder.appendingPathComponent(".idea"))
    }
}

/// Lets the user pick connections found in DataGrip / PhpStorm and copy them (and optionally passwords) into Moka.
@MainActor
final class JetBrainsImportSheet: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    /// Called with the chosen connections and the model's password setting; not called on cancel.
    var onImport: ((JetBrainsImportModel) -> Void)?
    private(set) var model: JetBrainsImportModel
    private let panel: NSPanel
    private let table = NSTableView()
    private let copyBox = FlatToggleButton(title: "Copy saved passwords", target: nil, action: nil)
    private let emptyLabel = NSTextField(wrappingLabelWithString: "")
    private(set) var buttons: DialogButtonRow!
    private static var presented: [JetBrainsImportSheet] = []
    private var confirmed = false

    private enum Item { case header(String), row(Int) }
    private var items: [Item] = []

    init(sources: [JetBrainsSource], existing: [ConnectionConfig]) {
        model = JetBrainsImportModel(sources: sources.map { ($0, JetBrainsImport.candidates(in: $0)) }, existing: existing)
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
        super.init()
        panel.isReleasedWhenClosed = false
        panel.title = "Import from DataGrip / PhpStorm"
        build()
        rebuildItems()
    }

    private func build() {
        let root = ThemedView()
        root.fill = { $0.panel }
        panel.contentView = root
        let heading = SheetTitleLabel("Import from DataGrip / PhpStorm")
        let hint = NSTextField(wrappingLabelWithString: "Choose the connections to copy into Moka. JetBrains files are only read, never changed.")
        hint.font = UI.Font.ui(UI.Font.body)
        hint.textColor = .secondaryLabelColor

        let col = NSTableColumn(identifier: .init("c"))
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

        copyBox.state = .on
        copyBox.target = self
        copyBox.action = #selector(copyToggled)
        let choose = FlatButton(title: "Choose Folder…", style: .secondary, target: self, action: #selector(chooseFolder))
        emptyLabel.font = UI.Font.ui(UI.Font.body)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.stringValue = "No DataGrip or PhpStorm connections found. Use Choose Folder… to pick a project."
        buttons = DialogButtonRow(confirm: "Import", target: self, confirmAction: #selector(importTapped), cancelAction: #selector(cancelTapped))
        let ok = buttons!

        for v in [heading, hint, box, copyBox, choose, emptyLabel, ok] as [NSView] {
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
            box.topAnchor.constraint(equalTo: hint.bottomAnchor, constant: 12),
            box.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            box.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            box.bottomAnchor.constraint(equalTo: copyBox.topAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: box.topAnchor, constant: 2), scroll.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -2),
            scroll.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 2), scroll.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -2),
            emptyLabel.centerXAnchor.constraint(equalTo: box.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            emptyLabel.widthAnchor.constraint(lessThanOrEqualTo: box.widthAnchor, constant: -40),
            copyBox.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            copyBox.bottomAnchor.constraint(equalTo: ok.topAnchor, constant: -14),
            choose.centerYAnchor.constraint(equalTo: copyBox.centerYAnchor),
            choose.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            ok.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            ok.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
        ])
    }

    func present(in window: NSWindow) {
        Self.presented.append(self)
        window.beginSheet(panel) { [weak self] _ in
            guard let self else { return }
            Self.presented.removeAll { $0 === self }
            // Run after the sheet has ended so a follow-up alert sheet never overlaps it.
            if self.confirmed { self.confirmed = false; self.onImport?(self.model) }
        }
    }

    private func close() { panel.sheetParent?.endSheet(panel) }

    private func rebuildItems() {
        items = []
        for (i, s) in model.sources.enumerated() {
            let rows = model.rows.indices.filter { model.rows[$0].source == i }
            if rows.isEmpty { continue }
            items.append(.header(s.title))
            items += rows.map { .row($0) }
        }
        emptyLabel.isHidden = !items.isEmpty
        table.reloadData()
        buttons.confirm.isEnabled = model.canImport
    }

    @objc private func copyToggled() { model.copyPasswords = copyBox.state == .on }
    @objc private func cancelTapped() { close() }
    @objc private func importTapped() {
        guard model.canImport else { return }
        confirmed = true
        close()
    }

    @objc private func chooseFolder() {
        let open = NSOpenPanel()
        open.canChooseDirectories = true; open.canChooseFiles = false
        open.message = "Choose a project folder containing .idea/dataSources.xml"
        open.beginSheetModal(for: panel) { [weak self] resp in
            guard resp == .OK, let url = open.url, let self else { return }
            let source = JetBrainsImportModel.folderSource(url)
            self.model.append(source, JetBrainsImport.candidates(in: source))
            self.rebuildItems()
        }
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { FlatRowView() }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch items[row] {
        case .header(let title):
            let l = NSTextField(labelWithString: title)
            l.font = UI.Font.ui(UI.Font.body, .semibold)
            l.textColor = .secondaryLabelColor
            return l
        case .row(let idx):
            let r = model.rows[idx]
            let b = NSButton(checkboxWithTitle: "", target: self, action: #selector(rowToggled(_:)))
            b.font = UI.Font.ui(UI.Font.base)
            b.lineBreakMode = .byTruncatingTail
            b.tag = idx
            b.isEnabled = r.isSupported
            b.state = r.isChecked ? .on : .off
            if !r.isSupported { b.title = "\(r.candidate.name) — \(r.candidate.driver)" }
            else if r.isDuplicate { b.title = "\(r.candidate.name) — Already in Moka" }
            else { b.title = r.candidate.name }
            return b
        }
    }

    @objc private func rowToggled(_ sender: NSButton) {
        model.setChecked(sender.state == .on, row: sender.tag)
        buttons.confirm.isEnabled = model.canImport
    }
}
