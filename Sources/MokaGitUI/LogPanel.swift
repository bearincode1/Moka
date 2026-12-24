import AppKit
import MokaCore
import MokaGit

/// Graph dot cell.
final class GraphCell: NSView {
    var isHead = false, isMerge = false
    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let r = NSRect(x: bounds.midX - 4, y: bounds.midY - 4, width: 8, height: 8)
        let p = NSBezierPath(ovalIn: isMerge ? r.insetBy(dx: 0.75, dy: 0.75) : r)
        let c = isHead ? t.accent : t.secondaryText
        if isMerge { c.setStroke(); p.lineWidth = 1.5; p.stroke() } else { c.setFill(); p.fill() }
    }
}

/// Ref pills followed by the commit subject, drawn directly for speed.
final class SubjectCell: NSView {
    var subject = "" { didSet { needsDisplay = true } }
    var labels: [RefLabel] = [] { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let dark = t.isDark
        var x: CGFloat = 2
        let pillFont = UI.Font.monoUI(11)
        let limit = bounds.width * 0.6
        for l in labels {
            let attrs: [NSAttributedString.Key: Any] = [.font: pillFont, .foregroundColor: l.color(in: t)]
            let w = ceil((l.name as NSString).size(withAttributes: attrs).width) + 12
            if x + w > limit { break }
            let rect = NSRect(x: x, y: bounds.midY - 8, width: w, height: 16)
            l.color(in: t).withAlphaComponent(dark ? 0.16 : 0.10).setFill()
            let pill = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: UI.Radius.small, yRadius: UI.Radius.small)
            pill.fill()
            l.color(in: t).withAlphaComponent(0.45).setStroke(); pill.lineWidth = 1; pill.stroke()
            (l.name as NSString).draw(at: NSPoint(x: rect.minX + 6, y: rect.midY - (pillFont.ascender - pillFont.descender) / 2), withAttributes: attrs)
            x += w + 4
        }
        let para = NSMutableParagraphStyle(); para.lineBreakMode = .byTruncatingTail
        let font = UI.Font.ui(13)
        let h = ceil(font.ascender - font.descender)
        (subject as NSString).draw(in: NSRect(x: x + 2, y: bounds.midY - h / 2, width: max(0, bounds.width - x - 4), height: h),
                                   withAttributes: [.font: font, .foregroundColor: t.text, .paragraphStyle: para])
    }
}

final class FileRowCell: NSTableCellView {
    let icon = NSImageView()
    let label = NSTextField(labelWithString: "")
    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = NSUserInterfaceItemIdentifier("fileRow")
        icon.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingMiddle
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon); addSubview(label)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor), icon.widthAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}

