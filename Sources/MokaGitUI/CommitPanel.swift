import AppKit
import MokaCore
import MokaGit

@MainActor final class CommitNode: NSObject {
    enum Group: Int { case changes, unversioned
        var title: String { ["Changes", "Unversioned Files"][rawValue] }
    }
    enum NodeKind { case group, dir, file }
    let group: Group
    let nodeKind: NodeKind
    var title: String
    var entry: StatusEntry?
    var children: [CommitNode] = []
    init(group: Group, kind: NodeKind, title: String = "", entry: StatusEntry? = nil) {
        self.group = group; self.nodeKind = kind; self.title = title; self.entry = entry
    }
    var isFile: Bool { nodeKind == .file }
    /// Stable identity used to keep expansion state across reloads.
    var key: String { "\(group.rawValue):\(nodeKind):\(title)" }
    /// All file nodes at or below this node.
    var files: [CommitNode] { isFile ? [self] : children.flatMap(\.files) }
    /// Checked == staged in the index.
    var state: NSControl.StateValue {
        if let e = entry { return e.isStaged ? .on : .off }
        let fs = files
        let on = fs.filter { $0.entry?.isStaged == true }.count
        return on == 0 ? .off : (on == fs.count ? .on : .mixed)
    }
    /// One-letter status for `UIStyle.statusColor`.
    var code: String {
        guard let e = entry else { return "" }
        if e.isUntracked { return "?" }
        if e.isConflicted { return "C" }
        switch e.hasWorktreeChanges ? e.worktree : e.index {
        case "A": return "A"
        case "D": return "D"
        case "R": return "R"
        default: return "M"
        }
    }
}

/// Outline view that reports Space (open diff).
final class CommitOutlineView: OverflowOutlineView {
    var onSpace: (() -> Void)?
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49, event.modifierFlags.intersection([.command, .option, .control]).isEmpty { onSpace?() } else { super.keyDown(with: event) }
    }
}

