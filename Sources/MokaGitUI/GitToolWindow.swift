import AppKit
import MokaCore
import MokaGit

/// PhpStorm-style Commit / Log / Branches tool window.
@MainActor public final class GitToolWindow: NSView {
    public var onOpenFile: ((String, Int) -> Void)? { didSet { ctx.onOpenFile = onOpenFile } }
    public var onRepositoryChanged: (() -> Void)? { didSet { ctx.onRepositoryChanged = onRepositoryChanged } }
    /// Shows a file's diff in the host's view. Set, the Commit tab also previews the selected file; unset, diffs open
    /// in a separate window.
    public var onShowDiff: ((GitDiffRequest) -> Void)? { didSet { ctx.onShowDiff = onShowDiff } }

    /// Opens a file with conflicts (absolute path) in the host's editor, which can resolve them.
    public var onResolveConflicts: ((String) -> Void)? { didSet { ctx.onResolveConflicts = onResolveConflicts } }

    private let ctx: GitContext
    private let tabBar = FolioTabStrip(titles: ["Commit", "Log", "Branches"])
    private let commitPanel: CommitPanel
    private let logPanel: LogPanel
    private let branchesPanel: BranchesPanel
    private let status = ThemedView()
    private let spinner = MokaLoadingView()
    private let statusLabel = ThemedLabel("", size: 12, role: .secondary)
    private let detailsLink = LinkButton(title: "Details…", target: nil, action: nil)
    private let dismissButton = FolioIconButton(symbol: "xmark", tip: "Dismiss", target: nil, action: nil)
    private var statusHeight: NSLayoutConstraint!
    private var errorTitle = "", errorText = ""
    private var currentTab = 0

