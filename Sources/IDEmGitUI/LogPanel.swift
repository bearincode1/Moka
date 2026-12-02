import AppKit
import IDEmGit

@MainActor final class LogPanel: NSView, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private let ctx: GitContext
    private let table = NSTableView()
    private let filesTable = NSTableView()
    private let detail = NSTextView()
    private let filter = NSSearchField()
    private let branchPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private var all: [CommitInfo] = []
    private var shown: [CommitInfo] = []
    private var files: [ChangedFile] = []
    private var hasMore = true
    private var loading = false
    private var generation = 0
    private var detailToken = 0
    private let pageSize = 300
    private var selectedRef: String? { branchPopup.selectedItem?.representedObject as? String }
    private lazy var dateFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short; return f
    }()

    init(ctx: GitContext) {
        self.ctx = ctx
        super.init(frame: .zero)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        filter.placeholderString = "Filter: subject, author or hash"
        filter.delegate = self
        filter.controlSize = .small
        branchPopup.controlSize = .small
        branchPopup.target = self
        branchPopup.action = #selector(branchChanged)
        let bar = NSStackView(views: [filter, branchPopup])
        bar.spacing = 6
        bar.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 4, right: 8)

        for (id, title, w) in [("subject", "Subject", 360.0), ("author", "Author", 120.0), ("date", "Date", 130.0), ("sha", "Hash", 70.0)] {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title; c.width = w; c.minWidth = 50
            c.resizingMask = id == "subject" ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            table.addTableColumn(c)
        }
        table.dataSource = self; table.delegate = self
        table.rowHeight = 20
        table.style = .plain
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle

        let fc = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("file"))
        fc.title = "Changed files"
        filesTable.addTableColumn(fc)
        filesTable.dataSource = self; filesTable.delegate = self
        filesTable.rowHeight = 18
        filesTable.style = .plain
        filesTable.target = self
        filesTable.doubleAction = #selector(fileDoubleClicked)

        detail.isEditable = false
        detail.isRichText = false
        detail.font = .systemFont(ofSize: 12)
        detail.textContainerInset = NSSize(width: 6, height: 6)
        detail.drawsBackground = false

        let right = NSSplitView()
        right.isVertical = false
        right.dividerStyle = .thin
        right.addArrangedSubview(UI.scroll(filesTable))
        right.addArrangedSubview(UI.scroll(detail))

        let main = NSSplitView()
        main.isVertical = true
        main.dividerStyle = .thin
        main.addArrangedSubview(UI.scroll(table))
        main.addArrangedSubview(right)
        main.setHoldingPriority(.defaultLow, forSubviewAt: 0)
        right.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true

        let root = NSStackView(views: [bar, main])
        root.orientation = .vertical; root.spacing = 0; root.alignment = .leading
        root.distribution = .fill
        root.arrangedSubviews.last?.setContentHuggingPriority(.defaultLow, for: .vertical)
        root.arrangedSubviews.last?.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        root.arrangedSubviews.dropLast().forEach { $0.setContentHuggingPriority(.required, for: .vertical) }
        UI.fill(root, in: self)
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        main.translatesAutoresizingMaskIntoConstraints = false
        main.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
    }

    // MARK: loading

    func reload() {
        let ops = ctx.ops
        let previous = selectedRef
        Task {
            let branches = (try? await ops.branches()) ?? []
            populatePopup(branches: branches, keep: previous)
            resetAndLoad()
        }
    }

    private func populatePopup(branches: [BranchInfo], keep: String?) {
        branchPopup.removeAllItems()
        func add(_ title: String, _ ref: String) {
            branchPopup.addItem(withTitle: title)
            branchPopup.lastItem?.representedObject = ref
        }
        add("Current (HEAD)", "HEAD")
        add("All branches", "--all")
        for b in branches { add(b.name, b.name) }
        if let keep, let i = branchPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == keep }) {
            branchPopup.selectItem(at: i)
        }
    }

    @objc private func branchChanged() { resetAndLoad() }

    private func resetAndLoad() {
        generation += 1
        all = []; hasMore = true; loading = false
        applyFilter()
        loadMore()
    }

    private func loadMore() {
        guard hasMore, !loading else { return }
        loading = true
        let gen = generation, skip = all.count, ops = ctx.ops, ref = selectedRef, size = pageSize
        Task {
            let page = (try? await ops.log(limit: size, skip: skip, ref: ref)) ?? []
            guard gen == generation else { return }
            loading = false
            hasMore = page.count == size
            all += page
            applyFilter()
        }
    }

    private func applyFilter() {
        let selectedSha = table.selectedRow >= 0 && table.selectedRow < shown.count ? shown[table.selectedRow].sha : nil
        let q = filter.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        shown = q.isEmpty ? all : all.filter {
            $0.subject.lowercased().contains(q) || $0.author.lowercased().contains(q) || $0.sha.hasPrefix(q)
        }
        table.reloadData()
        if let s = selectedSha, let i = shown.firstIndex(where: { $0.sha == s }) {
            table.selectRowIndexes([i], byExtendingSelection: false)
        }
    }

    func controlTextDidChange(_ obj: Notification) { applyFilter() }

    // MARK: table

    func numberOfRows(in tableView: NSTableView) -> Int { tableView === table ? shown.count : files.count }

    func tableView(_ tv: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("c-" + (col?.identifier.rawValue ?? ""))
        let cell: NSTextField
        if let c = tv.makeView(withIdentifier: id, owner: self) as? NSTextField { cell = c } else {
            cell = NSTextField(labelWithString: "")
            cell.identifier = id
            cell.lineBreakMode = .byTruncatingTail
            cell.font = .systemFont(ofSize: 12)
        }
        if tv === filesTable {
            let f = files[row]
            let name = (f.path as NSString).lastPathComponent
            let dir = (f.path as NSString).deletingLastPathComponent
            let s = NSMutableAttributedString(string: name, attributes: [.foregroundColor: UI.statusColor(f.kind), .font: NSFont.systemFont(ofSize: 12)])
            if !dir.isEmpty { s.append(NSAttributedString(string: "  " + dir, attributes: [.foregroundColor: NSColor.secondaryLabelColor, .font: NSFont.systemFont(ofSize: 11)])) }
            cell.attributedStringValue = s
            return cell
        }
        if row >= shown.count - 30 { loadMore() }
        let c = shown[row]
        switch col?.identifier.rawValue {
        case "subject": cell.attributedStringValue = subjectString(c)
        case "author": cell.stringValue = c.author; cell.textColor = .secondaryLabelColor
        case "date": cell.stringValue = dateFormatter.string(from: c.date); cell.textColor = .secondaryLabelColor
        default:
            cell.stringValue = c.shortSha; cell.textColor = .secondaryLabelColor
            cell.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        }
        return cell
    }

    private func subjectString(_ c: CommitInfo) -> NSAttributedString {
        let s = NSMutableAttributedString()
        for r in c.refs {
            var name = r
            var color = NSColor.systemGreen
            if name.hasPrefix("HEAD -> ") { name = String(name.dropFirst(8)); color = .systemBlue }
            else if name == "HEAD" { color = .systemBlue }
            else if name.hasPrefix("tag: ") { name = String(name.dropFirst(5)); color = .systemOrange }
            else if name.contains("/") { color = .systemPurple }
            s.append(NSAttributedString(string: " \(name) ", attributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .medium), .foregroundColor: NSColor.labelColor,
                .backgroundColor: color.withAlphaComponent(0.35)]))
            s.append(NSAttributedString(string: " "))
        }
        s.append(NSAttributedString(string: c.subject, attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor]))
        return s
    }

    func tableViewSelectionDidChange(_ n: Notification) {
        guard (n.object as? NSTableView) === table else { return }
        guard table.selectedRow >= 0, table.selectedRow < shown.count else {
            files = []; filesTable.reloadData(); detail.string = ""; return
        }
        let c = shown[table.selectedRow]
        detailToken += 1
        let token = detailToken, ops = ctx.ops
        let header = "\(c.sha)\n\(c.author) <\(c.email)>  \(dateFormatter.string(from: c.date))\n\n\(c.fullMessage)"
        detail.string = header
        Task {
            let f = (try? await ops.show(commit: c.sha)) ?? []
            guard token == detailToken else { return }
            files = f
            filesTable.reloadData()
        }
    }

    @objc private func fileDoubleClicked() {
        let row = filesTable.clickedRow
        guard row >= 0, row < files.count, table.selectedRow >= 0, table.selectedRow < shown.count else { return }
        let f = files[row], c = shown[table.selectedRow], ops = ctx.ops, root = ctx.root
        let ctx = self.ctx
        Task {
            let parent = await ops.parent(of: c.sha)
            var left = ""
            if let parent { left = await ops.fileAt(ref: parent, path: f.oldPath ?? f.path) ?? "" }
            let right = await ops.fileAt(ref: c.sha, path: f.path) ?? ""
            ctx.showDiff(path: root + "/" + f.path, leftTitle: parent.map { String($0.prefix(7)) } ?? "(none)",
                         left: left, rightTitle: c.shortSha, right: right)
        }
    }
}
