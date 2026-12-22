import AppKit
import MokaCore

/// The queries that ran on a data source, newest first: search them, read one in full and put it in the console.
@MainActor
final class HistorySheet: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    var onPick: ((QueryHistoryEntry) -> Void)?
    var onClear: (() -> Void)?
    private var entries: [QueryHistoryEntry]
    private(set) var shown: [QueryHistoryEntry]
    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 720, height: 520), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    private let table = NSTableView()
    private let searchBox = FieldTextBox(placeholder: "Search queries", leadingSymbol: "magnifyingglass")
    private let preview = NSTextView()
    private var buttons: DialogButtonRow!
    private lazy var clearButton = RoastButton.folio("Clear History…", .secondary, compact: true, target: self, action: #selector(clearTapped))
    /// Controls only hold weak references to their target: the sheet stays alive while it is on screen.
    private static var presented: [HistorySheet] = []

    init(entries: [QueryHistoryEntry]) {
        self.entries = entries
        shown = entries
        super.init()
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 460, height: 360)
        build()
        showList()
    }

    static func filter(_ entries: [QueryHistoryEntry], query: String) -> [QueryHistoryEntry] {
        let words = query.split(whereSeparator: \.isWhitespace)
        return entries.filter { e in words.allSatisfy { e.sql.range(of: $0, options: .caseInsensitive) != nil || e.database?.range(of: $0, options: .caseInsensitive) != nil } }
    }

    private func build() {
        let root = ThemedView()
        root.fill = { $0.panel }
        panel.contentView = root
        let heading = SheetTitleLabel("Query History")
        searchBox.field.delegate = self
        searchBox.field.setAccessibilityLabel("Search queries")

        table.addTableColumn(NSTableColumn(identifier: .init("q")))
        table.headerView = nil
        UIStyle.styleTable(table)
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(pickTapped)
        preview.isEditable = false
        preview.isRichText = false
        preview.drawsBackground = false
        preview.font = UI.Font.monoUI(12)
        preview.textColor = DBChrome.text
        preview.textContainerInset = NSSize(width: 4, height: 6)
        preview.isVerticallyResizable = true
        preview.autoresizingMask = [.width]
        func box(_ document: NSView) -> NSView {
            let scroll = NSScrollView()
            scroll.documentView = document
            scroll.hasVerticalScroller = true
            scroll.drawsBackground = false
            let box = ThemedView()
            box.fill = { $0.editor }
            box.cornerRadius = UI.Radius.medium
            scroll.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(scroll)
            NSLayoutConstraint.activate([
                scroll.topAnchor.constraint(equalTo: box.topAnchor, constant: 2), scroll.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -2),
                scroll.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 2), scroll.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -2),
            ])
            return box
        }
        let list = box(table), text = box(preview)
        buttons = DialogButtonRow(confirm: "Insert", target: self, confirmAction: #selector(pickTapped), cancelAction: #selector(cancelTapped))
        for v in [heading, searchBox, list, text, clearButton, buttons] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        for v in [searchBox, list, text] as [NSView] {
            v.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20).isActive = true
            v.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20).isActive = true
        }
        NSLayoutConstraint.activate([
            heading.topAnchor.constraint(equalTo: root.topAnchor, constant: 22), heading.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            searchBox.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 12),
            list.topAnchor.constraint(equalTo: searchBox.bottomAnchor, constant: 8),
            text.topAnchor.constraint(equalTo: list.bottomAnchor, constant: 8), text.heightAnchor.constraint(equalToConstant: 130),
            text.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: -14),
            clearButton.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20), clearButton.centerYAnchor.constraint(equalTo: buttons.centerYAnchor),
            buttons.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20), buttons.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
        ])
    }

    func present(in window: NSWindow) {
        Self.presented.append(self)
        window.beginSheet(panel) { [weak self] _ in Self.presented.removeAll { $0 === self } }
        panel.makeFirstResponder(searchBox.field)
    }

    private func close() {
        searchBox.field.delegate = nil
        panel.sheetParent?.endSheet(panel)
    }

    private func showList() {
        shown = Self.filter(entries, query: searchBox.field.stringValue)
        table.reloadData()
        if !shown.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false); table.scrollRowToVisible(0) }
        clearButton.isEnabled = !entries.isEmpty
        showPreview()
    }

    private func showPreview() {
        let row = table.selectedRow
        preview.string = shown.indices.contains(row) ? shown[row].sql : entries.isEmpty ? "No query has run on this data source yet." : ""
        preview.scroll(.zero)
        buttons.confirm.isEnabled = shown.indices.contains(row)
    }

    @objc private func cancelTapped() { close() }
    @objc private func pickTapped() {
        guard shown.indices.contains(table.selectedRow) else { return }
        let entry = shown[table.selectedRow]
        close()
        onPick?(entry)
    }
    @objc private func clearTapped() {
        Task { [weak self] in
            let q = DatabasePrompts.Question(title: "Clear the history?", message: "The list of queries that ran on this data source is deleted.", confirm: "Clear")
            guard let self, await DatabasePrompts.ask(q, in: self.panel) == .confirm else { return }
            self.onClear?()
            self.entries = []
            self.showList()
        }
    }

    func controlTextDidChange(_ obj: Notification) { showList() }
    /// The arrows move in the list while the focus stays in the search field.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        let step = selector == #selector(NSResponder.moveDown(_:)) ? 1 : selector == #selector(NSResponder.moveUp(_:)) ? -1 : 0
        guard step != 0, !shown.isEmpty else { return false }
        let row = min(max(table.selectedRow + step, 0), shown.count - 1)
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
        return true
    }

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { FlatRowView() }
    func tableViewSelectionDidChange(_ notification: Notification) { showPreview() }

    private static let when: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short; f.timeStyle = .short; f.doesRelativeDateFormatting = true
        return f
    }()
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let e = shown[row]
        func label(_ s: String, _ font: NSFont, _ color: NSColor) -> NSTextField {
            let l = NSTextField(labelWithString: s)
            l.font = font; l.textColor = color; l.lineBreakMode = .byTruncatingTail
            return l
        }
        let line = label(String(e.sql.split(whereSeparator: \.isWhitespace).prefix(60).joined(separator: " ").prefix(300)), UI.Font.monoUI(12), e.failed ? DBChrome.poppy : DBChrome.text)
        line.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        line.setContentHuggingPriority(.init(1), for: .horizontal)
        let detail = label([e.failed ? "failed" : nil, e.database, Self.when.string(from: e.date)].compactMap { $0 }.joined(separator: " · "), UI.Font.ui(11), DBChrome.secondary)
        let stack = NSStackView(views: [line, detail])
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4)
        return stack
    }

    // MARK: Test hooks

    var previewForTesting: String { preview.string }
    func searchForTesting(_ s: String) { searchBox.field.stringValue = s; showList() }
    func pickForTesting() { pickTapped() }
    var rootForTesting: NSView { panel.contentView! }
}
