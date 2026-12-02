import AppKit
import IDEmGit

/// PhpStorm-style Commit / Log / Branches tool window.
@MainActor public final class GitToolWindow: NSView, NSTabViewDelegate {
    public var onOpenFile: ((String, Int) -> Void)? { didSet { ctx.onOpenFile = onOpenFile } }
    public var onRepositoryChanged: (() -> Void)? { didSet { ctx.onRepositoryChanged = onRepositoryChanged } }

    private let ctx: GitContext
    private let tabs = NSTabView()
    private let commitPanel: CommitPanel
    private let logPanel: LogPanel
    private let branchesPanel: BranchesPanel
    private let spinner = NSProgressIndicator()
    private let statusLabel = UI.label("")

    public init(worktreePath: String, settings: AppSettings) {
        ctx = GitContext(root: worktreePath, settings: settings)
        commitPanel = CommitPanel(ctx: ctx)
        logPanel = LogPanel(ctx: ctx)
        branchesPanel = BranchesPanel(ctx: ctx)
        super.init(frame: NSRect(x: 0, y: 0, width: 700, height: 420))
        for (title, v) in [("Commit", commitPanel as NSView), ("Log", logPanel), ("Branches", branchesPanel)] {
            let item = NSTabViewItem(identifier: title)
            item.label = title
            item.view = v
            tabs.addTabViewItem(item)
        }
        tabs.delegate = self
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        let status = NSStackView(views: [spinner, statusLabel])
        status.spacing = 6
        status.edgeInsets = NSEdgeInsets(top: 2, left: 8, bottom: 4, right: 8)
        let root = NSStackView(views: [tabs, status])
        root.orientation = .vertical; root.spacing = 0; root.alignment = .leading
        root.distribution = .fill
        tabs.setContentHuggingPriority(.defaultLow, for: .vertical)
        tabs.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        status.setContentHuggingPriority(.required, for: .vertical)
        UI.fill(root, in: self)
        tabs.translatesAutoresizingMaskIntoConstraints = false
        tabs.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        ctx.onBusy = { [weak self] busy, text in
            guard let self else { return }
            if busy { self.spinner.startAnimation(nil); self.statusLabel.stringValue = text + "…" }
            else { self.spinner.stopAnimation(nil); self.statusLabel.stringValue = "" }
        }
        ctx.onChanged = { [weak self] in self?.reloadVisible(includeCommit: true) }
        commitPanel.reload()
    }
    public required init?(coder: NSCoder) { fatalError() }

    public func setWorktree(_ path: String) {
        guard path != ctx.root else { return }
        ctx.root = path
        reloadVisible(includeCommit: true)
    }

    public func refresh() { reloadVisible(includeCommit: true) }
    public func showCommitTab() { tabs.selectTabViewItem(at: 0) }
    public func showLogTab() { tabs.selectTabViewItem(at: 1) }
    public func showBranchesTab() { tabs.selectTabViewItem(at: 2) }

    public func apply(settings: AppSettings) {
        ctx.settings = settings
        commitPanel.applySettings()
    }

    private func reloadVisible(includeCommit: Bool) {
        if includeCommit { commitPanel.reload() }
        switch tabs.indexOfTabViewItem(tabs.selectedTabViewItem ?? NSTabViewItem()) {
        case 1: logPanel.reload()
        case 2: branchesPanel.reload()
        default: break
        }
    }

    public func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        reloadVisible(includeCommit: false)
    }
}
