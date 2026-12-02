import AppKit
import IDEmGit

@MainActor final class CommitNode: NSObject {
    enum Group: Int { case staged, changes, unversioned
        var title: String { ["Staged", "Changes", "Unversioned Files"][rawValue] }
    }
    let group: Group
    var entry: StatusEntry?
    var children: [CommitNode] = []
    init(group: Group, entry: StatusEntry? = nil) { self.group = group; self.entry = entry }
    var isGroup: Bool { entry == nil }
    /// Paths affected by staging/unstaging this node.
    var paths: [String] {
        if let e = entry { return [e.path] + (group == .staged ? [e.oldPath].compactMap { $0 } : []) }
        return children.flatMap(\.paths)
    }
    var kind: ChangedFile.Kind {
        guard let e = entry else { return .other }
        let c = group == .staged ? e.index : e.worktree
        if e.isConflicted { return .other }
        switch c {
        case "A", "?": return .added
        case "D": return .deleted
        case "R": return .renamed
        default: return .modified
        }
    }
    var color: NSColor {
        guard let e = entry else { return .labelColor }
        if group == .unversioned { return .systemBrown }
        if e.isConflicted { return .systemOrange }
        return UI.statusColor(kind)
    }
}

final class FileCell: NSTableCellView {
    let check = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    let name = NSTextField(labelWithString: "")
    let dir = NSTextField(labelWithString: "")
    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = NSUserInterfaceItemIdentifier("FileCell")
        check.controlSize = .small
        name.lineBreakMode = .byTruncatingMiddle
        dir.font = .systemFont(ofSize: 11)
        dir.textColor = .secondaryLabelColor
        dir.lineBreakMode = .byTruncatingHead
        dir.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let st = NSStackView(views: [check, name, dir])
        st.spacing = 4
        st.translatesAutoresizingMaskIntoConstraints = false
        addSubview(st)
        NSLayoutConstraint.activate([
            st.leadingAnchor.constraint(equalTo: leadingAnchor),
            st.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            st.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}

@MainActor final class CommitPanel: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate, NSTextViewDelegate {
    private let ctx: GitContext
    private let outline = NSOutlineView()
    private let message = NSTextView()
    private let amend = NSButton(checkboxWithTitle: "Amend", target: nil, action: nil)
    private let signoff = NSButton(checkboxWithTitle: "Sign-off", target: nil, action: nil)
    private let branchLabel = UI.label("", size: 12, color: .labelColor)
    private let pullPopup = NSPopUpButton(frame: .zero, pullsDown: true)
    private let stashPopup = NSPopUpButton(frame: .zero, pullsDown: true)
    private var groups: [CommitNode] = []
    private var draftBeforeAmend = ""
    private var reloadToken = 0

    init(ctx: GitContext) {
        self.ctx = ctx
        super.init(frame: .zero)
        build()
        applySettings()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        // Toolbar
        let refresh = UI.button("", symbol: "arrow.clockwise", target: self, action: #selector(refreshClicked))
        refresh.toolTip = "Refresh"
        configurePull(); configureStash()
        let push = UI.button("Push", symbol: "arrow.up.circle", target: self, action: #selector(pushClicked))
        let fetch = UI.button("Fetch", symbol: "arrow.down.to.line", target: self, action: #selector(fetchClicked))
        let bar = NSStackView(views: [refresh, pullPopup, push, fetch, stashPopup])
        bar.spacing = 6
        let top = NSStackView(views: [bar, branchLabel])
        top.orientation = .vertical; top.alignment = .leading; top.spacing = 4
        top.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 4, right: 8)

        // Outline
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("file"))
        outline.addTableColumn(col)
        outline.outlineTableColumn = col
        outline.headerView = nil
        outline.dataSource = self
        outline.delegate = self
        outline.rowHeight = 20
        outline.indentationPerLevel = 12
        outline.allowsMultipleSelection = true
        outline.target = self
        outline.doubleAction = #selector(doubleClicked)
        outline.style = .plain
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu
        let listScroll = UI.scroll(outline)

        // Message area
        message.isRichText = false
        message.isAutomaticQuoteSubstitutionEnabled = false
        message.isAutomaticDashSubstitutionEnabled = false
        message.delegate = self
        message.textContainerInset = NSSize(width: 4, height: 4)
        message.isVerticallyResizable = true
        message.autoresizingMask = [.width]
        let msgScroll = UI.scroll(message)
        msgScroll.borderType = .bezelBorder
        msgScroll.hasHorizontalScroller = false
        amend.target = self; amend.action = #selector(amendToggled)
        amend.controlSize = .small; signoff.controlSize = .small
        let commit = UI.button("Commit", target: self, action: #selector(commitClicked))
        commit.keyEquivalent = "\r"
        commit.keyEquivalentModifierMask = [.command]
        let commitPush = UI.button("Commit and Push…", target: self, action: #selector(commitPushClicked))
        let spacer = NSView()
        let buttons = NSStackView(views: [amend, signoff, spacer, commitPush, commit])
        buttons.spacing = 8
        let bottom = NSStackView(views: [msgScroll, buttons])
        bottom.orientation = .vertical; bottom.spacing = 4
        bottom.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 8, right: 8)
        msgScroll.translatesAutoresizingMaskIntoConstraints = false
        msgScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 70).isActive = true
        msgScroll.widthAnchor.constraint(equalTo: bottom.widthAnchor, constant: -16).isActive = true
        buttons.translatesAutoresizingMaskIntoConstraints = false
        buttons.widthAnchor.constraint(equalTo: bottom.widthAnchor, constant: -16).isActive = true

        let split = NSSplitView()
        split.isVertical = false
        split.dividerStyle = .thin
        split.addArrangedSubview(listScroll)
        split.addArrangedSubview(bottom)
        split.setHoldingPriority(.defaultLow, forSubviewAt: 0)
        split.setHoldingPriority(.defaultHigh, forSubviewAt: 1)

        let root = NSStackView(views: [top, split])
        root.orientation = .vertical; root.spacing = 0; root.alignment = .leading
        root.distribution = .fill
        root.arrangedSubviews.last?.setContentHuggingPriority(.defaultLow, for: .vertical)
        root.arrangedSubviews.last?.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        root.arrangedSubviews.dropLast().forEach { $0.setContentHuggingPriority(.required, for: .vertical) }
        UI.fill(root, in: self)
        split.translatesAutoresizingMaskIntoConstraints = false
        split.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        top.translatesAutoresizingMaskIntoConstraints = false
        top.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        // Let the file list take the remaining height.
        root.distribution = .fill
        top.setContentHuggingPriority(.required, for: .vertical)
        split.setContentHuggingPriority(.defaultLow, for: .vertical)
        split.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        listScroll.translatesAutoresizingMaskIntoConstraints = false
        listScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true
        bottom.translatesAutoresizingMaskIntoConstraints = false
        bottom.heightAnchor.constraint(equalToConstant: 128).isActive = true
    }

    private func configurePull() {
        pullPopup.controlSize = .small
        pullPopup.removeAllItems()
        pullPopup.addItem(withTitle: "Pull")
        pullPopup.item(at: 0)?.image = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: "Pull")
        for (t, sel) in [("Pull (merge)", #selector(pullMerge)), ("Pull with Rebase", #selector(pullRebase))] {
            let i = NSMenuItem(title: t, action: sel, keyEquivalent: ""); i.target = self
            pullPopup.menu?.addItem(i)
        }
    }
    private func configureStash() {
        stashPopup.controlSize = .small
        stashPopup.removeAllItems()
        stashPopup.addItem(withTitle: "Stash")
        for (t, sel) in [("Stash Changes…", #selector(stashClicked)), ("Unstash (Pop Latest)", #selector(unstashClicked))] {
            let i = NSMenuItem(title: t, action: sel, keyEquivalent: ""); i.target = self
            stashPopup.menu?.addItem(i)
        }
    }

    func applySettings() {
        message.font = NSFont(name: ctx.settings.fontName, size: max(11, ctx.settings.fontSize - 1))
            ?? .monospacedSystemFont(ofSize: 12, weight: .regular)
        message.textColor = .textColor
        message.backgroundColor = .textBackgroundColor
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

    private func apply(entries: [StatusEntry], branch: String?, upstream: String?, ab: (ahead: Int, behind: Int)?) {
        let staged = CommitNode(group: .staged), changes = CommitNode(group: .changes), untracked = CommitNode(group: .unversioned)
        for e in entries.sorted(by: { $0.path < $1.path }) {
            if e.isUntracked { untracked.children.append(CommitNode(group: .unversioned, entry: e)); continue }
            if e.isStaged { staged.children.append(CommitNode(group: .staged, entry: e)) }
            if e.hasWorktreeChanges || e.isConflicted { changes.children.append(CommitNode(group: .changes, entry: e)) }
        }
        groups = [staged, changes, untracked].filter { !$0.children.isEmpty }
        outline.reloadData()
        outline.expandItem(nil, expandChildren: true)
        var text = branch ?? "(detached HEAD)"
        if let u = upstream {
            text += "  →  \(u)"
            if let ab { text += "   ↑\(ab.ahead) ↓\(ab.behind)" }
        } else if branch != nil { text += "  (no upstream)" }
        branchLabel.stringValue = text
    }

    // MARK: outline

    func outlineView(_ o: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let n = item as? CommitNode else { return groups.count }
        return n.children.count
    }
    func outlineView(_ o: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? CommitNode)?.children[index] ?? groups[index]
    }
    func outlineView(_ o: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? CommitNode)?.isGroup ?? false }

    func outlineView(_ o: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let n = item as? CommitNode else { return nil }
        let cell = (o.makeView(withIdentifier: NSUserInterfaceItemIdentifier("FileCell"), owner: self) as? FileCell) ?? FileCell()
        cell.check.target = self
        cell.check.action = #selector(checkToggled(_:))
        if let e = n.entry {
            cell.check.state = n.group == .staged ? .on : .off
            cell.name.stringValue = (e.path as NSString).lastPathComponent
            cell.name.textColor = n.kind == .deleted ? .systemRed : n.color
            cell.name.font = .systemFont(ofSize: 12)
            let d = (e.path as NSString).deletingLastPathComponent
            cell.dir.stringValue = d.isEmpty ? "" : d
        } else {
            cell.check.state = n.group == .staged ? .on : .off
            cell.name.stringValue = "\(n.group.title)  \(n.children.count) file\(n.children.count == 1 ? "" : "s")"
            cell.name.textColor = .labelColor
            cell.name.font = .systemFont(ofSize: 12, weight: .semibold)
            cell.dir.stringValue = ""
        }
        return cell
    }

    @objc private func checkToggled(_ sender: NSButton) {
        let row = outline.row(for: sender)
        guard row >= 0, let n = outline.item(atRow: row) as? CommitNode else { return }
        let paths = n.paths
        let stage = sender.state == .on
        let ops = ctx.ops
        Task { await ctx.run(stage ? "Stage" : "Unstage", notify: false) {
            if stage { try await ops.stage(paths) } else { try await ops.unstage(paths) }
        }; reload(); ctx.onRepositoryChanged?() }
    }

    // MARK: selection helpers

    private func targetNodes() -> [CommitNode] {
        var rows = Array(outline.selectedRowIndexes)
        if outline.clickedRow >= 0 && !rows.contains(outline.clickedRow) { rows = [outline.clickedRow] }
        return rows.compactMap { outline.item(atRow: $0) as? CommitNode }.flatMap { $0.isGroup ? $0.children : [$0] }
    }

    @objc private func doubleClicked() {
        guard outline.clickedRow >= 0, let n = outline.item(atRow: outline.clickedRow) as? CommitNode else { return }
        if n.isGroup { return }
        showDiff(n)
    }

    private func showDiff(_ n: CommitNode) {
        guard let e = n.entry else { return }
        let ops = ctx.ops
        let abs = ctx.root + "/" + e.path
        let group = n.group
        let c = ctx
        Task {
            switch group {
            case .staged:
                let l = await ops.fileAt(ref: "HEAD", path: e.oldPath ?? e.path) ?? ""
                let r = await ops.fileAt(ref: "", path: e.path) ?? ""
                c.showDiff(path: abs, leftTitle: "HEAD", left: l, rightTitle: "Staged", right: r)
            case .changes:
                let l = await ops.fileAt(ref: "HEAD", path: e.path) ?? ""
                c.showDiff(path: abs, leftTitle: "HEAD", left: l, rightTitle: "Working Copy", right: GitContext.readFile(abs))
            case .unversioned:
                c.showDiff(path: abs, leftTitle: "(none)", left: "", rightTitle: "Working Copy", right: GitContext.readFile(abs))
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
    @objc private func menuDiff() { if let n = targetNodes().first { showDiff(n) } }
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
        guard !paths.isEmpty else { return }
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
            Task { if let m = await o.lastCommitMessage() { message.string = m } }
        } else {
            message.string = draftBeforeAmend
        }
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
            let a = NSAlert(); a.messageText = "Enter a commit message"; a.runModal()
            return false
        }
        if !isAmend && !groups.contains(where: { $0.group == .staged }) {
            let a = NSAlert(); a.messageText = "Nothing to commit"
            a.informativeText = "Check the files you want to commit first."
            a.runModal()
            return false
        }
        let o = ctx.ops, sign = signoff.state == .on
        let ok = await ctx.run("Commit") { try await o.commit(message: msg, amend: isAmend, signoff: sign) }
        if ok { message.string = ""; amend.state = .off; draftBeforeAmend = "" }   // kept on failure
        return ok
    }
}
