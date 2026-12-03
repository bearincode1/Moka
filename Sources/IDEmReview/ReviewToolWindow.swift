import AppKit
import IDEmCore
import IDEmGit
import IDEmGitUI

/// Minimal multi-column, attributed-text table used by the review panel.
@MainActor final class TextTable: NSScrollView, NSTableViewDataSource, NSTableViewDelegate {
    let table = NSTableView()
    var rows: [[NSAttributedString]] = [] { didSet { table.reloadData() } }
    var onSelect: ((Int?) -> Void)?
    var onDoubleClick: ((Int) -> Void)?

    init(columns: [(title: String, width: CGFloat)], rowHeight: CGFloat, header: Bool = true) {
        super.init(frame: .zero)
        for (i, c) in columns.enumerated() {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c\(i)"))
            col.title = c.title
            col.width = c.width
            col.resizingMask = i == columns.count - 1 ? .autoresizingMask : .userResizingMask
            table.addTableColumn(col)
        }
        table.headerView = header ? NSTableHeaderView() : nil
        table.rowHeight = rowHeight
        UIStyle.styleTable(table); table.rowHeight = rowHeight
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(doubleClicked)
        documentView = table
        hasVerticalScroller = true
        borderType = .noBorder
        drawsBackground = false
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.defaultLow, for: .vertical)
        setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    }
    required init?(coder: NSCoder) { fatalError() }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let idx = Int(tableColumn.identifier.rawValue.dropFirst()), row < rows.count,
              idx < rows[row].count else { return nil }
        let id = NSUserInterfaceItemIdentifier("cell")
        let f: NSTextField
        if let r = tableView.makeView(withIdentifier: id, owner: nil) as? NSTextField { f = r }
        else {
            f = NSTextField(labelWithString: "")
            f.identifier = id
            f.lineBreakMode = .byTruncatingTail
            f.maximumNumberOfLines = 0
            f.cell?.wraps = false
            f.cell?.truncatesLastVisibleLine = true
        }
        f.attributedStringValue = rows[row][idx]
        return f
    }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { FlatRowView() }
    func tableViewSelectionDidChange(_ notification: Notification) {
        let r = table.selectedRow
        onSelect?(r >= 0 ? r : nil)
    }
    @objc private func doubleClicked() { if table.clickedRow >= 0 { onDoubleClick?(table.clickedRow) } }
}

@MainActor public final class ReviewToolWindow: ThemedView, NSTextViewDelegate, NSSplitViewDelegate {
    public var onOpenFile: ((String, Int) -> Void)?
    public var onCheckoutInWorktree: ((_ branch: String, _ remoteRef: String) -> Void)?

    private var worktree: String
    private var settings: AppSettings
    private var backend: ReviewBackend?
    private var backendLoaded = false
    private var prs: [PullRequestSummary] = []
    private var selected: PullRequestSummary?
    private var details: PullRequestDetails?
    private var filter: ReviewListFilter = .open
    private var loadToken = 0, detailToken = 0
    private var busyCount = 0

    private let filterControl = FlatPopUpButton(frame: .zero, pullsDown: false)
    private let split = ThemedSplitView()
    private var listPane: NSView!
    private var didPositionSplit = false
    private var listWidthPref: NSLayoutConstraint!
    private var listHeightPref: NSLayoutConstraint!
    private let listTable = TextTable(columns: [("Pull Requests", 300)], rowHeight: 40, header: false)
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let titleLabel = NSTextField(wrappingLabelWithString: "Select a pull request")
    private let metaLabel = NSTextField(labelWithString: "")
    private let descView = NSTextView()
    private let descScroll = NSScrollView()
    private let filesTable = TextTable(columns: [("", 28), ("File", 420), ("+/-", 90)], rowHeight: 18)
    private let commentsView = NSTextView()
    private let commentsScroll = NSScrollView()
    private var buttons: [NSButton] = []
    private var browserBtn, checkoutBtn, commentBtn, approveBtn, mergeBtn, refreshBtn: NSButton!

    public init(worktreePath: String, settings: AppSettings) {
        self.worktree = worktreePath
        self.settings = settings
        super.init(frame: NSRect(x: 0, y: 0, width: 900, height: 520))
        build()
    }

    private var didInitialLoad = false
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, !didInitialLoad { didInitialLoad = true; refresh() }
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Public API
    public func setWorktree(_ path: String) {
        guard path != worktree else { return }
        worktree = path
        backend = nil; backendLoaded = false
        prs = []; selected = nil; details = nil
        reloadListUI(); showDetails()
        refresh()
    }

