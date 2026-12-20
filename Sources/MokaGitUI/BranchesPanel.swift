import AppKit
import MokaCore
import MokaGit

@MainActor final class BranchNode: NSObject {
    let title: String
    let branch: BranchInfo?
    var ahead = 0, behind = 0
    var children: [BranchNode] = []
    init(title: String, branch: BranchInfo? = nil) { self.title = title; self.branch = branch }
}

final class BranchCell: NSTableCellView {
    let icon = NSImageView()
    let name = NSTextField(labelWithString: "")
    let secondary = ThemedLabel("", size: 11, role: .secondary)
    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = NSUserInterfaceItemIdentifier("bcell")
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        name.lineBreakMode = .byTruncatingTail
        secondary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let st = NSStackView(views: [icon, name, secondary])
        st.spacing = 5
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

@MainActor final class BranchesPanel: ThemedView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
    private let ctx: GitContext
    private let outline = NSOutlineView()
    private var groups: [BranchNode] = []
    private var compareWindows: [NSWindow] = []
    private var reloadToken = 0

    init(ctx: GitContext) {
        self.ctx = ctx
        super.init(frame: .zero)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("b"))
        outline.addTableColumn(col)
        outline.outlineTableColumn = col
        outline.headerView = nil
        outline.dataSource = self; outline.delegate = self
        GitKit.themeTable(outline)
        outline.indentationPerLevel = 14
        outline.target = self
        outline.doubleAction = #selector(checkoutClicked)
        let menu = NSMenu(); menu.delegate = self
        outline.menu = menu

