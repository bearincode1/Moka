import AppKit
import IDEmCore
import IDEmGit
import IDEmGitUI
import IDEmReview

/// The review tool window: the request list on the left, and Overview · Changes · Comments for the selected request.
@MainActor public final class CodeReviewPanel: NSView, NSTextViewDelegate, NSSplitViewDelegate {
    public var onOpenFile: ((String, Int) -> Void)?
    public var onCheckoutInWorktree: ((_ branch: String, _ remoteRef: String) -> Void)?
    /// Opens a file of the selected request in the editor (absolute path, 1-based line, merge base).
    public var onOpenReviewFile: ((_ path: String, _ line: Int, _ baseSHA: String) -> Void)?
    /// The selected request changed, so the editor banner can follow.
    public var onContextChanged: (() -> Void)?
    /// Renders the request description; the app supplies its Markdown preview. Falls back to plain text.
    public var descriptionRenderer: ((String, String) -> NSView?)?

    private var worktree: String
    private var settings: AppSettings
    private let projectID: String
    private let store: ReviewStore

    private var backend: ReviewBackend?
    private var backendLoaded = false
    private var requests: [PullRequestSummary] = []
    private var selected: PullRequestSummary?
    private var details: PullRequestDetails?
    private var filter: ReviewListFilter = .open
    private var loadToken = 0, detailToken = 0
    private var busyCount = 0
    private var stored: StoredReview?
    /// Every stored review of this project, so the list can show a score for requests that were already reviewed.
    private var storedByKey: [String: StoredReview] = [:]
    private var diff: ReviewDiff?
    private var currentHead = ""
    private var currentBase = ""
    private var diffLoading = false
    private var diffFailed = false
    /// The reviewer's worktree for the selected request, created on first use.
    private var workspacePath: String?
    /// Where "next change" and "next finding" continue from.
    private var navPosition: ReviewPosition?
    /// Reviews in flight, by request key, so they keep running while the reviewer looks at something else.
    private var runningTasks: [String: Task<Void, Never>] = [:]
    private var runningProgress: [String: String] = [:]
    /// Bumped whenever the selection or worktree changes, so a run that finishes late cannot land on another request.
    private var selectionToken = 0
    private var tab = 0

    private let filterControl = NSPopUpButton(frame: .zero, pullsDown: false)
    private let split = ThemedSplitView()
    private var listPane: NSView!
    private var didPositionSplit = false
    private var listWidthPref: NSLayoutConstraint!
    private var listHeightPref: NSLayoutConstraint!
    private let listRows = ReviewRowsList()
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let titleLabel = NSTextField(wrappingLabelWithString: "Select a request")
    private let metaLabel = NSTextField(labelWithString: "")
    private let tabs = FlatTabBar(titles: ["Overview", "Changes", "Comments"])
    private let overview = ReviewOverviewView(frame: .zero)
    private let changes = ReviewChangesListView(frame: .zero)
    private let commentsView = NSTextView()
    private let commentsScroll = NSScrollView()
    private let descView = NSTextView()
    private let descScroll = NSScrollView()
    private let descContainer = NSView()
    private var browserBtn, checkoutBtn, commentBtn, approveBtn, mergeBtn, refreshBtn: NSButton!

    public init(worktreePath: String, projectID: String, settings: AppSettings, storeDirectory: URL) {
        self.worktree = worktreePath
        self.projectID = projectID
        self.settings = settings
        self.store = ReviewStore(directory: storeDirectory)
        super.init(frame: NSRect(x: 0, y: 0, width: 900, height: 520))
        build()
        wire()
    }
    required init?(coder: NSCoder) { fatalError() }

