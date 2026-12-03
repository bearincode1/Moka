import AppKit
import IDEmCore

/// The Changes tab: the changed files, and the selected file's diff with AI findings shown under their lines.
@MainActor final class ReviewDiffView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    var onStatus: ((String, FindingStatus, String?) -> Void)?
    var onEdit: ((ReviewFinding) -> Void)?

    private enum Row {
        case header(String)
        case line(ReviewDiffLine)
        case card(ReviewFinding)
    }

    private let fileTable = ReviewTextTable(columns: [("File", 260)], rowHeight: 22, header: false)
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let note = NSTextField(wrappingLabelWithString: "")
    private let codeFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)

    private var diff: ReviewDiff?
    private var findings: [ReviewFinding] = []
    private var rows: [Row] = []
    private var currentFile: String?
    private var readOnly = false
    /// Shown instead of the diff when there is none yet (loading, or it could not be built).
    private var stateMessage = ""

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("diff"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        table.selectionHighlightStyle = .none
        table.usesAlternatingRowBackgroundColors = false
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        note.isHidden = true

        fileTable.onSelect = { [weak self] row in
            guard let self, let row, row < (self.diff?.files.count ?? 0) else { return }
            self.currentFile = self.diff?.files[row].path
            self.rebuild()
        }

        let split = ThemedSplitView()
        split.isVertical = true
        split.addArrangedSubview(fileTable)
        split.addArrangedSubview(scroll)
        split.setHoldingPriority(.init(260), forSubviewAt: 0)
        split.setHoldingPriority(.init(240), forSubviewAt: 1)
        split.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [note, split])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.distribution = .fill
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        // The split takes all the height the view is given; the note only takes what it needs.
        split.setContentHuggingPriority(.init(1), for: .vertical)
        split.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        note.setContentHuggingPriority(.required, for: .vertical)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            note.widthAnchor.constraint(equalTo: stack.widthAnchor),
            split.widthAnchor.constraint(equalTo: stack.widthAnchor),
            split.heightAnchor.constraint(greaterThanOrEqualToConstant: 80),
            fileTable.widthAnchor.constraint(greaterThanOrEqualToConstant: 180),
        ])
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            split.setPosition(240, ofDividerAt: 0)
        }
    }

    // MARK: State

    func update(diff: ReviewDiff?, findings: [ReviewFinding], readOnly: Bool, message: String? = nil) {
        self.diff = diff
        self.findings = findings
        self.readOnly = readOnly
        self.stateMessage = message ?? ""
        let files = diff?.files ?? []
        if let currentFile, files.contains(where: { $0.path == currentFile }) {
            // keep the selection
        } else {
            currentFile = files.first?.path
        }
        reloadFiles()
        rebuild()
    }

    /// Shows `file` and scrolls to the card anchored at `line` (or to that line).
    func select(file: String, line: Int?) {
        guard let diff, diff.file(path: file) != nil else { return }
        currentFile = diff.file(path: file)?.path
        if let index = diff.files.firstIndex(where: { $0.path == currentFile }) {
            fileTable.table.selectRowIndexes([index], byExtendingSelection: false)
        }
        reloadFiles()
        rebuild()
        guard let line else { return }
        let target = rows.firstIndex { row in
            switch row {
            case .card(let f): return f.line == line
            case .line(let l): return l.newLine == line
            case .header: return false
            }
        }
        if let target { table.scrollRowToVisible(target) }
    }

    private func reloadFiles() {
        let files = diff?.files ?? []
        fileTable.rows = files.map { file in
            let count = findings.filter { $0.file == file.path && $0.anchored }.count
            let out = NSMutableAttributedString()
            out.append(NSAttributedString(string: file.path, attributes: [
                .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor]))
            out.append(NSAttributedString(string: "  +\(file.additions) −\(file.deletions)", attributes: [
                .font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.secondaryLabelColor]))
            if count > 0 {
                out.append(NSAttributedString(string: "  ● \(count)", attributes: [
                    .font: NSFont.systemFont(ofSize: 10, weight: .bold), .foregroundColor: NSColor.systemOrange]))
            }
            return [out]
        }
        if let currentFile, let index = files.firstIndex(where: { $0.path == currentFile }) {
            fileTable.table.selectRowIndexes([index], byExtendingSelection: false)
        }
    }

    private func rebuild() {
        rows = []
        if let diff, let path = currentFile, let file = diff.file(path: path) {
            for hunk in file.hunks {
                rows.append(.header(hunk.header))
                for line in hunk.lines {
                    rows.append(.line(line))
                    guard let number = line.newLine else { continue }
                    for finding in findings where finding.anchored && finding.file == file.path && finding.line == number {
                        rows.append(.card(finding))
                    }
                }
            }
        }
        let unanchored = findings.filter { !$0.anchored }.count
        if diff == nil {
            note.stringValue = stateMessage
        } else {
            note.stringValue = unanchored > 0
                ? "\(unanchored) finding(s) could not be anchored to a changed line; they are listed in Overview and cannot be posted."
                : ""
        }
        note.isHidden = note.stringValue.isEmpty
        table.reloadData()
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        let width = max(200, tableView.bounds.width - 4)
        switch rows[row] {
        case .header: return 20
        case .line(let line): return max(18, FindingCardView.textHeight(Self.lineText(line), font: codeFont,
                                                                       width: width - 20) + 4)
        case .card(let finding): return FindingCardView.height(for: finding, width: width)
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < rows.count else { return nil }
        switch rows[row] {
        case .header(let text):
            return Self.textCell(tableView, id: "header", string: text, font: codeFont,
                                 color: .tertiaryLabelColor)
        case .line(let line):
            let kind = line.kind
            let color: NSColor = kind == .addition ? .systemGreen : kind == .deletion ? .systemRed : .labelColor
            return Self.textCell(tableView, id: "line", string: Self.lineText(line), font: codeFont, color: color)
        case .card(let finding):
            let id = NSUserInterfaceItemIdentifier("card")
            let card: FindingCardView
            if let reused = tableView.makeView(withIdentifier: id, owner: nil) as? FindingCardView { card = reused }
            else { card = FindingCardView(frame: .zero); card.identifier = id }
            card.configure(finding, readOnly: readOnly)
            card.onStatus = { [weak self] status in self?.onStatus?(finding.id, status, nil) }
            card.onEdit = { [weak self] in self?.onEdit?(finding) }
            return card
        }
    }

    private static func textCell(_ tableView: NSTableView, id: String, string: String, font: NSFont,
                                 color: NSColor) -> NSTextField {
        let identifier = NSUserInterfaceItemIdentifier(id)
        let field: NSTextField
        if let reused = tableView.makeView(withIdentifier: identifier, owner: nil) as? NSTextField { field = reused }
        else {
            field = NSTextField(wrappingLabelWithString: "")
            field.identifier = identifier
            field.font = font
            field.maximumNumberOfLines = 0
            field.isSelectable = true
        }
        field.stringValue = string
        field.textColor = color
        return field
    }

    static func lineText(_ line: ReviewDiffLine) -> String {
        let old = line.oldLine.map { String(format: "%4d", $0) } ?? "    "
        let new = line.newLine.map { String(format: "%4d", $0) } ?? "    "
        let marker = line.kind == .addition ? "+" : line.kind == .deletion ? "−" : " "
        return "\(old) \(new) \(marker) \(line.content)"
    }
}