    public init(worktreePath: String, settings: AppSettings) {
        ctx = GitContext(root: worktreePath, settings: settings)
        commitPanel = CommitPanel(ctx: ctx)
        logPanel = LogPanel(ctx: ctx)
        branchesPanel = BranchesPanel(ctx: ctx)
        super.init(frame: NSRect(x: 0, y: 0, width: 700, height: 420))

        let content = NSView()
        let panels: [NSView] = [commitPanel, logPanel, branchesPanel]
        for p in panels { GitKit.fill(p, in: content) }

        status.topBorder = true
        status.isHidden = true
        spinner.isDisplayedWhenStopped = false
        spinner.widthAnchor.constraint(equalToConstant: UI.Icon.regular).isActive = true
        spinner.heightAnchor.constraint(equalToConstant: UI.Icon.regular).isActive = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        detailsLink.target = self; detailsLink.action = #selector(showDetails)
        detailsLink.isHidden = true
        dismissButton.target = self; dismissButton.action = #selector(dismissStatus)
        dismissButton.isHidden = true
        let row = NSStackView(views: [spinner, statusLabel, detailsLink])
        row.spacing = 6; row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        dismissButton.translatesAutoresizingMaskIntoConstraints = false
        status.addSubview(row); status.addSubview(dismissButton)
        statusHeight = status.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: status.leadingAnchor, constant: 10),
            row.centerYAnchor.constraint(equalTo: status.centerYAnchor, constant: 0.5),
            row.trailingAnchor.constraint(lessThanOrEqualTo: dismissButton.leadingAnchor, constant: -6),
            dismissButton.trailingAnchor.constraint(equalTo: status.trailingAnchor, constant: -4),
            dismissButton.centerYAnchor.constraint(equalTo: status.centerYAnchor),
            statusHeight,
        ])

        for v in [tabBar, content, status] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            tabBar.topAnchor.constraint(equalTo: topAnchor),
            tabBar.leadingAnchor.constraint(equalTo: leadingAnchor), tabBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor), content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.bottomAnchor.constraint(equalTo: status.topAnchor),
            status.leadingAnchor.constraint(equalTo: leadingAnchor), status.trailingAnchor.constraint(equalTo: trailingAnchor),
            status.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        tabBar.onSelect = { [weak self] i in self?.showTab(i) }
        showTab(0)

        ctx.onBusy = { [weak self] busy, text in
            guard let self else { return }
            if busy {
                self.setStatus(text + "…", error: false, spinning: true)
            } else if !self.detailsLink.isHidden || self.statusLabel.role == .error {
                self.spinner.stopAnimation(nil)   // keep a failure message visible
            } else {
                self.hideStatus()
            }
        }
        ctx.onError = { [weak self] title, text in
            guard let self else { return }
            self.errorTitle = title; self.errorText = text
            let first = text.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? text
            self.setStatus("\(title) failed: \(first)", error: true, spinning: false)
        }
        ctx.onConflicts = { [weak self] title, count, text in
            guard let self else { return }
            self.errorTitle = title; self.errorText = text
            self.showTab(0, reload: false)
            self.setStatus("\(title) stopped: \(count) file\(count == 1 ? " has" : "s have") conflicts", error: true, spinning: false)
        }
        ctx.onShowHistory = { [weak self] in self?.showHistory(of: $0) }
        ctx.onChanged = { [weak self] in self?.reloadVisible(includeCommit: true) }
        commitPanel.reload()
    }
    public required init?(coder: NSCoder) { fatalError() }

    private func setStatus(_ text: String, error: Bool, spinning: Bool) {
        statusLabel.role = error ? .error : .secondary
        statusLabel.stringValue = text
        statusLabel.toolTip = error ? text : nil
        detailsLink.isHidden = !error
        dismissButton.isHidden = !error
        if spinning { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        status.isHidden = false
        statusHeight.constant = 26
    }

    private func hideStatus() {
        spinner.stopAnimation(nil)
        statusLabel.stringValue = ""
        status.isHidden = true
        statusHeight.constant = 0
    }

    @objc private func showDetails() { ctx.showDetails(title: errorTitle, text: errorText) }
    @objc private func dismissStatus() { statusLabel.role = .secondary; detailsLink.isHidden = true; hideStatus() }

    private func showTab(_ i: Int, reload: Bool = true) {
        currentTab = i
        commitPanel.isHidden = i != 0
        logPanel.isHidden = i != 1
        branchesPanel.isHidden = i != 2
        if tabBar.selectedIndex != i { tabBar.select(i, notify: false) }
        if reload { reloadVisible(includeCommit: false) }
    }

    public func setWorktree(_ path: String) {
        guard path != ctx.root else { return }
        ctx.root = path
        logPanel.leaveHistory()
        reloadVisible(includeCommit: true)
    }

    /// Reads the repository again; while another tool is in the panel's place, once it comes back.
    public func refresh() { onScreen.run { [weak self] in self?.reloadVisible(includeCommit: true) } }
    private lazy var onScreen = OnScreenWork(self)
    public override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); onScreen.viewChanged() }
    public override func viewDidUnhide() { super.viewDidUnhide(); onScreen.viewChanged() }
    public func showCommitTab() { showTab(0) }
    public func showLogTab() { showTab(1) }
    public func showBranchesTab() { showTab(2) }

    /// Lists the commits that changed a file (absolute path) in the Log, each with its diff of that file.
    public func showHistory(of path: String) {
        showTab(1, reload: false)
        logPanel.showHistory(of: path)
    }

    private static let commitNotFound = "Commit not found in current history"

    /// Opens the Log on commit `sha` of HEAD's history, with `path` (relative to the repository) selected among its
    /// files. False, with a status line, when HEAD's history does not contain it.
    @discardableResult
    public func showCommit(sha: String, path: String?) async -> Bool {
        showTab(1, reload: false)
        setStatus("Finding commit…", error: false, spinning: true)
        let found = await logPanel.reveal(sha: sha, path: path)
        if found { hideStatus() } else { setStatus(Self.commitNotFound, error: false, spinning: false) }
        return found
    }

    var logPanelForTests: LogPanel { logPanel }
    var statusTextForTests: String { statusLabel.stringValue }

    public func apply(settings: AppSettings) {
        ctx.settings = settings
        commitPanel.applySettings()
    }

    private func reloadVisible(includeCommit: Bool) {
        if includeCommit { commitPanel.reload() }
        switch currentTab {
        case 1: logPanel.reload()
        case 2: branchesPanel.reload()
        default: break
        }
    }
}