    private var didInitialLoad = false
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, !didInitialLoad {
            didInitialLoad = true
            refresh()
            let root = worktree, id = projectID
            Task { await ReviewWorktreeSweeper.sweep(projectRoot: root, worktreeRoot: ReviewEngine.defaultWorktreeRoot, projectID: id) }
        }
    }

    // MARK: Public API

    public func setWorktree(_ path: String) {
        guard path != worktree else { return }
        if workspacePath != path { closeReviewWorkspace() }
        selectionToken += 1
        worktree = path
        backend = nil; backendLoaded = false
        requests = []; selected = nil; details = nil; stored = nil; diff = nil; currentHead = ""; currentBase = ""
        navPosition = nil
        reloadListUI(); showDetails()
        refresh()
    }

    public func apply(settings: AppSettings) { self.settings = settings }

    /// Stops every running review; called when the plugin is switched off.
    public func cancelReview() {
        runningTasks.values.forEach { $0.cancel() }
        runningTasks.removeAll()
        runningProgress.removeAll()
    }

    private func cancelSelectedReview() {
        guard let key = selectedKey, let task = runningTasks[key] else { return }
        task.cancel()
    }

    private var selectedKey: String? {
        guard let sel = selected, let be = backend else { return nil }
        return StoredReview.key(provider: be.provider.rawValue, number: sel.number)
    }

    /// A vanished working folder makes every CLI call fail with "not found", so say what really happened.
    private func worktreeIsGone() -> Bool {
        guard !FileManager.default.fileExists(atPath: worktree) else { return false }
        setStatus("The folder \(worktree) no longer exists. Reopen the project to review its requests.")
        return true
    }

    public func refresh() {
        if worktreeIsGone() { return }
        loadToken += 1
        let token = loadToken
        let wt = worktree, f = filter
        setStatus("Loading…")
        begin()
        Task { [weak self] in
            var be = self?.backend
            if be == nil, let s = self, !s.backendLoaded {
                be = await ReviewBackendFactory.detect(worktree: wt)
            }
            guard let self else { return }
            guard token == self.loadToken else { self.end(); return }
            if be != nil { self.backend = be; self.backendLoaded = true }
            guard let be else {
                self.end(); self.requests = []; self.reloadListUI()
                self.backendLoaded = true
                self.setStatus("No GitHub or GitLab \"origin\" remote was detected for this worktree.")
                return
            }
            do {
                let list = try await be.list(state: f)
                guard token == self.loadToken else { self.end(); return }
                self.requests = list
                self.reloadListUI()
                self.setStatus(list.isEmpty ? "No \(be.provider.requestNoun.lowercased()) found." : "")
                self.titleLabel.stringValue = "Select a \(be.provider == .github ? "pull request" : "merge request")"
            } catch {
                guard token == self.loadToken else { self.end(); return }
                self.requests = []; self.reloadListUI()
                self.setStatus(error.localizedDescription)
            }
            self.end()
        }
    }

    // MARK: Layout

    private func build() {
        filterControl.addItems(withTitles: ReviewListFilter.allCases.map(\.title))
        filterControl.selectItem(at: 0)
        filterControl.target = self
        filterControl.action = #selector(filterChanged)
        filterControl.controlSize = .small
        filterControl.font = .systemFont(ofSize: 12)
        filterControl.setContentHuggingPriority(.required, for: .horizontal)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.textColor = .secondaryLabelColor
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.maximumNumberOfLines = 0
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        statusLabel.setContentHuggingPriority(.required, for: .vertical)

        listRows.onSelect = { [weak self] row in self?.selectRow(row) }

        let filterSpacer = NSView(); filterSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        refreshBtn = ToolbarIconButton(symbol: "arrow.clockwise", tip: "Refresh", target: self, action: #selector(refreshPressed))
        let filterRow = NSStackView(views: [filterControl, spinner, filterSpacer, refreshBtn])
        filterRow.orientation = .horizontal
        let left = NSStackView(views: [filterRow, listRows, statusLabel])
        left.orientation = .vertical
        left.alignment = .leading
        left.distribution = .fill
        left.spacing = 6
        left.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        for v in [filterRow, listRows, statusLabel] as [NSView] {
            v.widthAnchor.constraint(equalTo: left.widthAnchor, constant: -12).isActive = true
        }
        listRows.setContentHuggingPriority(.init(1), for: .vertical)
        left.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).withPriority(.init(300)).isActive = true

        titleLabel.font = .boldSystemFont(ofSize: 15)
        titleLabel.maximumNumberOfLines = 3
        titleLabel.isSelectable = true
        metaLabel.textColor = .secondaryLabelColor
        metaLabel.font = .systemFont(ofSize: 11)
        metaLabel.lineBreakMode = .byTruncatingTail

        browserBtn = ToolbarIconButton(symbol: "safari", tip: "Open in Browser", target: self, action: #selector(openInBrowser))
        checkoutBtn = ToolbarIconButton(symbol: "arrow.triangle.branch", tip: "Check Out in Worktree", target: self, action: #selector(checkoutInWorktree))
        commentBtn = ToolbarIconButton(symbol: "text.bubble", tip: "Comment…", target: self, action: #selector(addComment))
        approveBtn = ToolbarIconButton(symbol: "checkmark.seal", tip: "Approve", target: self, action: #selector(approve))
        mergeBtn = ToolbarIconButton(symbol: "arrow.triangle.merge", tip: "Merge…", target: self, action: #selector(merge))
        let buttonRow = NSStackView(views: [browserBtn, checkoutBtn, commentBtn, approveBtn, mergeBtn, tabs])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 4

        tabs.onSelect = { [weak self] index in
            self?.tab = index
            self?.showTab()
        }

        commentsView.isEditable = false
        commentsView.isSelectable = true
        commentsView.drawsBackground = false
        commentsView.font = .systemFont(ofSize: 12)
        commentsView.textContainerInset = NSSize(width: 4, height: 4)
        commentsView.isVerticallyResizable = true
        commentsView.isHorizontallyResizable = false
        commentsView.autoresizingMask = [.width]
        commentsView.textContainer?.widthTracksTextView = true
        commentsView.delegate = self
        commentsScroll.documentView = commentsView
        commentsScroll.hasVerticalScroller = true
        commentsScroll.borderType = .bezelBorder
        commentsScroll.translatesAutoresizingMaskIntoConstraints = false

        descView.isEditable = false
        descView.isSelectable = true
        descView.drawsBackground = false
        descView.font = .systemFont(ofSize: 12)
        descView.textContainerInset = NSSize(width: 4, height: 4)
        descView.isVerticallyResizable = true
        descView.isHorizontallyResizable = false
        descView.autoresizingMask = [.width]
        descView.textContainer?.widthTracksTextView = true
        descScroll.documentView = descView
        descScroll.hasVerticalScroller = true
        descScroll.borderType = .bezelBorder
        descScroll.translatesAutoresizingMaskIntoConstraints = false
        descContainer.translatesAutoresizingMaskIntoConstraints = false
        descContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 70).isActive = true
        descContainer.heightAnchor.constraint(lessThanOrEqualToConstant: 180).isActive = true
        descContainer.setContentHuggingPriority(.required, for: .vertical)
        descContainer.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        let right = NSStackView(views: [titleLabel, metaLabel, descContainer, buttonRow, tabs, overview, changes,
                                        commentsScroll])
        right.orientation = .vertical
        right.alignment = .leading
        right.distribution = .fill
        right.spacing = 5
        right.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        for v in [titleLabel, metaLabel, descContainer, tabs, overview, changes, commentsScroll] as [NSView] {
            v.widthAnchor.constraint(equalTo: right.widthAnchor, constant: -16).isActive = true
        }
        // The visible tab content takes all the height the detail pane has; the header rows only take what they need.
        for v in [overview, changes, commentsScroll] as [NSView] {
            v.setContentHuggingPriority(.init(1), for: .vertical)
            v.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        }
        for v in [titleLabel, metaLabel, buttonRow, tabs] as [NSView] {
            v.setContentHuggingPriority(.required, for: .vertical)
        }
        right.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).withPriority(.init(300)).isActive = true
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
        showTab()
    }

    private func wire() {
        overview.onRun = { [weak self] in self?.runReview() }
        overview.onCancel = { [weak self] in self?.cancelSelectedReview() }
        overview.onPost = { [weak self] in self?.postSelected() }
        overview.onStatus = { [weak self] id, status, comment in self?.setFindingStatus(id, status, comment: comment) }
        overview.onSelectFinding = { [weak self] finding in
            guard let self, finding.anchored else { return }
            self.openInEditor(relativePath: finding.file, line: finding.line)
        }
        changes.onOpenFile = { [weak self] path, line in self?.openInEditor(relativePath: path, line: line) }
    }

    // MARK: Reviewing in the editor

    /// Opens a file of the selected request in the editor, from a worktree at the request's head revision, so the
    /// reviewer gets syntax highlighting, completion and navigation on the request's own code.
    func openInEditor(relativePath: String, line: Int) {
        guard let sel = selected, !currentHead.isEmpty, !currentBase.isEmpty else { return }
        navPosition = ReviewPosition(file: relativePath, line: line)
        let root = worktree, id = projectID, number = sel.number, head = currentHead, base = currentBase
        Task { [weak self] in
            guard let self else { return }
            do {
                let path = try await ReviewWorkspace.ensure(projectRoot: root, root: ReviewEngine.defaultWorktreeRoot,
                                                             projectID: id, number: number, headSHA: head)
                self.workspacePath = path
                let file = (path as NSString).appendingPathComponent(relativePath)
                guard FileManager.default.fileExists(atPath: file) else {
                    self.setStatus("\(relativePath) is not in this revision.")
                    return
                }
                self.onOpenReviewFile?(file, line, base)
            } catch {
                self.showError(error)
            }
        }
    }

    /// Moves to the next or previous change or finding and opens it in the editor.
    public func navigate(_ direction: ReviewNavigation) {
        let forward = direction == .nextChange || direction == .nextFinding
        let positions: [ReviewPosition]
        switch direction {
        case .nextChange, .previousChange:
            guard let diff else { setStatus("The diff is still loading."); return }
            positions = ReviewPositions.changes(in: diff)
        case .nextFinding, .previousFinding:
            positions = ReviewPositions.findings(stored?.findings ?? [])
        }
        guard let target = ReviewPositions.step(from: navPosition, in: positions, forward: forward) else {
            let what = (direction == .nextFinding || direction == .previousFinding) ? "anchored findings" : "changes"
            setStatus("No \(what) to go to.")
            return
        }
        openInEditor(relativePath: target.file, line: target.line)
    }

    /// "Reviewing #12 · code-review → main", for the editor banner.
    public var reviewContextTitle: String? {
        guard let s = selected else { return nil }
        return "Reviewing #\(s.number) · \(s.sourceBranch) → \(s.targetBranch)"
    }

    /// "code-review → main · 3 files · +41 −12", for the editor banner.
    public var reviewContextSubtitle: String? {
        guard let s = selected else { return nil }
        var parts = ["\(s.sourceBranch) → \(s.targetBranch)"]
        if let diff {
            parts.append("\(diff.files.count) file\(diff.files.count == 1 ? "" : "s")")
            parts.append("+\(diff.additions) −\(diff.deletions)")
        }
        return parts.joined(separator: " · ")
    }

    /// Removes the reviewer's worktree for the selected request, if one was created.
    public func closeReviewWorkspace() {
        guard let path = workspacePath else { return }
        workspacePath = nil
        let root = worktree
        Task { await ReviewWorkspace.remove(projectRoot: root, path: path) }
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
    public func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt i: Int) -> CGFloat {
        splitView.isVertical ? 200 : 100
    }
    public func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt i: Int) -> CGFloat {
        splitView.isVertical ? splitView.bounds.width - 260 : splitView.bounds.height - 200
    }

    // MARK: Busy / status

    private func begin() { busyCount += 1; spinner.startAnimation(nil); updateButtons() }
    private func end() { busyCount = max(0, busyCount - 1); if busyCount == 0 { spinner.stopAnimation(nil) }; updateButtons() }
    private func setStatus(_ s: String) { statusLabel.stringValue = s; statusLabel.isHidden = s.isEmpty }
    private var reviewing: Bool { selectedKey.map { runningTasks[$0] != nil } ?? false }

    private func updateButtons() {
        let has = selected != nil
        let idle = busyCount == 0 && !reviewing
        let open = selected?.state == "open"
        browserBtn?.isEnabled = has
        checkoutBtn?.isEnabled = has && idle
        commentBtn?.isEnabled = has && idle
        approveBtn?.isEnabled = has && idle && open
        mergeBtn?.isEnabled = has && idle && open
        refreshBtn?.isEnabled = !reviewing
    }

    /// Selects a tab; used by the harness and tests.
    public func selectTab(_ index: Int) {
        tab = max(0, min(2, index))
        showTab()
    }

    private func showTab() {
        tabs.select(tab, notify: false)
        overview.isHidden = tab != 0
        changes.isHidden = tab != 1
        commentsScroll.isHidden = tab != 2
        if tab == 1 { loadDiffIfNeeded() }
    }

    // MARK: List

    @objc private func filterChanged() {
        filter = ReviewListFilter.allCases[max(0, filterControl.indexOfSelectedItem)]
        refresh()
    }

    @objc private func refreshPressed() {
        refresh()
        guard selected != nil else { return }
        loadDetails()
        loadHead()
        diffFailed = false
        if tab == 1 { loadDiffIfNeeded() }
    }

    private func reloadListUI() {
        storedByKey = store.load()
        listRows.setRows(requests.map { request in
            let key = backend.map { StoredReview.key(provider: $0.provider.rawValue, number: request.number) }
            let running = key.map { runningTasks[$0] != nil } ?? false
            return RequestRowView(title: Self.requestTitle(request), subtitle: Self.requestSubtitle(request),
                                  pill: scorePill(Self.scoreCell(scorecard: scorecard(for: request), running: running)))
        })
        if let s = selected, let row = requests.firstIndex(where: { $0.number == s.number }) {
            listRows.select(row)
        }
    }

    /// The scorecard of a request's stored review, or nil when it has not been reviewed.
    private func scorecard(for request: PullRequestSummary) -> ReviewScorecard? {
        guard let be = backend,
              let review = storedByKey[StoredReview.key(provider: be.provider.rawValue, number: request.number)] else {
            return nil
        }
        return ReviewScorecardBuilder.build(findings: review.findings, summary: review.summary,
                                            coverage: review.coverage, stats: review.stats,
                                            ciStatus: request.checksStatus ?? review.ciStatus)
    }

    static func requestTitle(_ p: PullRequestSummary) -> NSAttributedString {
        let out = NSMutableAttributedString()
        func add(_ s: String, _ color: NSColor = .labelColor, bold: Bool = false, size: CGFloat = 12) {
            out.append(NSAttributedString(string: s, attributes: [
                .foregroundColor: color, .font: bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size)]))
        }
        add("#\(p.number)  ", .secondaryLabelColor)
        if p.isDraft { add("DRAFT  ", .systemGray, bold: true, size: 10) }
        add(p.title, .labelColor, bold: true)
        return out
    }

    static func requestSubtitle(_ p: PullRequestSummary) -> NSAttributedString {
        let out = NSMutableAttributedString()
        func add(_ s: String, _ color: NSColor = .secondaryLabelColor, size: CGFloat = 10) {
            out.append(NSAttributedString(string: s, attributes: [
                .foregroundColor: color, .font: NSFont.systemFont(ofSize: size)]))
        }
        switch p.checksStatus {
        case "success": add("● ", .systemGreen)
        case "failure": add("● ", .systemRed)
        case "pending": add("● ", .systemOrange)
        default: break
        }
        switch p.reviewDecision {
        case "approved": add("✓ approved   ", .systemGreen)
        case "changes_requested": add("✗ changes requested   ", .systemRed)
        default: break
        }
        add("\(p.author)  ·  \(p.sourceBranch) → \(p.targetBranch)")
        if p.state != "open" { add("  ·  \(p.state)") }
        return out
    }

    /// The score pill in the request list: the score in its readiness colour, or nothing when there is no review.
    static func scoreCell(scorecard: ReviewScorecard?, running: Bool = false) -> NSAttributedString {
        if running {
            return NSAttributedString(string: "  …  ", attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.secondaryLabelColor])
        }
        guard let scorecard else { return NSAttributedString(string: "") }
        guard let score = scorecard.score else {
            return NSAttributedString(string: "–", attributes: [
                .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.tertiaryLabelColor])
        }
        let color = ReviewOverviewView.color(for: scorecard.readiness)
        let out = NSMutableAttributedString(string: "  \(score)  ", attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .bold),
            .foregroundColor: color,
            .backgroundColor: color.withAlphaComponent(0.16)])
        return out
    }

    private func selectRow(_ row: Int?) {
        guard let row, row < requests.count else {
            selectionToken += 1
            selected = nil; details = nil; stored = nil; diff = nil; currentHead = ""; currentBase = ""
            diffLoading = false; diffFailed = false; navPosition = nil
            showDetails(); return
        }
        let request = requests[row]
        // Re-selecting the current request (a list refresh, a click on the same row) must not throw away loaded state
        // or a review that is still running.
        if request.number == selected?.number, details != nil || stored != nil || reviewing { return }
        selectionToken += 1
        selected = request
        details = nil; stored = nil; diff = nil; currentHead = ""; currentBase = ""
        diffLoading = false; diffFailed = false; navPosition = nil
        showDetails()
        loadDetails()
        loadStored()
        loadHead()
        loadDiff()
    }

    // MARK: Details

    private func loadDetails() {
        guard !worktreeIsGone(), let be = backend, let sel = selected else { return }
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

    /// The forge's current head, for the stale check. Cheap: no git fetch.
    private func loadHead() {
        guard !worktreeIsGone(), let be = backend, let sel = selected else { return }
        let token = selectionToken
        Task { [weak self] in
            guard let self, let revisions = try? await be.revisions(number: sel.number),
                  token == self.selectionToken else { return }
            self.currentHead = revisions.head
            self.refreshReviewViews()
        }
    }

    /// Fetches the revision and builds the diff the Changes tab shows. Only done when that tab is opened.
    private func loadDiffIfNeeded() {
        guard diff == nil, !diffLoading, !diffFailed, selected != nil, backend != nil else { return }
        loadDiff()
    }

    private func loadDiff() {
        guard !worktreeIsGone(), let be = backend, let sel = selected else { return }
        let token = selectionToken
        let root = worktree
        diffLoading = true
        refreshReviewViews()
        Task { [weak self] in
            guard let self else { return }
            do {
                let revisions = try await be.revisions(number: sel.number)
                let head = try await ReviewEngine.resolveHead(provider: be.provider, number: sel.number,
                                                             sourceBranch: sel.sourceBranch,
                                                             forgeHead: revisions.head, root: root)
                let tip = try await ReviewEngine.fetchRef(sel.targetBranch, root: root)
                let base = try await ReviewEngine.resolveBase(forgeBase: revisions.base, targetTip: tip, head: head,
                                                              root: root)
                let raw = try await ReviewEngine.git(["diff", "--no-ext-diff", "--no-textconv", "--no-renames",
                                                      "--unified=3", base, head], cwd: root) { .diffFailed($0) }
                guard token == self.selectionToken else { return }
                self.diffLoading = false
                self.currentHead = head
                self.currentBase = base
                self.diff = ReviewDiffParser.parse(raw)
                self.showDetails()
            } catch {
                guard token == self.selectionToken else { return }
                self.diffLoading = false
                self.diffFailed = true
                self.diff = nil
                self.setStatus("Could not load the diff: \(error.localizedDescription)")
                self.showDetails()
            }
        }
    }

    private func loadStored() {
        guard let sel = selected, let be = backend else { stored = nil; return }
        stored = store.review(key: StoredReview.key(provider: be.provider.rawValue, number: sel.number))
    }

    /// The stored review's findings for one file of the request, by path relative to the worktree.
    public func findings(forFile relativePath: String) -> [ReviewFinding] {
        (stored?.findings ?? []).filter { $0.file == relativePath }
    }

    public var isStale: Bool {
        guard let stored else { return false }
        return stored.isStale(currentHead: currentHead)
    }

    private func showDetails() {
        updateButtons()
        guard let sel = selected else {
            titleLabel.stringValue = backend.map { "Select a \($0.provider == .github ? "pull request" : "merge request")" } ?? "Select a request"
            metaLabel.stringValue = ""
            showDescription("")
            commentsView.string = ""
            refreshReviewViews()
            return
        }
        let s = details?.summary ?? sel
        titleLabel.stringValue = "#\(s.number)  \(s.title)"
        var meta = "\(s.author)  ·  \(s.sourceBranch) → \(s.targetBranch)  ·  \(s.state)"
        if s.isDraft { meta += "  ·  draft" }
        if let c = s.checksStatus { meta += "  ·  checks: \(c)" }
        if let r = s.reviewDecision { meta += "  ·  \(r.replacingOccurrences(of: "_", with: " "))" }
        metaLabel.stringValue = meta
        onContextChanged?()
        if let d = details {
            showDescription(d.body)
            commentsView.textStorage?.setAttributedString(Self.commentsText(d.comments, worktree: worktree))
        } else {
            showDescription("Loading…")
            commentsView.string = "Loading…"
        }
        refreshReviewViews()
    }

    /// Shows the request description, rendered by the app when it supplies a renderer.
    private func showDescription(_ body: String) {
        descContainer.subviews.forEach { $0.removeFromSuperview() }
        let view: NSView
        if let rendered = descriptionRenderer?(body, worktree) {
            view = rendered
        } else {
            let text = MarkdownLite.strip(body)
            descView.string = text.isEmpty ? "(no description)" : text
            view = descScroll
        }
        view.translatesAutoresizingMaskIntoConstraints = false
        descContainer.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: descContainer.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: descContainer.trailingAnchor),
            view.topAnchor.constraint(equalTo: descContainer.topAnchor),
            view.bottomAnchor.constraint(equalTo: descContainer.bottomAnchor),
        ])
    }

    private func refreshReviewViews() {
        let review = stored
        let ciStatus = details?.summary.checksStatus ?? selected?.checksStatus ?? review?.ciStatus
        let scorecard = review.map {
            ReviewScorecardBuilder.build(findings: $0.findings, summary: $0.summary, coverage: $0.coverage,
                                         stats: $0.stats, ciStatus: ciStatus)
        }
        overview.update(review: review, scorecard: scorecard, stale: isStale, busy: reviewing,
                        postable: review?.findings.filter(\.isPostable).count ?? 0)
        if let key = selectedKey, let progress = runningProgress[key] { overview.setProgress(progress) }
        let message: String? = selected == nil ? "Select a request to see its changes."
            : (diffLoading ? "Loading the diff…" : (diffFailed ? "The diff could not be loaded. Press Refresh to try again." : nil))
        changes.update(diff: diff, findings: review?.findings ?? [], message: message)
    }

    static func commentsText(_ comments: [ReviewComment], worktree: String) -> NSAttributedString {
        let out = NSMutableAttributedString()
        if comments.isEmpty {
            return NSAttributedString(string: "(no comments)", attributes: [.foregroundColor: NSColor.secondaryLabelColor])
        }
        let df = DateFormatter(); df.dateStyle = .medium; df.timeStyle = .short
        let sorted = comments.sorted { ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) }
        for c in sorted {
            out.append(NSAttributedString(string: c.author, attributes: [.font: NSFont.boldSystemFont(ofSize: 12)]))
            if let d = c.createdAt {
                out.append(NSAttributedString(string: "  \(df.string(from: d))", attributes: [
                    .font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.secondaryLabelColor]))
            }
            if c.isResolved == true {
                out.append(NSAttributedString(string: "  (resolved)", attributes: [
                    .font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.systemGreen]))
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
                .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor]))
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

    // MARK: Review

    private var reviewProfile: AgentProfile? {
        let profiles = settings.effectiveAgentProfiles
        if let id = settings.reviewAgentProfileID, let p = profiles.first(where: { $0.id == id }) { return p }
        if let p = profiles.first(where: { $0.id == settings.defaultAgentProfileID }) { return p }
        return profiles.first
    }

    private func runReview() {
        guard let be = backend, let sel = selected, let key = selectedKey else { return }
        guard let profile = reviewProfile else {
            showErrorMessage("No agent profile is configured.", "Add or enable an agent in Settings › Agents.")
            return
        }
        guard runningTasks[key] == nil else { return }
        let engine = ReviewEngine(backend: be, projectRoot: worktree, projectID: projectID, profile: profile,
                                  store: store)
        runningProgress[key] = "Starting the review…"
        runningTasks[key] = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await engine.run(number: sel.number, summary: sel) { progress in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.runningProgress[key] = progress.displayMessage
                        if self.selectedKey == key { self.overview.setProgress(progress.displayMessage) }
                    }
                }
                self.storedByKey[result.key] = result
                if self.selectedKey == key {
                    self.stored = result
                    self.currentHead = result.headSHA
                    self.setStatus("")
                }
            } catch is CancellationError {
                if self.selectedKey == key { self.setStatus("Review cancelled.") }
            } catch {
                if self.selectedKey == key { self.showError(error) }
            }
            self.runningTasks[key] = nil
            self.runningProgress[key] = nil
            self.reloadListUI()
            self.updateButtons()
            self.refreshReviewViews()
            self.onContextChanged?()
        }
        reloadListUI()
        updateButtons()
        refreshReviewViews()
    }

    /// The request's diff for one file, for the inline review view.
    public func diffFile(for relativePath: String) -> ReviewDiffFile? { diff?.file(path: relativePath) }

    /// Adds a comment of the reviewer's own on one line, ready to post.
    public func addManualComment(file: String, line: Int, body: String) {
        addManualComment(file: file, startLine: line, endLine: line, body: body)
    }

    /// Adds a comment of the reviewer's own on a range of lines, ready to post.
    public func addManualComment(file: String, startLine: Int, endLine: Int, body: String) {
        guard let stored else { setStatus("This request has no review to comment on yet."); return }
        let lower = max(1, min(startLine, endLine)), upper = max(1, max(startLine, endLine))
        let finding = ReviewFinding(id: "manual-" + UUID().uuidString, file: file, line: upper, startLine: lower,
                                    title: "", comment: body, rationale: "", nextAction: "", severity: .info,
                                    category: .unknown, anchored: true, status: .accepted)
        try? store.update(key: stored.key) { $0.findings.append(finding) }
        self.stored = store.review(key: stored.key)
        if let current = self.stored { storedByKey[current.key] = current }
        refreshReviewViews()
        onContextChanged?()
    }

    public func setFindingStatus(_ id: String, _ status: FindingStatus, comment: String?) {
        guard let stored else { setStatus("No review is loaded for this request."); return }
        var changed = false
        try? store.update(key: stored.key) { review in
            guard let i = review.findings.firstIndex(where: { $0.id == id }) else { return }
            changed = true
            review.findings[i].status = status
            review.findings[i].postError = nil
            if let comment { review.findings[i].comment = comment }
        }
        if !changed { setStatus("That finding is no longer part of this review.") }
        self.stored = store.review(key: stored.key)
        if let current = self.stored { storedByKey[current.key] = current }
        refreshReviewViews()
        onContextChanged?()
    }

    public func editFinding(_ finding: ReviewFinding) {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 460, height: 140))
        let text = NSTextView(frame: scroll.bounds)
        text.isRichText = false
        text.font = .systemFont(ofSize: 12)
        text.string = finding.comment
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let alert = NSAlert()
        alert.messageText = "Edit the comment for \(finding.locationLabel)"
        alert.accessoryView = scroll
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = text
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let edited = text.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !edited.isEmpty else { return }
        setFindingStatus(finding.id, .edited, comment: edited)
    }

    private func postSelected() {
        guard let be = backend, let stored, let sel = selected else { return }
        let poster = ReviewPoster(backend: be)
        let token = selectionToken
        begin()
        Task { [weak self] in
            defer { self?.end() }
            do {
                let outcomes = try await poster.post(number: sel.number, headSHA: stored.headSHA,
                                                     findings: stored.findings)
                try? self?.store.update(key: stored.key) { review in
                    for (id, outcome) in outcomes {
                        guard let i = review.findings.firstIndex(where: { $0.id == id }) else { continue }
                        switch outcome {
                        case .success:
                            review.findings[i].status = .posted
                            review.findings[i].postError = nil
                        case .failure(let error):
                            review.findings[i].status = .failed
                            review.findings[i].postError = error.localizedDescription
                        }
                    }
                }
                guard let self, self.selectionToken == token else { return }
                let failed = outcomes.values.filter { if case .failure = $0 { return true }; return false }.count
                self.setStatus(failed == 0 ? "Posted \(outcomes.count) comment(s)." : "\(failed) of \(outcomes.count) comment(s) failed.")
                self.stored = self.store.review(key: stored.key)
                self.refreshReviewViews()
                self.loadDetails()
            } catch {
                guard let self, self.selectionToken == token else { return }
                self.showError(error)
            }
        }
    }

    // MARK: Forge actions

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

    // MARK: Automation

    /// Harness: start a review of the selected request.
    public func runReviewForAutomation() { runReview() }

    /// Harness: what the panel currently shows.
    public func automationState() -> String {
        [
            "requests=\(requests.count)",
            "selected=\(selected.map { "#\($0.number) \($0.title)" } ?? "none")",
            "head=\(currentHead)",
            "diffFiles=\(diff?.files.count ?? 0)",
            "review=\(stored.map { "head \($0.headSHA) risk \($0.risk) findings \($0.findings.count)" } ?? "none")",
            "stale=\(isStale)",
            "status=\(statusLabel.stringValue)",
        ].joined(separator: "\n")
    }

    private func showError(_ error: Error) {
        showErrorMessage("\(backend?.provider.displayName ?? "Review") operation failed", error.localizedDescription)
    }

    private func showErrorMessage(_ title: String, _ detail: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "OK")
        if let w = window { alert.beginSheetModal(for: w, completionHandler: nil) } else { alert.runModal() }
    }
}

private extension NSLayoutConstraint {
    func withPriority(_ p: NSLayoutConstraint.Priority) -> NSLayoutConstraint { priority = p; return self }
}