@MainActor final class LogPanel: ThemedView, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSMenuDelegate {
    private let ctx: GitContext
    private let table = NSTableView()
    private let filesTable = NSTableView()
    private let filter = ChromeSearchField()
    private let branchPopup = FlatPopUpButton(frame: .zero, pullsDown: false)
    private let subjectLabel = ThemedLabel("", size: 13, weight: .semibold, role: .primary)   // heading face 17, set in build()
    private let metaLabel = ThemedLabel("", size: 13, role: .secondary)
    private let bodyLabel = ThemedLabel("", size: 13, role: .primary)
    private let hashLabel = ThemedLabel("", size: 11, role: .secondary)
    private var copyButton: RoastButton!
    private let filesHeader = ThemedLabel("", size: 13, role: .secondary)
    private let detailPane = ThemedView()
    private static let noSelection = "Select a commit to see its details"
    private let emptyDetail = ThemedLabel(LogPanel.noSelection, size: 13, role: .secondary)
    private var all: [CommitInfo] = []
    private var shown: [CommitInfo] = []
    private var files: [ChangedFile] = []
    private var remoteNames: Set<String> = ["origin", "upstream"]
    private var hasMore = true
    private var loading = false
    private var generation = 0
    private var detailToken = 0
    var pageSize = 300
    /// Page size while revealing a commit: deep history in a few git calls.
    var revealPageSize = 3000
    /// Pages the last reveal fetched.
    private(set) var revealPagesLoaded = 0
    /// Set while `reveal` pages through history; scrolling and reloads then leave the list alone.
    private var revealing = false
    /// File to select once the revealed commit's files load.
    private var pendingFilePath: String?
    /// The file whose history the list shows (absolute path), instead of a branch's commits.
    private(set) var historyPath: String?
    /// That file as each of its commits names it.
    private var revisions: [String: ChangedFile] = [:]
    /// The commit whose diff the history last opened: reading the list again does not open it again.
    private var shownRevision: String?
    private let historyLabel = ThemedLabel("", size: 12, weight: .medium, role: .primary)
    private var historyClose: FolioIconButton!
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
        filter.placeholderString = "Text or hash"
        filter.delegate = self
        filter.translatesAutoresizingMaskIntoConstraints = false
        filter.widthAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true
        branchPopup.isBordered = false
        branchPopup.font = UI.Font.monoUI(12)
        branchPopup.target = self
        branchPopup.action = #selector(branchChanged)
        let refresh = FolioIconButton(symbol: "arrow.clockwise", tip: "Refresh", target: self, action: #selector(refreshClicked))
        historyClose = FolioIconButton(symbol: "xmark", tip: "Back to All Commits", target: self, action: #selector(closeHistory))
        historyLabel.lineBreakMode = .byTruncatingMiddle
        historyLabel.isHidden = true; historyClose.isHidden = true
        let bar = ToolbarRow(left: [filter, branchPopup, historyLabel, historyClose], right: [refresh])
        let commitMenu = NSMenu()
        commitMenu.delegate = self
        table.menu = commitMenu

        for (id, title, w) in [("graph", "", 26.0), ("subject", "Subject", 380.0), ("author", "Author", 130.0), ("date", "Date", 100.0), ("sha", "Hash", 64.0)] {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title; c.width = w; c.minWidth = id == "graph" ? 26 : 50
            c.resizingMask = id == "subject" ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            table.addTableColumn(c)
        }
        table.headerView = nil
        table.dataSource = self; table.delegate = self
        GitKit.themeTable(table)
        table.intercellSpacing = NSSize(width: 4, height: 0)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle

        let fc = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("file"))
        filesTable.addTableColumn(fc)
        filesTable.headerView = nil
        filesTable.dataSource = self; filesTable.delegate = self
        GitKit.themeTable(filesTable)
        filesTable.target = self
        filesTable.doubleAction = #selector(fileDoubleClicked)

        // Details pane
        subjectLabel.font = UI.Font.heading(17)
        subjectLabel.lineBreakMode = .byWordWrapping; subjectLabel.maximumNumberOfLines = 0
        subjectLabel.isSelectable = true
        bodyLabel.lineBreakMode = .byWordWrapping; bodyLabel.maximumNumberOfLines = 0
        bodyLabel.isSelectable = true
        hashLabel.font = UI.Font.monoUI(12)
        hashLabel.lineBreakMode = .byTruncatingMiddle
        hashLabel.isSelectable = true
        copyButton = RoastButton.folio("Copy", .secondary, compact: true, target: self, action: #selector(copyHash))
        copyButton.setContentHuggingPriority(.required, for: .horizontal)
        let hashRow = NSStackView(views: [hashLabel, copyButton])
        hashRow.spacing = 8; hashRow.alignment = .centerY
        let head = NSStackView(views: [subjectLabel, metaLabel, hashRow, bodyLabel])
        head.orientation = .vertical; head.alignment = .leading; head.spacing = 6
        head.translatesAutoresizingMaskIntoConstraints = false
        for v in [subjectLabel, metaLabel, hashRow, bodyLabel] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; v.widthAnchor.constraint(equalTo: head.widthAnchor).isActive = true }
        let filesScroll = GitKit.scroll(filesTable)
        filesHeader.translatesAutoresizingMaskIntoConstraints = false
        emptyDetail.translatesAutoresizingMaskIntoConstraints = false
        emptyDetail.maximumNumberOfLines = 0
        emptyDetail.lineBreakMode = .byWordWrapping
        emptyDetail.alignment = .center
        emptyDetail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for v in [head, filesHeader, filesScroll, emptyDetail] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; detailPane.addSubview(v) }
        NSLayoutConstraint.activate([
            head.topAnchor.constraint(equalTo: detailPane.topAnchor, constant: 10),
            head.leadingAnchor.constraint(equalTo: detailPane.leadingAnchor, constant: 12),
            head.trailingAnchor.constraint(equalTo: detailPane.trailingAnchor, constant: -12),
            filesHeader.topAnchor.constraint(equalTo: head.bottomAnchor, constant: 10),
            filesHeader.leadingAnchor.constraint(equalTo: detailPane.leadingAnchor, constant: 12),
            filesHeader.trailingAnchor.constraint(equalTo: detailPane.trailingAnchor, constant: -12),
            filesScroll.topAnchor.constraint(equalTo: filesHeader.bottomAnchor, constant: 4),
            filesScroll.leadingAnchor.constraint(equalTo: detailPane.leadingAnchor),
            filesScroll.trailingAnchor.constraint(equalTo: detailPane.trailingAnchor),
            filesScroll.bottomAnchor.constraint(equalTo: detailPane.bottomAnchor),
            emptyDetail.centerXAnchor.constraint(equalTo: detailPane.centerXAnchor),
            emptyDetail.centerYAnchor.constraint(equalTo: detailPane.centerYAnchor),
            emptyDetail.widthAnchor.constraint(lessThanOrEqualTo: detailPane.widthAnchor, constant: -16),
        ])