final class ChangeCell: NSTableCellView {
    let check = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    let icon = NSImageView()
    let name = NSTextField(labelWithString: "")
    let secondary = ThemedLabel("", size: 11, role: .secondary)
    static let spacing: CGFloat = 4
    static let iconWidth: CGFloat = 16
    /// Width of the small checkbox every row starts with.
    static let checkWidth: CGFloat = {
        let b = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        b.controlSize = .small
        return ceil(b.fittingSize.width)
    }()
    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = NSUserInterfaceItemIdentifier("ChangeCell")
        check.controlSize = .small
        check.allowsMixedState = true
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: Self.iconWidth).isActive = true
        // One line each; the outline widens to the longest row and scrolls sideways instead of wrapping.
        name.lineBreakMode = .byClipping
        secondary.lineBreakMode = .byClipping
        let st = NSStackView(views: [check, icon, name, secondary])
        st.alignment = .centerY
        st.spacing = Self.spacing
        st.translatesAutoresizingMaskIntoConstraints = false
        addSubview(st)
        NSLayoutConstraint.activate([
            st.leadingAnchor.constraint(equalTo: leadingAnchor),
            st.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            st.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    /// Width the cell needs to show a row's content in full.
    static func width(showsIcon: Bool, name: NSAttributedString, secondary: NSAttributedString) -> CGFloat {
        var w = checkWidth + spacing + OverflowOutlineView.labelWidth(name)
        if showsIcon { w += iconWidth + spacing }
        if secondary.length > 0 { w += spacing + OverflowOutlineView.labelWidth(secondary) }
        return w
    }
    required init?(coder: NSCoder) { fatalError() }
}

@MainActor final class CommitPanel: ThemedView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate, NSTextViewDelegate {
    private static let monoKey = "MokaGit.monospacedCommitMessage"
    private let ctx: GitContext
    private let outline = CommitOutlineView()
    private let message = PlaceholderTextView()
    private let amend = FlatToggleButton(title: "Amend", target: nil, action: nil)
    private let signoff = FlatToggleButton(title: "Sign-off", target: nil, action: nil)
    private let branchLabel = ThemedLabel("", size: 11, role: .secondary)
    private let emptyView = NSView()
    private var commitButton: FlatButton!
    private var commitPushButton: FlatButton!
    /// The Roast versions of the two commit buttons; they share the stack with the flat ones and the theme decides which shows.
    private var roastCommitButton: RoastButton!
    private var roastCommitPushButton: RoastButton!
    private var themeToken: NSObjectProtocol?
    private var groupButton: ToolbarIconButton!
    private var monoButton: ToolbarIconButton!
    private let split = ThemedSplitView()
    private var didPositionSplit = false
    private var entries: [StatusEntry] = []
    private var groups: [CommitNode] = []
    private var draftBeforeAmend = ""
    private var reloadToken = 0
    /// The latest diff asked for; an older one still loading is dropped (arrowing through the list).
    private var diffToken = 0
    /// True while a reload puts the selection back, which must not show the diff again.
    private var restoringSelection = false
    private var groupByDirectory = true
    private var monospaced = UserDefaults.standard.bool(forKey: CommitPanel.monoKey)

    init(ctx: GitContext) {
        self.ctx = ctx
        super.init(frame: .zero)
        build()
        applySettings()
        updateCommitEnabled()
        applyRoastButtons()
        themeToken = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyRoastButtons() }
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let themeToken { NotificationCenter.default.removeObserver(themeToken) } }

    /// Under a Roast theme Commit is the primary button and Commit and Push… the quiet text button; otherwise today's flat buttons.
    func applyRoastButtons() {
        guard roastCommitButton != nil else { return }
        let roast = IconCatalog.isRoast(for: self)
        for b in [commitButton, commitPushButton] as [NSButton] { b.isHidden = roast }
        for b in [roastCommitButton, roastCommitPushButton] as [NSButton] { b.isHidden = !roast }
        // Only the visible Commit button owns the shortcut.
        commitButton.keyEquivalent = roast ? "" : "\r"
        roastCommitButton.keyEquivalent = roast ? "\r" : ""
        updateCommitEnabled()
    }
    var commitButtonsForTesting: [NSButton] { [commitPushButton, commitButton, roastCommitPushButton, roastCommitButton] }

    private func iconButton(_ symbol: String, _ tip: String, _ sel: Selector) -> ToolbarIconButton {
        ToolbarIconButton(symbol: symbol, tip: tip, target: self, action: sel)
    }

    private func build() {
        // Toolbar
        groupButton = iconButton("folder", "Group by Directory", #selector(toggleGrouping))
        let pull = iconButton("arrow.down", "Pull (right-click for Pull with Rebase)", #selector(pullMerge))
        let pullMenu = NSMenu()
        for (t, sel) in [("Pull (merge)", #selector(pullMerge)), ("Pull with Rebase", #selector(pullRebase))] {
            let i = NSMenuItem(title: t, action: sel, keyEquivalent: ""); i.target = self; pullMenu.addItem(i)
        }
        pull.menu = pullMenu
        let left: [NSView] = [
            iconButton("arrow.clockwise", "Refresh", #selector(refreshClicked)),
            iconButton("arrow.uturn.backward", "Rollback…", #selector(menuRollback)),
            iconButton("arrow.left.arrow.right", "Show Diff", #selector(menuDiff)),
            groupButton,
            iconButton("chevron.down.2", "Expand All", #selector(expandAll)),
            iconButton("chevron.up.2", "Collapse All", #selector(collapseAll)),
            ToolbarSeparator(),
            pull,
            iconButton("arrow.up", "Push", #selector(pushClicked)),
            iconButton("arrow.triangle.2.circlepath", "Fetch", #selector(fetchClicked)),
            iconButton("tray.and.arrow.down", "Stash Changes…", #selector(stashClicked)),
            iconButton("tray.and.arrow.up", "Unstash (Pop Latest)", #selector(unstashClicked)),
        ]
        branchLabel.lineBreakMode = .byTruncatingMiddle
        let toolbar = ToolbarRow(left: left, right: [branchLabel])

        // Changes tree
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("file"))
        outline.addTableColumn(col)
        outline.outlineTableColumn = col
        outline.headerView = nil
        outline.dataSource = self
        outline.delegate = self
        GitKit.themeTable(outline)
        outline.indentationPerLevel = 14
        outline.allowsMultipleSelection = true
        outline.target = self
        outline.doubleAction = #selector(doubleClicked)
        outline.onSpace = { [weak self] in self?.menuDiff() }
        let secondaryFont = UI.Font.ui(11)
        outline.rowContentWidth = { [weak self] row in
            guard let self, let n = outline.item(atRow: row) as? CommitNode else { return 0 }
            let c = content(for: n, in: outline)
            let secondary = NSAttributedString(string: c.secondary, attributes: [.font: secondaryFont])
            return ChangeCell.width(showsIcon: c.icon != nil, name: c.name, secondary: secondary)
        }
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu
        let listScroll = GitKit.scroll(outline)

        let title = ThemedLabel("No changes", size: 13, role: .secondary)
        let sub = ThemedLabel("All files are committed", size: 12, role: .secondary)
        let es = NSStackView(views: [title, sub])
        es.orientation = .vertical; es.spacing = 4; es.alignment = .centerX
        es.translatesAutoresizingMaskIntoConstraints = false
        emptyView.addSubview(es)
        NSLayoutConstraint.activate([es.centerXAnchor.constraint(equalTo: emptyView.centerXAnchor), es.centerYAnchor.constraint(equalTo: emptyView.centerYAnchor)])
        emptyView.isHidden = true

        let tree = ThemedView()
        GitKit.fill(listScroll, in: tree)
        GitKit.fill(emptyView, in: tree)

        // Commit message + buttons
        message.isRichText = false
        message.allowsUndo = true
        message.isAutomaticQuoteSubstitutionEnabled = false
        message.isAutomaticDashSubstitutionEnabled = false
        message.delegate = self
        message.placeholder = "Commit Message"
        message.drawsBackground = false
        message.textContainerInset = NSSize(width: 4, height: 6)
        message.isVerticallyResizable = true
        message.isHorizontallyResizable = false
        message.autoresizingMask = [.width]
        message.minSize = NSSize(width: 0, height: 0)
        message.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        message.textContainer?.widthTracksTextView = true
        let msgScroll = GitKit.scroll(message)
        msgScroll.hasHorizontalScroller = false
        let box = BorderedBox()
        GitKit.fill(msgScroll, in: box, insets: NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2))

        amend.target = self; amend.action = #selector(amendToggled)
        amend.controlSize = .regular; signoff.controlSize = .regular
        monoButton = iconButton("textformat", "Monospaced Commit Message", #selector(toggleMono))
        commitButton = FlatButton(title: "Commit", style: .primary, target: self, action: #selector(commitClicked))
        commitButton.keyEquivalent = "\r"
        commitButton.keyEquivalentModifierMask = [.command]
        commitPushButton = FlatButton(title: "Commit and Push…", style: .secondary, target: self, action: #selector(commitPushClicked))
        // Today's Commit binding is Command-Return.
        roastCommitButton = RoastButton(kind: .primary(shortcut: "\u{2318}\u{21A9}"), title: "Commit", target: self, action: #selector(commitClicked))
        roastCommitButton.keyEquivalentModifierMask = [.command]
        roastCommitPushButton = RoastButton(kind: .text(quiet: true), title: "Commit and Push…", target: self, action: #selector(commitPushClicked))
        for b in [roastCommitButton, roastCommitPushButton] as [RoastButton] {
            b.translatesAutoresizingMaskIntoConstraints = false
            b.heightAnchor.constraint(equalToConstant: 30).isActive = true
            b.isHidden = true
        }
        let leftRow = NSStackView(views: [amend, signoff, monoButton])
        leftRow.spacing = 10; leftRow.alignment = .centerY
        let rightRow = NSStackView(views: [commitPushButton, roastCommitPushButton, roastCommitButton, commitButton])
        rightRow.spacing = 8; rightRow.alignment = .centerY
        let commitArea = ThemedView()
        for v in [box, leftRow, rightRow] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; commitArea.addSubview(v) }
        // PhpStorm layout: options (Amend…) above the message, buttons below it.
        NSLayoutConstraint.activate([
            leftRow.topAnchor.constraint(equalTo: commitArea.topAnchor, constant: 8),
            leftRow.leadingAnchor.constraint(equalTo: commitArea.leadingAnchor, constant: 12),
            leftRow.trailingAnchor.constraint(lessThanOrEqualTo: commitArea.trailingAnchor, constant: -10),
            box.topAnchor.constraint(equalTo: leftRow.bottomAnchor, constant: 6),
            box.leadingAnchor.constraint(equalTo: commitArea.leadingAnchor, constant: 10),
            box.trailingAnchor.constraint(equalTo: commitArea.trailingAnchor, constant: -10),
            box.bottomAnchor.constraint(equalTo: rightRow.topAnchor, constant: -8),
            rightRow.trailingAnchor.constraint(equalTo: commitArea.trailingAnchor, constant: -10),
            rightRow.leadingAnchor.constraint(greaterThanOrEqualTo: commitArea.leadingAnchor, constant: 10),
            rightRow.bottomAnchor.constraint(equalTo: commitArea.bottomAnchor, constant: -10),
            commitArea.heightAnchor.constraint(greaterThanOrEqualToConstant: 170),
            tree.heightAnchor.constraint(greaterThanOrEqualToConstant: 80),
        ])

        split.isVertical = false
        split.addArrangedSubview(tree)
        split.addArrangedSubview(commitArea)
        split.setHoldingPriority(.defaultLow, forSubviewAt: 0)
        split.setHoldingPriority(.defaultHigh, forSubviewAt: 1)

        for v in [toolbar, split] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: topAnchor),
            toolbar.leadingAnchor.constraint(equalTo: leadingAnchor), toolbar.trailingAnchor.constraint(equalTo: trailingAnchor),
            split.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
            split.leadingAnchor.constraint(equalTo: leadingAnchor), split.trailingAnchor.constraint(equalTo: trailingAnchor),
            split.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        applyToggleStates()
    }

    override func layout() {
        super.layout()
        if !didPositionSplit, split.bounds.height > 300 {
            didPositionSplit = true
            split.setPosition(split.bounds.height - 230, ofDividerAt: 0)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applySettings()
        applyToggleStates()
        applyRoastButtons()
        if outline.numberOfRows > 0 { outline.reloadData(forRowIndexes: IndexSet(0..<outline.numberOfRows), columnIndexes: IndexSet(integer: 0)) }
    }

    private func applyToggleStates() {
        let t = ChromeTheme.current(for: self)
        for (b, on) in [(groupButton!, groupByDirectory), (monoButton!, monospaced)] {
            b.wantsLayer = true
            b.layer?.cornerRadius = UI.Radius.small
            b.layer?.backgroundColor = on ? t.selected.cgColor : nil
        }
        groupButton.image = NSImage(systemSymbolName: groupByDirectory ? "folder.fill" : "folder", accessibilityDescription: "Group by Directory")?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
    }

    func applySettings() {
        let t = ChromeTheme.current(for: self)
        message.font = monospaced
            ? (NSFont(name: ctx.settings.fontName, size: 12) ?? .monospacedSystemFont(ofSize: UI.Font.body, weight: .regular)) // font-sweep: allow commit message editor font
            : UI.Font.ui(UI.Font.base)
        message.textColor = t.text
        message.insertionPointColor = t.text
        message.needsDisplay = true
    }

    @objc private func toggleMono() {
        monospaced.toggle()
        UserDefaults.standard.set(monospaced, forKey: CommitPanel.monoKey)
        applySettings(); applyToggleStates()
    }

    // MARK: loading

    func reload() {
        reloadToken += 1
        let token = reloadToken
        let ops = ctx.ops
        Task {
            let entries = (try? await ops.status()) ?? []
            let branch = await ops.currentBranch()
            let upstream = await ops.currentBranchUpstream()
            let ab = await ops.aheadBehind()
            guard token == reloadToken else { return }
            apply(entries: entries, branch: branch, upstream: upstream, ab: ab)
        }
    }

    private func buildGroups() -> [CommitNode] {
        let changes = CommitNode(group: .changes, kind: .group, title: "Changes")
        let untracked = CommitNode(group: .unversioned, kind: .group, title: "Unversioned Files")
        for g in [changes, untracked] {
            let src = entries.filter { g === untracked ? $0.isUntracked : !$0.isUntracked }.sorted { $0.path < $1.path }
            let fileNodes = src.map { CommitNode(group: g.group, kind: .file, title: ($0.path as NSString).lastPathComponent, entry: $0) }
            if groupByDirectory {
                var dirs: [String: CommitNode] = [:], rootFiles: [CommitNode] = []
                for n in fileNodes {
                    let d = (n.entry!.path as NSString).deletingLastPathComponent
                    if d.isEmpty { rootFiles.append(n); continue }
                    let dn = dirs[d] ?? CommitNode(group: g.group, kind: .dir, title: d)
                    dirs[d] = dn
                    dn.children.append(n)
                }
                g.children = dirs.keys.sorted().map { dirs[$0]! } + rootFiles
            } else {
                g.children = fileNodes
            }
        }
        return [changes, untracked].filter { !$0.children.isEmpty }
    }

    private func apply(entries: [StatusEntry], branch: String?, upstream: String?, ab: (ahead: Int, behind: Int)?) {
        self.entries = entries
        rebuildTree()
        var text = "⎇ " + (branch ?? "(detached HEAD)")
        if upstream != nil, let ab { text += "  ↑\(ab.ahead) ↓\(ab.behind)" }
        branchLabel.stringValue = text
        branchLabel.toolTip = upstream.map { "\(branch ?? "HEAD") → \($0)" } ?? (branch != nil ? "No upstream configured" : nil)
    }

    private func rebuildTree() {
        // Keep collapsed state and selection across reloads.
        var collapsed = Set<String>()
        func collect(_ n: CommitNode) {
            if !n.isFile, !n.children.isEmpty, !outline.isItemExpanded(n) { collapsed.insert(n.key) }
            n.children.forEach(collect)
        }
        groups.forEach(collect)
        let selectedPaths = Set(outline.selectedRowIndexes.compactMap { (outline.item(atRow: $0) as? CommitNode)?.entry?.path })

        groups = buildGroups()
        outline.reloadData()
        func expand(_ n: CommitNode) {
            guard !n.isFile else { return }
            if !collapsed.contains(n.key) { outline.expandItem(n) }
            n.children.forEach { c in if !collapsed.contains(n.key) { expand(c) } }
        }
        groups.forEach(expand)
        // Now, not on the refit the expansions schedule: until then the column fits only the collapsed tree.
        outline.fitColumnToContent()
        if !selectedPaths.isEmpty {
            var rows = IndexSet()
            for r in 0..<outline.numberOfRows {
                if let p = (outline.item(atRow: r) as? CommitNode)?.entry?.path, selectedPaths.contains(p) { rows.insert(r) }
            }
            restoringSelection = true
            outline.selectRowIndexes(rows, byExtendingSelection: false)
            restoringSelection = false
        }
        emptyView.isHidden = !groups.isEmpty
        updateCommitEnabled()
    }

    private var hasChecked: Bool { entries.contains { $0.isStaged } }

    private func updateCommitEnabled() {
        let msgOK = !message.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let ok = amend.state == .on || (hasChecked && msgOK)
        commitButton?.isEnabled = ok
        commitPushButton?.isEnabled = ok
        roastCommitButton?.isEnabled = ok
        roastCommitPushButton?.isEnabled = ok
    }

    func textDidChange(_ notification: Notification) { updateCommitEnabled(); message.needsDisplay = true }

    private func setMessage(_ s: String) {
        message.string = s
        message.needsDisplay = true
        updateCommitEnabled()
    }

    @objc private func toggleGrouping() {
        groupByDirectory.toggle()
        applyToggleStates()
        rebuildTree()
    }
    @objc private func expandAll() { outline.expandItem(nil, expandChildren: true) }
    @objc private func collapseAll() { outline.collapseItem(nil, collapseChildren: true) }

    // MARK: outline

    func outlineView(_ o: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let n = item as? CommitNode else { return groups.count }
        return n.children.count
    }
    func outlineView(_ o: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? CommitNode)?.children[index] ?? groups[index]
    }
    func outlineView(_ o: NSOutlineView, isItemExpandable item: Any) -> Bool { !((item as? CommitNode)?.isFile ?? true) }
    func outlineView(_ o: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { GitKit.rowView(o) }

    func outlineView(_ o: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let n = item as? CommitNode else { return nil }
        let cell = (o.makeView(withIdentifier: NSUserInterfaceItemIdentifier("ChangeCell"), owner: self) as? ChangeCell) ?? ChangeCell()
        cell.check.target = self
        cell.check.action = #selector(checkToggled(_:))
        cell.check.state = n.state
        let c = content(for: n, in: o)
        cell.icon.isHidden = c.icon == nil
        cell.icon.image = c.icon
        cell.name.attributedStringValue = c.name
        cell.secondary.stringValue = c.secondary
        return cell
    }

    /// What a row shows after its checkbox: icon (none on group rows), name and the grey detail text.
    private func content(for n: CommitNode, in o: NSOutlineView) -> (icon: NSImage?, name: NSAttributedString, secondary: String) {
        let t = ChromeTheme.current(for: o)
        switch n.nodeKind {
        case .file:
            let e = n.entry!
            return (FileIcon.image(for: e.path, dark: GitStyle.isDark(o)),
                    GitStyle.fileString(path: e.path, code: n.code, in: o, showDir: false),
                    groupByDirectory ? "" : (e.path as NSString).deletingLastPathComponent)
        case .dir:
            let folder = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .regular).applying(.init(paletteColors: [t.secondaryText])))
            return (folder ?? NSImage(),
                    NSAttributedString(string: n.title, attributes: [.font: UI.Font.ui(UI.Font.base), .foregroundColor: t.text]),
                    Self.count(n))
        case .group:
            return (nil, NSAttributedString(string: n.title, attributes: [.font: UI.Font.ui(UI.Font.base, .medium), .foregroundColor: t.text]),
                    Self.count(n))
        }
    }

    private static func count(_ n: CommitNode) -> String {
        let c = n.files.count
        return "\(c) file\(c == 1 ? "" : "s")"
    }

    @objc private func checkToggled(_ sender: NSButton) {
        let row = outline.row(for: sender)
        guard row >= 0, let n = outline.item(atRow: row) as? CommitNode else { return }
        let files = n.files.compactMap(\.entry)
        let stage = n.state != .on
        let paths = stage ? files.filter { !$0.isStaged }.map(\.path)
                          : files.filter(\.isStaged).flatMap { [$0.path] + [$0.oldPath].compactMap { $0 } }
        let ops = ctx.ops
        Task { await ctx.run(stage ? "Stage" : "Unstage", notify: false) {
            if stage { try await ops.stage(paths) } else { try await ops.unstage(paths) }
        }; reload(); ctx.onRepositoryChanged?() }
    }

    // MARK: selection helpers

    private func targetNodes() -> [CommitNode] {
        var rows = Array(outline.selectedRowIndexes)
        if outline.clickedRow >= 0 && !rows.contains(outline.clickedRow) { rows = [outline.clickedRow] }
        var seen = Set<String>()
        return rows.compactMap { outline.item(atRow: $0) as? CommitNode }.flatMap(\.files).filter { seen.insert($0.entry?.path ?? "").inserted }
    }

    /// With a host that shows diffs in place, selecting one file shows its diff there (PhpStorm's diff preview).
    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard ctx.onShowDiff != nil, !restoringSelection, outline.selectedRowIndexes.count == 1,
              let n = outline.item(atRow: outline.selectedRow) as? CommitNode, n.isFile else { return }
        showDiff(n)
    }

    @objc private func doubleClicked() {
        guard outline.clickedRow >= 0, let n = outline.item(atRow: outline.clickedRow) as? CommitNode, n.isFile else { return }
        showDiff(n)
    }

    private func showDiff(_ n: CommitNode) {
        guard let e = n.entry else { return }
        let ops = ctx.ops
        let abs = ctx.root + "/" + e.path
        let c = ctx
        diffToken += 1
        let token = diffToken
        Task {
            if e.isUntracked {
                c.showDiff(path: abs, leftTitle: "(none)", left: "", rightTitle: "Working Copy", right: GitContext.readFile(abs))
            } else if e.isStaged && !e.hasWorktreeChanges {
                let l = await ops.fileAt(ref: "HEAD", path: e.oldPath ?? e.path) ?? ""
                let r = await ops.fileAt(ref: "", path: e.path) ?? ""
                guard token == diffToken else { return }
                c.showDiff(path: abs, leftTitle: "HEAD", left: l, rightTitle: "Staged", right: r)
            } else {
                let l = await ops.fileAt(ref: "HEAD", path: e.oldPath ?? e.path) ?? ""
                guard token == diffToken else { return }
                c.showDiff(path: abs, leftTitle: "HEAD", left: l, rightTitle: "Working Copy", right: GitContext.readFile(abs))
            }
        }
    }

    // MARK: context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard !targetNodes().isEmpty else { return }
        for (t, s) in [("Show Diff", #selector(menuDiff)), ("Open File", #selector(menuOpen)),
                       ("Rollback…", #selector(menuRollback)), ("Add to .gitignore", #selector(menuIgnore)),
                       ("Copy Path", #selector(menuCopyPath))] {
            let i = NSMenuItem(title: t, action: s, keyEquivalent: ""); i.target = self
            menu.addItem(i)
        }
    }
    @objc private func menuDiff() { if let n = targetNodes().first { showDiff(n) } else { NSSound.beep() } }
    @objc private func menuOpen() {
        for n in targetNodes() { if let e = n.entry { ctx.onOpenFile?(ctx.root + "/" + e.path, 0) } }
    }
    @objc private func menuCopyPath() {
        let p = targetNodes().compactMap { $0.entry.map { ctx.root + "/" + $0.path } }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(p, forType: .string)
    }
    @objc private func menuIgnore() {
        let rels = targetNodes().compactMap { $0.entry?.path }
        let ops = ctx.ops
        Task {
            await ctx.run("Add to .gitignore") { for r in rels { try ops.appendToGitignore(r) } }
        }
    }
    @objc private func menuRollback() {
        let nodes = targetNodes()
        let paths = Array(Set(nodes.compactMap { $0.entry?.path }))
        guard !paths.isEmpty else { NSSound.beep(); return }
        let hasUntracked = nodes.contains { $0.group == .unversioned }
        guard ctx.confirm("Roll back \(paths.count) file\(paths.count == 1 ? "" : "s")?",
                          info: "Local changes will be discarded." + (hasUntracked ? " Unversioned files are moved to the Trash." : ""),
                          ok: "Rollback") else { return }
        let ops = ctx.ops
        Task { await ctx.run("Rollback") { try await ops.discard(paths) } }
    }

    // MARK: toolbar actions

    @objc private func refreshClicked() { reload() }
    @objc private func pushClicked() { let o = ctx.ops; Task { await ctx.run("Push") { try await o.push() } } }
    @objc private func fetchClicked() { let o = ctx.ops; Task { await ctx.run("Fetch") { try await o.fetch() } } }
    @objc private func pullMerge() { let o = ctx.ops; Task { await ctx.run("Pull") { try await o.pull(rebase: false) } } }
    @objc private func pullRebase() { let o = ctx.ops; Task { await ctx.run("Pull (rebase)") { try await o.pull(rebase: true) } } }
    @objc private func stashClicked() {
        guard let m = ctx.prompt("Stash Changes", message: "Message (optional):", ok: "Stash", allowEmpty: true) else { return }
        let o = ctx.ops
        Task { await ctx.run("Stash") { try await o.stash(message: m) } }
    }
    @objc private func unstashClicked() { let o = ctx.ops; Task { await ctx.run("Unstash") { try await o.stashPop() } } }

    // MARK: commit

    @objc private func amendToggled() {
        if amend.state == .on {
            draftBeforeAmend = message.string
            let o = ctx.ops
            Task { if let m = await o.lastCommitMessage() { setMessage(m) } }
        } else {
            setMessage(draftBeforeAmend)
        }
        updateCommitEnabled()
    }

    @objc private func commitClicked() { Task { _ = await doCommit() } }
    @objc private func commitPushClicked() {
        Task {
            guard await doCommit() else { return }
            let o = ctx.ops
            await ctx.run("Push") { try await o.push() }
        }
    }

    private func doCommit() async -> Bool {
        let msg = message.string
        let isAmend = amend.state == .on
        if msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isAmend {
            NSSound.beep()
            return false
        }
        if !isAmend && !hasChecked {
            NSSound.beep()
            return false
        }
        let o = ctx.ops, sign = signoff.state == .on
        let ok = await ctx.run("Commit") { try await o.commit(message: msg, amend: isAmend, signoff: sign) }
        if ok { setMessage(""); amend.state = .off; draftBeforeAmend = "" }   // kept on failure
        return ok
    }
}