    public func apply(settings: AppSettings) { self.settings = settings }

    public func refresh() {
        loadToken += 1
        let token = loadToken
        let wt = worktree, f = filter
        setStatus("Loading…")
        begin()
        Task { [weak self] in
            var be = await self?.currentBackend()
            if be == nil, let s = self, !s.backendLoaded {
                be = await ReviewBackendFactory.detect(worktree: wt)
            }
            guard let self else { return }
            guard token == self.loadToken else { self.end(); return }
            if be != nil { self.backend = be; self.backendLoaded = true }
            guard let be else {
                self.end(); self.prs = []; self.reloadListUI()
                self.backendLoaded = true
                self.setStatus("No GitHub or GitLab \"origin\" remote was detected for this worktree.")
                return
            }
            do {
                let list = try await be.list(state: f)
                guard token == self.loadToken else { self.end(); return }
                self.prs = list
                self.reloadListUI()
                self.setStatus(list.isEmpty ? "No \(be.provider.requestNoun.lowercased()) found." : "")
                self.titleLabel.stringValue = "Select a \(be.provider == .github ? "pull request" : "merge request")"
                if let sel = self.selected, let again = list.first(where: { $0.number == sel.number }),
                   let row = list.firstIndex(of: again) {
                    self.listTable.table.selectRowIndexes([row], byExtendingSelection: false)
                }
            } catch {
                guard token == self.loadToken else { self.end(); return }
                self.prs = []; self.reloadListUI()
                self.setStatus(error.localizedDescription)
            }
            self.end()
        }
    }

    private func currentBackend() -> ReviewBackend? { backend }