        let listPane = ThemedView()
        GitKit.fill(GitKit.scroll(table), in: listPane)
        let main = PaneSplitView(sideBySide: true, position: .second(320))
        main.minimums = (240, 240)
        main.remember(as: "git.log")
        main.setPanes(listPane, detailPane)

        for v in [bar, main] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: topAnchor),
            bar.leadingAnchor.constraint(equalTo: leadingAnchor), bar.trailingAnchor.constraint(equalTo: trailingAnchor),
            main.topAnchor.constraint(equalTo: bar.bottomAnchor),
            main.leadingAnchor.constraint(equalTo: leadingAnchor), main.trailingAnchor.constraint(equalTo: trailingAnchor),
            main.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        showDetails(nil)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        table.reloadData()
        filesTable.reloadData()
    }

    // MARK: loading

    @objc private func refreshClicked() { reload() }

    func reload() {
        Task {
            await loadBranches()
            if !revealing { resetAndLoad() }
        }
    }

    private func loadBranches() async {
        let previous = selectedRef
        let branches = (try? await ctx.ops.branches()) ?? []
        remoteNames = Set(branches.filter(\.isRemote).compactMap { $0.name.split(separator: "/").first.map(String.init) }).union(["origin", "upstream"])
        populatePopup(branches: branches, keep: previous)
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
        guard !revealing else { return }
        Task { await loadPage() }
    }

    /// Fetches the next page into `all`. False when there was nothing to fetch or a reset superseded it.
    @discardableResult private func loadPage(size: Int? = nil) async -> Bool {
        guard hasMore, !loading else { return false }
        loading = true
        let gen = generation, skip = all.count, ops = ctx.ops, ref = selectedRef, size = size ?? pageSize
        if let historyPath {
            // Always from the first commit: Git cannot follow renames from the middle.
            let found = (try? await ops.fileHistory(historyPath, limit: skip + size)) ?? []
            guard gen == generation else { return false }
            loading = false
            hasMore = found.count == skip + size
            all = found.map(\.commit)
            revisions = Dictionary(found.map { ($0.commit.sha, $0.file) }, uniquingKeysWith: { a, _ in a })
            applyFilter()
            emptyDetail.stringValue = all.isEmpty ? "No commit has changed this file yet" : Self.noSelection
            return true
        }
        let page = (try? await ops.log(limit: size, skip: skip, ref: ref)) ?? []
        guard gen == generation else { return false }
        loading = false
        hasMore = page.count == size
        all += page
        applyFilter()
        return true
    }

    /// Shows commit `sha` of the current branch (HEAD): clears the filter, pages through history until it is
    /// loaded, selects and scrolls to it, then selects `path` among its files. False when HEAD's history lacks it.
    func reveal(sha: String, path: String?) async -> Bool {
        revealing = true
        defer { revealing = false }
        revealPagesLoaded = 0
        guard await ctx.ops.isAncestor(sha) else { return false }
        leaveHistory()
        if branchPopup.numberOfItems == 0 { await loadBranches() }
        if let i = branchPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == "HEAD" }) {
            branchPopup.selectItem(at: i)
        }
        filter.stringValue = ""
        generation += 1
        all = []; hasMore = true; loading = false
        applyFilter()
        while !all.contains(where: { $0.sha == sha }) {
            guard await loadPage(size: revealPageSize) else { break }
            revealPagesLoaded += 1
        }
        guard let row = shown.firstIndex(where: { $0.sha == sha }) else { return false }
        pendingFilePath = path
        table.deselectAll(nil)
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
        return true
    }

    // MARK: history of a file

    /// Lists the commits that changed a file, through its renames. Choosing one shows what it did to the file.
    func showHistory(of path: String) {
        historyPath = path
        shownRevision = nil
        historyLabel.stringValue = "History of \((path as NSString).lastPathComponent)"
        historyLabel.toolTip = path
        filter.stringValue = ""
        showsHistory(true)
        resetAndLoad()
    }

    func leaveHistory() {
        guard historyPath != nil else { return }
        historyPath = nil
        revisions = [:]
        emptyDetail.stringValue = Self.noSelection
        showsHistory(false)
    }

    @objc private func closeHistory() { leaveHistory(); reload() }

    private func showsHistory(_ on: Bool) {
        // The side panel has no room for the search as well, and one file's commits are few.
        branchPopup.isHidden = on; filter.isHidden = on
        historyLabel.isHidden = !on; historyClose.isHidden = !on
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard shown.indices.contains(table.clickedRow) else { return }
        for (title, action) in (historyPath == nil ? [] : [("Compare with Working Copy", #selector(compareWithDisk))]) + [("Copy Hash", #selector(copyClickedHash))] {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: ""); i.target = self
            menu.addItem(i)
        }
    }
    @objc private func copyClickedHash() {
        guard shown.indices.contains(table.clickedRow) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(shown[table.clickedRow].sha, forType: .string)
    }
    @objc private func compareWithDisk() { if shown.indices.contains(table.clickedRow) { compareWithWorkingCopy(shown[table.clickedRow]) } }

    func compareWithWorkingCopy(_ c: CommitInfo) {
        guard let path = historyPath, let file = revisions[c.sha] else { return }
        let ops = ctx.ops, ctx = ctx
        let versions: GitDiffRequest.Reload = { (await ops.versionAt(ref: c.sha, path: file.path), GitContext.readFile(path)) }
        Task {
            let (left, right) = await versions()
            ctx.showDiff(path: path, leftTitle: c.shortSha, left: left, rightTitle: "Working Copy", right: right, reload: versions)
        }
    }

    /// Selects the commit before or after the one on show; false at the end of the history.
    private func stepRevision(from sha: String, forward: Bool) -> Bool {
        guard let here = shown.firstIndex(where: { $0.sha == sha }), shown.indices.contains(here + (forward ? 1 : -1)) else { return false }
        let row = here + (forward ? 1 : -1)
        opensAtLastChange = !forward
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
        return true
    }
    private var opensAtLastChange = false

    var selectedCommitSha: String? {
        table.selectedRow >= 0 && table.selectedRow < shown.count ? shown[table.selectedRow].sha : nil
    }

    var selectedFilePath: String? {
        filesTable.selectedRow >= 0 && filesTable.selectedRow < files.count ? files[filesTable.selectedRow].path : nil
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

    func tableView(_ tv: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { GitKit.rowView(tv) }

    private func textCell(_ tv: NSTableView, id: String, mono: Bool = false) -> NSTextField {
        let uid = NSUserInterfaceItemIdentifier(id)
        if let c = tv.makeView(withIdentifier: uid, owner: self) as? NSTextField { return c }
        let c = ThemedLabel("", size: 13, role: .secondary)
        if mono { c.font = UI.Font.monoUI(12) }
        c.identifier = uid
        return c
    }

    func tableView(_ tv: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        if tv === filesTable {
            let uid = NSUserInterfaceItemIdentifier("fileRow")
            let cell = (tv.makeView(withIdentifier: uid, owner: self) as? FileRowCell) ?? FileRowCell()
            let f = files[row]
            cell.icon.image = FileIcon.image(for: f.path, in: tv)
            cell.label.attributedStringValue = GitStyle.fileString(path: f.path, code: GitStyle.statusCode(f.kind), in: tv)
            return cell
        }
        if row >= shown.count - 30 { loadMore() }
        let c = shown[row]
        switch col?.identifier.rawValue {
        case "graph":
            let uid = NSUserInterfaceItemIdentifier("graph")
            let g = (tv.makeView(withIdentifier: uid, owner: self) as? GraphCell) ?? { let g = GraphCell(); g.identifier = uid; return g }()
            g.isHead = c.refs.contains { $0.hasPrefix("HEAD") }
            g.isMerge = c.parents.count > 1
            g.needsDisplay = true
            return g
        case "subject":
            let uid = NSUserInterfaceItemIdentifier("subject")
            let s = (tv.makeView(withIdentifier: uid, owner: self) as? SubjectCell) ?? { let s = SubjectCell(); s.identifier = uid; return s }()
            s.labels = RefLabel.parse(c.refs, remotes: remoteNames)
            s.subject = c.subject
            return s
        case "author":
            let l = textCell(tv, id: "author"); l.stringValue = c.author; return l
        case "date":
            let l = textCell(tv, id: "date"); l.stringValue = RelativeDate.string(from: c.date)
            l.toolTip = dateFormatter.string(from: c.date); return l
        default:
            let l = textCell(tv, id: "sha", mono: true); l.stringValue = c.shortSha; return l
        }
    }

    func tableViewSelectionDidChange(_ n: Notification) {
        guard (n.object as? NSTableView) === table else { return }
        guard table.selectedRow >= 0, table.selectedRow < shown.count else { showDetails(nil); return }
        let c = shown[table.selectedRow]
        showDetails(c)
        detailToken += 1
        let token = detailToken, ops = ctx.ops
        Task {
            let f = (try? await ops.show(commit: c.sha)) ?? []
            guard token == detailToken else { return }
            files = f
            filesHeader.stringValue = "\(f.count) file\(f.count == 1 ? "" : "s") changed"
            filesTable.reloadData()
            if let p = pendingFilePath, let i = f.firstIndex(where: { $0.path == p }) {
                filesTable.selectRowIndexes([i], byExtendingSelection: false)
                filesTable.scrollRowToVisible(i)
            }
            pendingFilePath = nil
            guard historyPath != nil, ctx.onShowDiff != nil, shownRevision != c.sha,
                  let i = f.firstIndex(where: { $0.path == revisions[c.sha]?.path }) else { return }
            shownRevision = c.sha
            showFile(i, atLastChange: opensAtLastChange)
            opensAtLastChange = false
        }
    }

    private func showDetails(_ c: CommitInfo?) {
        for v in [subjectLabel, metaLabel, bodyLabel, hashLabel, filesHeader, copyButton] as [NSView] { v.isHidden = c == nil }
        emptyDetail.isHidden = c != nil
        files = []; filesTable.reloadData()
        guard let c else { return }
        subjectLabel.stringValue = c.subject
        metaLabel.stringValue = "\(c.author)  ·  \(dateFormatter.string(from: c.date))"
        hashLabel.stringValue = c.sha
        bodyLabel.stringValue = c.body
        bodyLabel.isHidden = c.body.isEmpty
        filesHeader.stringValue = ""
    }

    @objc private func copyHash() {
        guard table.selectedRow >= 0, table.selectedRow < shown.count else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(shown[table.selectedRow].sha, forType: .string)
    }

    @objc private func fileDoubleClicked() { showFile(filesTable.clickedRow) }
    /// Shows a file of the chosen commit as a double-click does, for tests.
    func showFileForTesting(_ row: Int) -> Bool { showFile(row) }

    /// Selects the file of the chosen commit and shows its diff; false when there is none at `row`.
    @discardableResult
    private func showFile(_ row: Int, atLastChange: Bool = false) -> Bool {
        guard files.indices.contains(row), table.selectedRow >= 0, table.selectedRow < shown.count else { return false }
        filesTable.selectRowIndexes([row], byExtendingSelection: false)
        filesTable.scrollRowToVisible(row)
        let f = files[row], c = shown[table.selectedRow], ops = ctx.ops, root = ctx.root
        let all = files.map(\.path)
        let ctx = self.ctx
        let inHistory = historyPath != nil && revisions[c.sha]?.path == f.path
        Task { [weak self] in
            let parent = await ops.parent(of: c.sha)
            var left: String? = ""
            if let parent { left = await ops.versionAt(ref: parent, path: f.oldPath ?? f.path) }
            let right = await ops.versionAt(ref: c.sha, path: f.path)
            ctx.showDiff(path: root + "/" + f.path, leftTitle: parent.map { String($0.prefix(7)) } ?? "(none)",
                         left: left, rightTitle: c.shortSha, right: right, atLastChange: atLastChange, step: { [weak self] forward in
                // Not once another commit was chosen: its files are other files.
                guard let self else { return false }
                if inHistory { return self.historyPath != nil && self.stepRevision(from: c.sha, forward: forward) }
                guard self.files.map(\.path) == all else { return false }
                return self.showFile(row + (forward ? 1 : -1), atLastChange: !forward)
            })
        }
        return true
    }
}
