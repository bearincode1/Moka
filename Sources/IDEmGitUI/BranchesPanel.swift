import AppKit
import IDEmGit

@MainActor final class BranchNode: NSObject {
    let title: String
    let branch: BranchInfo?
    var children: [BranchNode] = []
    init(title: String, branch: BranchInfo? = nil) { self.title = title; self.branch = branch }
}

@MainActor final class BranchesPanel: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
    private let ctx: GitContext
    private let outline = NSOutlineView()
    private var groups: [BranchNode] = []
    private var compareWindows: [NSWindow] = []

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
        outline.rowHeight = 20
        outline.style = .plain
        outline.target = self
        outline.doubleAction = #selector(checkoutClicked)
        let menu = NSMenu(); menu.delegate = self
        outline.menu = menu

        let items: [(String, Selector)] = [("Checkout", #selector(checkoutClicked)), ("New Branch from…", #selector(newBranchClicked)),
                                           ("Merge into Current", #selector(mergeClicked)), ("Delete", #selector(deleteClicked)),
                                           ("Compare with Current", #selector(compareClicked))]
        let bar = NSStackView(views: items.map { UI.button($0.0, target: self, action: $0.1) })
        bar.spacing = 6
        bar.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        let root = NSStackView(views: [bar, UI.scroll(outline)])
        root.orientation = .vertical; root.spacing = 0; root.alignment = .leading
        root.distribution = .fill
        root.arrangedSubviews.last?.setContentHuggingPriority(.defaultLow, for: .vertical)
        root.arrangedSubviews.last?.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        root.arrangedSubviews.dropLast().forEach { $0.setContentHuggingPriority(.required, for: .vertical) }
        UI.fill(root, in: self)
        let sv = root.views[1]
        sv.translatesAutoresizingMaskIntoConstraints = false
        sv.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
    }

    func reload() {
        let ops = ctx.ops
        Task {
            let b = (try? await ops.branches()) ?? []
            let local = BranchNode(title: "Local")
            local.children = b.filter { !$0.isRemote }.map { BranchNode(title: $0.name, branch: $0) }
            let remote = BranchNode(title: "Remote")
            remote.children = b.filter { $0.isRemote }.map { BranchNode(title: $0.name, branch: $0) }
            groups = [local, remote]
            outline.reloadData()
            outline.expandItem(nil, expandChildren: true)
        }
    }

    func outlineView(_ o: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { (item as? BranchNode)?.children.count ?? groups.count }
    func outlineView(_ o: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { (item as? BranchNode)?.children[index] ?? groups[index] }
    func outlineView(_ o: NSOutlineView, isItemExpandable item: Any) -> Bool { !((item as? BranchNode)?.children.isEmpty ?? true) }
    func outlineView(_ o: NSOutlineView, isGroupItem item: Any) -> Bool { (item as? BranchNode)?.branch == nil }

    func outlineView(_ o: NSOutlineView, viewFor col: NSTableColumn?, item: Any) -> NSView? {
        guard let n = item as? BranchNode else { return nil }
        let id = NSUserInterfaceItemIdentifier("bcell")
        let cell = (o.makeView(withIdentifier: id, owner: self) as? NSTextField) ?? {
            let t = NSTextField(labelWithString: ""); t.identifier = id; return t
        }()
        guard let b = n.branch else {
            cell.attributedStringValue = NSAttributedString(string: n.title.uppercased(), attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.secondaryLabelColor])
            return cell
        }
        let s = NSMutableAttributedString()
        if b.isCurrent { s.append(NSAttributedString(string: "● ", attributes: [.foregroundColor: NSColor.systemGreen])) }
        s.append(NSAttributedString(string: b.name, attributes: [.font: NSFont.systemFont(ofSize: 12, weight: b.isCurrent ? .bold : .regular), .foregroundColor: NSColor.labelColor]))
        if let u = b.upstream { s.append(NSAttributedString(string: "   → \(u)", attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])) }
        cell.attributedStringValue = s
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
        tv.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        tv.string = text
        tv.textContainerInset = NSSize(width: 8, height: 8)
        tv.autoresizingMask = [.width]
        let sc = UI.scroll(tv)
        sc.drawsBackground = true
        win.contentView = sc
        win.center()
        win.makeKeyAndOrderFront(nil)
        compareWindows.append(win)
    }
}