    // MARK: Layout
    private func build() {
        filterControl.addItems(withTitles: ReviewListFilter.allCases.map(\.title))
        filterControl.selectItem(at: 0)
        filterControl.target = self
        filterControl.action = #selector(filterChanged)
        filterControl.controlSize = .small
        filterControl.font = UI.Font.body()
        filterControl.isBordered = false
        filterControl.setContentHuggingPriority(.required, for: .horizontal)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.textColor = UI.dynamic { $0.secondaryText }
        statusLabel.font = UI.Font.caption()
        statusLabel.maximumNumberOfLines = 0
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        statusLabel.setContentHuggingPriority(.required, for: .vertical)

        listTable.onSelect = { [weak self] row in self?.selectRow(row) }

        let filterSpacer = NSView(); filterSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        refreshBtn = ToolbarIconButton(symbol: "arrow.clockwise", tip: "Refresh", target: self, action: #selector(refreshPressed))
        let filterRow = NSStackView(views: [filterControl, spinner, filterSpacer, refreshBtn])
        filterRow.orientation = .horizontal
        let left = NSStackView(views: [filterRow, listTable, statusLabel])
        left.orientation = .vertical
        left.alignment = .leading
        left.distribution = .fill
        left.spacing = UI.Space.s
        left.edgeInsets = NSEdgeInsets(top: UI.Space.s, left: UI.Space.s, bottom: UI.Space.s, right: UI.Space.s)
        for v in [filterRow, listTable, statusLabel] as [NSView] {
            v.widthAnchor.constraint(equalTo: left.widthAnchor, constant: -2 * UI.Space.s).isActive = true
        }
        listTable.setContentHuggingPriority(.init(1), for: .vertical)
        left.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).withPriority(.init(300)).isActive = true

        titleLabel.font = UI.Font.base(.semibold)
        titleLabel.maximumNumberOfLines = 3
        titleLabel.isSelectable = true
        metaLabel.textColor = UI.dynamic { $0.secondaryText }
        metaLabel.font = UI.Font.caption()
        metaLabel.lineBreakMode = .byTruncatingTail

        // Compact icon actions (PhpStorm-style) so the row fits a docked side panel.
        browserBtn = ToolbarIconButton(symbol: "safari", tip: "Open in Browser", target: self, action: #selector(openInBrowser))
        checkoutBtn = ToolbarIconButton(symbol: "arrow.triangle.branch", tip: "Check Out in Worktree", target: self, action: #selector(checkoutInWorktree))
        commentBtn = ToolbarIconButton(symbol: "text.bubble", tip: "Comment…", target: self, action: #selector(addComment))
        approveBtn = ToolbarIconButton(symbol: "checkmark.seal", tip: "Approve", target: self, action: #selector(approve))
        mergeBtn = ToolbarIconButton(symbol: "arrow.triangle.merge", tip: "Merge…", target: self, action: #selector(merge))
        buttons = [browserBtn, checkoutBtn, commentBtn, approveBtn, mergeBtn, refreshBtn]
        let buttonRow = NSStackView(views: [browserBtn, checkoutBtn, commentBtn, approveBtn, mergeBtn])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 2

        configureTextView(descView, in: descScroll)
        configureTextView(commentsView, in: commentsScroll)
        commentsView.delegate = self
        descScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 60).isActive = true
        descScroll.setContentHuggingPriority(.init(100), for: .vertical)
        filesTable.heightAnchor.constraint(greaterThanOrEqualToConstant: 70).isActive = true
        filesTable.setContentHuggingPriority(.init(100), for: .vertical)
        commentsScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true
        commentsScroll.setContentHuggingPriority(.init(50), for: .vertical)
        filesTable.onDoubleClick = { [weak self] row in self?.openDiff(row: row) }

        let descHeader = sectionLabel("Description"), filesHeader = sectionLabel("Changed files (double-click for diff)")
        let commentsHeader = sectionLabel("Comments")
        let right = NSStackView(views: [titleLabel, metaLabel, buttonRow, descHeader, descScroll,
                                        filesHeader, filesTable, commentsHeader, commentsScroll])
        right.orientation = .vertical
        right.alignment = .leading
        right.distribution = .fill
        right.spacing = 5
        right.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        for v in [titleLabel, metaLabel, descScroll, filesTable, commentsScroll] as [NSView] {
            v.widthAnchor.constraint(equalTo: right.widthAnchor, constant: -16).isActive = true
        }
        right.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).withPriority(.init(300)).isActive = true
        // Stack views hug at 750 by default; let the split (not the content) decide the sizes.
        for st in [left, right, filterRow, buttonRow] {
            st.setHuggingPriority(.defaultLow, for: .horizontal); st.setClippingResistancePriority(.defaultLow, for: .horizontal)
            st.setHuggingPriority(.defaultLow, for: .vertical); st.setClippingResistancePriority(.defaultLow, for: .vertical)
        }

        split.isVertical = true
        split.delegate = self
        split.translatesAutoresizingMaskIntoConstraints = false
        split.addArrangedSubview(left)
        split.addArrangedSubview(right)
        split.setHoldingPriority(.init(260), forSubviewAt: 0)
        split.setHoldingPriority(.init(240), forSubviewAt: 1)
        listPane = left
        addSubview(split)
        listWidthPref = left.widthAnchor.constraint(equalToConstant: 320).withPriority(.init(400))
        listHeightPref = left.heightAnchor.constraint(equalToConstant: 220).withPriority(.init(400))
        NSLayoutConstraint.activate([
            split.leadingAnchor.constraint(equalTo: leadingAnchor), split.trailingAnchor.constraint(equalTo: trailingAnchor),
            split.topAnchor.constraint(equalTo: topAnchor), split.bottomAnchor.constraint(equalTo: bottomAnchor),
            listWidthPref,
        ])
        updateButtons()
    }

    /// Side by side when wide (bottom dock); list above details when docked narrow on the left/right.
    public override func layout() {
        super.layout()
        let wantVertical = bounds.width >= 760
        guard bounds.width > 0, bounds.height > 0, split.isVertical != wantVertical || !didPositionSplit else { return }
        didPositionSplit = true
        split.isVertical = wantVertical
        listWidthPref.isActive = wantVertical
        listHeightPref.constant = max(140, min(260, bounds.height * 0.3))
        listHeightPref.isActive = !wantVertical
        split.adjustSubviews()
        let target = wantVertical ? listWidthPref.constant : listHeightPref.constant
        DispatchQueue.main.async { [weak self] in self?.split.setPosition(target, ofDividerAt: 0) }
    }

    public func splitViewDidResizeSubviews(_ notification: Notification) {
        guard NSEvent.pressedMouseButtons != 0, let p = listPane else { return }
        if split.isVertical, p.frame.width > 150 { listWidthPref.constant = p.frame.width }
        if !split.isVertical, p.frame.height > 100 { listHeightPref.constant = p.frame.height }
    }
    public func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt i: Int) -> CGFloat { splitView.isVertical ? 200 : 100 }
    public func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt i: Int) -> CGFloat {
        splitView.isVertical ? splitView.bounds.width - 260 : splitView.bounds.height - 200
    }

    private func makeButton(_ title: String, _ action: Selector) -> NSButton {
        FlatButton(title: title, style: .secondary, size: .small, target: self, action: action)
    }
    private func sectionLabel(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithString: s.capitalized)
        l.font = UI.Font.caption(.semibold)
        l.textColor = UI.dynamic { $0.secondaryText }
        return l
    }
    private func configureTextView(_ tv: NSTextView, in scroll: NSScrollView) {
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = false
        tv.font = .systemFont(ofSize: 12)
        tv.textContainerInset = NSSize(width: 4, height: 4)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        scroll.documentView = tv
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
    }