        func b(_ sym: String, _ tip: String, _ sel: Selector) -> FolioIconButton { FolioIconButton(symbol: sym, tip: tip, target: self, action: sel) }
        let bar = ToolbarRow(left: [
            b("plus", "New Branch…", #selector(newBranchClicked)),
            b("checkmark.circle", "Checkout", #selector(checkoutClicked)),
            b("arrow.triangle.merge", "Merge into Current", #selector(mergeClicked)),
            b("trash", "Delete", #selector(deleteClicked)),
            ToolbarSeparator(),
            b("arrow.clockwise", "Refresh", #selector(refreshClicked)),
        ])
        let scroll = GitKit.scroll(outline)
        for v in [bar, scroll] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: topAnchor),
            bar.leadingAnchor.constraint(equalTo: leadingAnchor), bar.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: bar.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if outline.numberOfRows > 0 { outline.reloadData(forRowIndexes: IndexSet(0..<outline.numberOfRows), columnIndexes: IndexSet(integer: 0)) }
    }

    @objc private func refreshClicked() { reload() }

    func reload() {
        reloadToken += 1
        let token = reloadToken
        let ops = ctx.ops
        Task {
            let b = (try? await ops.branches()) ?? []
            // Ahead/behind for every local branch with an upstream, in one git call.
            var tracking: [String: (ahead: Int, behind: Int)] = [:]
            if let out = try? await ops.git(["for-each-ref", "--format=%(refname:short)%09%(upstream:track,nobracket)", "refs/heads"]) {
                for line in out.split(separator: "\n") {
                    let f = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
                    if f.count == 2 { tracking[String(f[0])] = GitStyle.parseTrack(String(f[1])) }
                }
            }
            guard token == reloadToken else { return }
            @MainActor func node(_ info: BranchInfo) -> BranchNode {
                let n = BranchNode(title: info.name, branch: info)
                if let t = tracking[info.name] { n.ahead = t.ahead; n.behind = t.behind }
                return n
            }
            let local = BranchNode(title: "Local")
            local.children = b.filter { !$0.isRemote }.map(node)
            let remote = BranchNode(title: "Remote")
            remote.children = b.filter { $0.isRemote }.map(node)
            let selectedName = selected?.name
            groups = [local, remote]
            outline.reloadData()
            outline.expandItem(nil, expandChildren: true)
            if let selectedName {
                for r in 0..<outline.numberOfRows where (outline.item(atRow: r) as? BranchNode)?.branch?.name == selectedName {
                    outline.selectRowIndexes([r], byExtendingSelection: false)
                }
            }
        }
    }

    func outlineView(_ o: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { (item as? BranchNode)?.children.count ?? groups.count }
    func outlineView(_ o: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { (item as? BranchNode)?.children[index] ?? groups[index] }
    func outlineView(_ o: NSOutlineView, isItemExpandable item: Any) -> Bool { !((item as? BranchNode)?.children.isEmpty ?? true) }
    func outlineView(_ o: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { GitKit.rowView(o) }

    func outlineView(_ o: NSOutlineView, viewFor col: NSTableColumn?, item: Any) -> NSView? {
        guard let n = item as? BranchNode else { return nil }
        let cell = (o.makeView(withIdentifier: NSUserInterfaceItemIdentifier("bcell"), owner: self) as? BranchCell) ?? BranchCell()
        let t = ChromeTheme.current(for: o)
        /// A Folio line icon tinted for the row.
        func cfg(_ name: String, _ c: NSColor) -> NSImage? {
            FolioIcons.image(name, size: 15).map { img in
                NSImage(size: img.size, flipped: false) { r in img.draw(in: r); c.setFill(); r.fill(using: .sourceIn); return true }
            }
        }
        guard let b = n.branch else {
            cell.icon.image = cfg("folder", t.secondaryText)
            cell.name.attributedStringValue = NSAttributedString(string: n.title, attributes: [.font: UI.Font.ui(13, .semibold), .foregroundColor: t.text])
            cell.secondary.stringValue = n.children.isEmpty ? "" : "\(n.children.count)"
            return cell
        }
        // Branch names are technical names: JetBrains Mono. The current branch is marked by its accent check and weight.
        cell.icon.image = b.isCurrent ? cfg("check", t.accent) : cfg("branch", t.secondaryText)
        cell.name.attributedStringValue = NSAttributedString(string: b.name, attributes: [
            .font: UI.Font.monoUI(12.5, b.isCurrent ? .semibold : .regular), .foregroundColor: b.isCurrent ? t.accent : t.text])
        var sec = ""
        if n.ahead > 0 { sec += "↑\(n.ahead) " }
        if n.behind > 0 { sec += "↓\(n.behind) " }
        if let u = b.upstream { sec += "→ \(u)" }
        cell.secondary.stringValue = sec.trimmingCharacters(in: .whitespaces)
        return cell
    }

    private var selected: BranchInfo? {
        let row = outline.clickedRow >= 0 ? outline.clickedRow : outline.selectedRow
        return (outline.item(atRow: row) as? BranchNode)?.branch
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard selected != nil else { return }
        for (t, s) in [("Checkout", #selector(checkoutClicked)), ("New Branch from…", #selector(newBranchClicked)),
                       ("Merge into Current", #selector(mergeClicked)), ("Compare with Current", #selector(compareClicked)),
                       ("Delete", #selector(deleteClicked))] {
            let i = NSMenuItem(title: t, action: s, keyEquivalent: ""); i.target = self; menu.addItem(i)
        }
    }

    @objc private func checkoutClicked() {
        guard let b = selected, !b.isCurrent else { return }
        let ops = ctx.ops
        Task { await ctx.run("Checkout") { try await ops.checkout(branch: b.name) } }
    }

    @objc private func newBranchClicked() {
        let base = selected?.name
        guard let name = ctx.prompt("New Branch", message: "Create from \(base ?? "HEAD"). Branch name:", ok: "Create and Checkout") else { return }
        let ops = ctx.ops
        Task { await ctx.run("Create Branch") { try await ops.createBranch(name: name, from: base, checkout: true) } }
    }

    @objc private func mergeClicked() {
        guard let b = selected, !b.isCurrent else { return }
        guard ctx.confirm("Merge \(b.name) into the current branch?", ok: "Merge", destructive: false) else { return }
        let ops = ctx.ops
        Task { await ctx.run("Merge") { try await ops.merge(branch: b.name) } }
    }

    @objc private func deleteClicked() {
        guard let b = selected, !b.isRemote, !b.isCurrent else { NSSound.beep(); return }
        guard ctx.confirm("Delete branch \(b.name)?", info: "This deletes the local branch.", ok: "Delete") else { return }
        let ops = ctx.ops
        Task {
            let ok = await ctx.run("Delete Branch", notify: false) { [ctx] in
                do { try await ops.deleteBranch(name: b.name, force: false) }
                catch {
                    if error.localizedDescription.contains("not fully merged"),
                       ctx.confirm("\(b.name) is not fully merged.", info: "Delete it anyway?", ok: "Force Delete") {
                        try await ops.deleteBranch(name: b.name, force: true)
                    } else { throw error }
                }
            }
            if ok { ctx.onChanged?(); ctx.onRepositoryChanged?() }
        }
    }

    @objc private func compareClicked() {
        guard let b = selected, !b.isCurrent else { return }
        let ops = ctx.ops
        Task {
            let only = (try? await ops.log(limit: 500, ref: "HEAD..\(b.name)")) ?? []
            let mine = (try? await ops.log(limit: 500, ref: "\(b.name)..HEAD")) ?? []
            func lines(_ l: [CommitInfo]) -> String {
                l.isEmpty ? "  (none)\n" : l.map { "  \($0.shortSha)  \($0.subject)  — \($0.author)\n" }.joined()
            }
            let text = "Commits in \(b.name) but not in the current branch (\(only.count)):\n\(lines(only))\n"
                + "Commits in the current branch but not in \(b.name) (\(mine.count)):\n\(lines(mine))"
            showCompare(title: "Compare \(b.name) with Current", text: text)
        }
    }

    private func showCompare(title: String, text: String) {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 480),
                           styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        win.title = title
        win.isReleasedWhenClosed = false
        let tv = NSTextView()
        tv.isEditable = false
        tv.font = UI.Font.monoUI(UI.Font.body)
        tv.string = text
        tv.textContainerInset = NSSize(width: 8, height: 8)
        tv.autoresizingMask = [.width]
        let sc = GitKit.scroll(tv)
        sc.drawsBackground = true
        win.contentView = sc
        win.center()
        win.makeKeyAndOrderFront(nil)
        compareWindows.append(win)
    }
}