    // MARK: Busy / status
    private func begin() { busyCount += 1; spinner.startAnimation(nil); updateButtons() }
    private func end() { busyCount = max(0, busyCount - 1); if busyCount == 0 { spinner.stopAnimation(nil) }; updateButtons() }
    private func setStatus(_ s: String) { statusLabel.stringValue = s; statusLabel.isHidden = s.isEmpty }
    private func updateButtons() {
        let has = selected != nil
        let idle = busyCount == 0
        let open = selected?.state == "open"
        browserBtn?.isEnabled = has
        checkoutBtn?.isEnabled = has && idle
        commentBtn?.isEnabled = has && idle
        approveBtn?.isEnabled = has && idle && open
        mergeBtn?.isEnabled = has && idle && open
        refreshBtn?.isEnabled = true
    }

    // MARK: List
    @objc private func filterChanged() {
        filter = ReviewListFilter.allCases[max(0, filterControl.indexOfSelectedItem)]
        refresh()
    }
    @objc private func refreshPressed() { refresh(); if selected != nil { loadDetails() } }

    private func reloadListUI() {
        listTable.rows = prs.map { [Self.listCell($0)] }
        if let s = selected, let row = prs.firstIndex(where: { $0.number == s.number }) {
            listTable.table.selectRowIndexes([row], byExtendingSelection: false)
        }
    }

    static func listCell(_ p: PullRequestSummary) -> NSAttributedString {
        let out = NSMutableAttributedString()
        func add(_ s: String, _ color: NSColor = .labelColor, bold: Bool = false, size: CGFloat = 12) {
            out.append(NSAttributedString(string: s, attributes: [
                .foregroundColor: color, .font: bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size)]))
        }
        add("#\(p.number) ", UI.dynamic { $0.secondaryText })
        if p.isDraft { add("DRAFT ", UI.Status.neutral, bold: true, size: 10) }
        add(p.title, .labelColor, bold: true)
        add("\n")
        switch p.checksStatus {
        case "success": add("● ", UI.Status.success, size: 10)
        case "failure": add("● ", UI.Status.danger, size: 10)
        case "pending": add("● ", UI.Status.warning, size: 10)
        default: break
        }
        switch p.reviewDecision {
        case "approved": add("✓ approved  ", UI.Status.success, size: 10)
        case "changes_requested": add("✗ changes requested  ", UI.Status.danger, size: 10)
        default: break
        }
        add("\(p.author)  \(p.sourceBranch) → \(p.targetBranch)", UI.dynamic { $0.secondaryText }, size: 10)
        if p.state != "open" { add("  [\(p.state)]", UI.dynamic { $0.secondaryText }, size: 10) }
        return out
    }

    private func selectRow(_ row: Int?) {
        guard let row, row < prs.count else {
            selected = nil; details = nil; showDetails(); return
        }
        selected = prs[row]
        details = nil
        showDetails()
        loadDetails()
    }

    // MARK: Details
    private func loadDetails() {
        guard let be = backend, let sel = selected else { return }
        detailToken += 1
        let token = detailToken
        begin()
        Task { [weak self] in
            do {
                let d = try await be.details(number: sel.number)
                guard let self, token == self.detailToken else { self?.end(); return }
                self.details = d
                self.selected = d.summary
                self.showDetails()
            } catch {
                if let self, token == self.detailToken { self.showError(error) }
            }
            self?.end()
        }
    }

    private func showDetails() {
        updateButtons()
        guard let sel = selected else {
            titleLabel.stringValue = backend.map { "Select a \($0.provider == .github ? "pull request" : "merge request")" } ?? "Select a pull request"
            metaLabel.stringValue = ""
            descView.string = ""; filesTable.rows = []; commentsView.string = ""
            return
        }
        let s = details?.summary ?? sel
        titleLabel.stringValue = "#\(s.number)  \(s.title)"
        var meta = "\(s.author)  ·  \(s.sourceBranch) → \(s.targetBranch)  ·  \(s.state)"
        if s.isDraft { meta += "  ·  draft" }
        if let c = s.checksStatus { meta += "  ·  checks: \(c)" }
        if let r = s.reviewDecision { meta += "  ·  \(r.replacingOccurrences(of: "_", with: " "))" }
        metaLabel.stringValue = meta
        guard let d = details else {
            descView.string = "Loading…"; filesTable.rows = []; commentsView.string = ""
            return
        }
        let body = MarkdownLite.strip(d.body)
        descView.string = body.isEmpty ? "(no description)" : body
        filesTable.rows = d.files.map { f in
            let color: NSColor = f.status == "A" ? UI.Status.success : f.status == "D" ? UI.Status.danger : UI.Status.info
            let counts = NSMutableAttributedString(string: "+\(f.additions) ", attributes: [.foregroundColor: UI.Status.success])
            counts.append(NSAttributedString(string: "-\(f.deletions)", attributes: [.foregroundColor: UI.Status.danger]))
            return [NSAttributedString(string: f.status, attributes: [.foregroundColor: color, .font: NSFont.boldSystemFont(ofSize: 11)]),
                    NSAttributedString(string: f.path, attributes: [.font: NSFont.systemFont(ofSize: 12)]), counts]
        }
        commentsView.textStorage?.setAttributedString(Self.commentsText(d.comments, worktree: worktree))
    }

    static func commentsText(_ comments: [ReviewComment], worktree: String) -> NSAttributedString {
        let out = NSMutableAttributedString()
        if comments.isEmpty {
            return NSAttributedString(string: "(no comments)", attributes: [.foregroundColor: UI.dynamic { $0.secondaryText }])
        }
        let df = DateFormatter(); df.dateStyle = .medium; df.timeStyle = .short
        let sorted = comments.sorted { ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) }
        for c in sorted {
            out.append(NSAttributedString(string: c.author, attributes: [.font: NSFont.boldSystemFont(ofSize: 12)]))
            if let d = c.createdAt {
                out.append(NSAttributedString(string: "  \(df.string(from: d))", attributes: [
                    .font: NSFont.systemFont(ofSize: 10), .foregroundColor: UI.dynamic { $0.secondaryText }]))
            }
            if c.isResolved == true {
                out.append(NSAttributedString(string: "  (resolved)", attributes: [
                    .font: NSFont.systemFont(ofSize: 10), .foregroundColor: UI.Status.success]))
            }
            out.append(NSAttributedString(string: "\n"))
            if let p = c.path {
                let abs = (worktree as NSString).appendingPathComponent(p)
                var comps = URLComponents(); comps.scheme = "idem-open"; comps.host = "file"
                comps.queryItems = [URLQueryItem(name: "path", value: abs), URLQueryItem(name: "line", value: String(max(1, c.line ?? 1)))]
                var attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)]
                if let u = comps.url { attrs[.link] = u }
                out.append(NSAttributedString(string: "\(p)\(c.line.map { ":\($0)" } ?? "")\n", attributes: attrs))
            }
            out.append(NSAttributedString(string: MarkdownLite.strip(c.body) + "\n\n", attributes: [
                .font: NSFont.systemFont(ofSize: 12), .foregroundColor: UI.dynamic { $0.text }]))
        }
        return out
    }

    public func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let url = link as? URL, url.scheme == "idem-open",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let path = items.first(where: { $0.name == "path" })?.value else { return false }
        let line = Int(items.first(where: { $0.name == "line" })?.value ?? "1") ?? 1
        onOpenFile?(path, max(0, line - 1))
        return true
    }

    // MARK: Actions
    @objc private func openInBrowser() {
        if let s = selected, let u = URL(string: s.url) { NSWorkspace.shared.open(u) }
    }

    @objc private func checkoutInWorktree() {
        guard let s = selected else { return }
        onCheckoutInWorktree?(s.sourceBranch, "origin/\(s.sourceBranch)")
    }

    @objc private func addComment() {
        guard let be = backend, let s = selected else { return }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 130))
        let tv = NSTextView(frame: scroll.bounds)
        tv.isRichText = false
        tv.font = .systemFont(ofSize: 12)
        tv.isVerticallyResizable = true
        tv.autoresizingMask = [.width]
        scroll.documentView = tv
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let alert = NSAlert()
        alert.messageText = "Comment on #\(s.number)"
        alert.accessoryView = scroll
        alert.addButton(withTitle: "Comment")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = tv
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let text = tv.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        perform { try await be.comment(number: s.number, body: text) } then: { [weak self] in self?.loadDetails() }
    }

    @objc private func approve() {
        guard let be = backend, let s = selected else { return }
        perform { try await be.approve(number: s.number) } then: { [weak self] in self?.refresh(); self?.loadDetails() }
    }

    @objc private func merge() {
        guard let be = backend, let s = selected else { return }
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 200, height: 26))
        popup.addItems(withTitles: MergeMethod.allCases.map { $0.rawValue.capitalized })
        let alert = NSAlert()
        alert.messageText = "Merge #\(s.number)?"
        alert.informativeText = "\(s.title)\n\(s.sourceBranch) → \(s.targetBranch)\n\nThis changes the remote repository."
        alert.accessoryView = popup
        alert.addButton(withTitle: "Merge")
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let method = MergeMethod.allCases[max(0, popup.indexOfSelectedItem)]
        perform { try await be.merge(number: s.number, method: method) } then: { [weak self] in self?.refresh() }
    }

    private func perform(_ op: @escaping @Sendable () async throws -> Void, then: @escaping @MainActor () -> Void) {
        begin()
        Task { [weak self] in
            do { try await op(); self?.end(); then() }
            catch { self?.end(); self?.showError(error) }
        }
    }

    private func showError(_ error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "\(backend?.provider.displayName ?? "Review") operation failed"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "OK")
        if let w = window { alert.beginSheetModal(for: w, completionHandler: nil) } else { alert.runModal() }
    }

    // MARK: Diff
    private func openDiff(row: Int) {
        guard let d = details, row < d.files.count, let be = backend else { return }
        let file = d.files[row]
        let s = d.summary
        let wt = worktree, settings = settings
        begin()
        Task { [weak self] in
            let (left, right, leftTitle, rightTitle) = await Self.loadSides(
                backend: be, summary: s, file: file, worktree: wt)
            self?.end()
            DiffWindow.show(title: "#\(s.number) \(file.path)", leftTitle: leftTitle, left: left,
                            rightTitle: rightTitle, right: right,
                            language: Language.detect(path: file.path), settings: settings)
        }
    }

    /// Prefers real file contents from git refs (after a read-only fetch); falls back to the unified diff.
    nonisolated static func loadSides(backend: ReviewBackend, summary s: PullRequestSummary, file: ChangedPRFile,
                                      worktree: String) async -> (String, String, String, String) {
        let runner = ShellCLIRunner()
        func git(_ args: [String]) async -> String? {
            guard let r = try? await runner.run("git", args, cwd: worktree), r.succeeded else { return nil }
            return r.stdout
        }
        let refSpec = s.sourceBranch
        if await git(["fetch", "origin", refSpec]) != nil,
           let head = await git(["rev-parse", "FETCH_HEAD"])?.trimmingCharacters(in: .whitespacesAndNewlines),
           await git(["fetch", "origin", s.targetBranch]) != nil,
           let tip = await git(["rev-parse", "FETCH_HEAD"])?.trimmingCharacters(in: .whitespacesAndNewlines),
           let base = await git(["merge-base", tip, head])?.trimmingCharacters(in: .whitespacesAndNewlines) {
            let old = file.status == "A" ? "" : (await git(["show", "\(base):\(file.path)"]) ?? "")
            let new = file.status == "D" ? "" : (await git(["show", "\(head):\(file.path)"]) ?? "")
            return (old, new, "\(s.targetBranch) (base)", "#\(s.number) (\(s.sourceBranch))")
        }
        if let diff = try? await backend.diff(number: s.number),
           let sec = UnifiedDiff.sections(diff).first(where: { $0.path == file.path }) {
            let r = UnifiedDiff.reconstruct(sec.text)
            return (r.old, r.new, "\(s.targetBranch) (diff only)", "#\(s.number) (diff only)")
        }
        return ("", "", "base", "head")
    }
}

private extension NSLayoutConstraint {
    func withPriority(_ p: NSLayoutConstraint.Priority) -> NSLayoutConstraint { priority = p; return self }
}
