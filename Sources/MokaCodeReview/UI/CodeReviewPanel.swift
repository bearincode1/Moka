import AppKit
import MokaAgents
import MokaCore
import MokaGit
import MokaGitUI
import MokaReview

/// The review tool window: the request list on the left, and Overview · Changes · Discussion for the selected request.
@MainActor public final class CodeReviewPanel: NSView, NSTextViewDelegate, NSSplitViewDelegate {
    public var onOpenFile: ((String, Int) -> Void)?
    public var onCheckoutInWorktree: ((_ branch: String, _ remoteRef: String) -> Void)?
    /// Opens a file of the selected request in the editor (absolute path, 1-based line, merge base).
    public var onOpenReviewFile: ((_ path: String, _ line: Int, _ baseSHA: String) -> Void)?
    /// The selected request changed, so the editor banner can follow.
    public var onContextChanged: (() -> Void)?
    /// Renders the request description; the app supplies its Markdown preview. Falls back to plain text.
    public var descriptionRenderer: ((String, String) -> NSView?)?
    /// The project's pickiness, preselected in the run form.
    public var reviewLevel: ReviewLevel = .balanced
    /// Where the brief's ticket comes from (Jira when it is set up for the project).
    public var ticketSource: (any ReviewTicketSource)?
    /// The Moka executable that serves the review tools; nil leaves the agent its own read tools.
    public var toolsExecutable: String?
    /// The project's instructions switch: off keeps its instruction files out of the brief.
    public var projectInstructions = true
    /// Asks before posting a Diff only review; true posts.
    var confirmDiffOnlyPost: () -> Bool = {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Post a review that only saw the diff?"
        alert.informativeText = "The reviewer read nothing beyond the changed lines, so these comments rest on the diff alone."
        alert.addButton(withTitle: "Post")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private var worktree: String
    private var settings: AppSettings
    private let projectID: String
    private let store: ReviewStore

    private var backend: ReviewBackend?
    private var backendLoaded = false
    private var requests: [PullRequestSummary] = []
    private var selected: PullRequestSummary?
    private var details: PullRequestDetails?
    /// The list opens on the requests waiting for your review: they're what you came for, and listing every open
    /// request first is slower on busy repositories.
    private var filter: ReviewListFilter = .reviewRequested
    var listFilter: ReviewListFilter { filter }
    /// The filter the popup and the Roast tabs show (tests).
    var shownFilterTitles: [String] {
        [filterControl.titleOfSelectedItem ?? "", ReviewListFilter.allCases[roastTabs.selectedSegment].title]
    }
    private var loadToken = 0, detailToken = 0
    private var busyCount = 0
    private var stored: StoredReview?
    /// Every stored review of this project, so the list can show a score for requests that were already reviewed.
    private var storedByKey: [String: StoredReview] = [:]
    private var diff: ReviewDiff?
    /// Requests whose comments are being posted.
    private(set) var postingKeys: Set<String> = []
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

    private let filterControl = FlatPopUpButton(pullsDown: false)
    // Roast sidebar: the heading with counts, the quiet filter tabs and a rounded search box. Today's filter row and
    // search field stay in the stack and swap with them when the theme changes.
    private let roastSpinner = MokaLoadingView()
    private lazy var roastRefresh = ToolbarIconButton(symbol: "arrow.clockwise", tip: "Refresh", target: self, action: #selector(refreshPressed))
    private lazy var roastHeader = SidebarHeader(title: "Reviews", accessories: [roastSpinner, roastRefresh])
    private let roastTabs = QuietSegmentedControl(titles: ReviewListFilter.allCases.map(CodeReviewPanel.shortTitle))
    private let roastSearch = FieldTextBox(placeholder: "Search or #number", height: 34, leadingSymbol: "magnifyingglass")
    private var roastTop: NSStackView!
    private var plainTop: [NSView] = []
    private var themeObserver: NSObjectProtocol?
    private(set) var sidebarIsRoast = false
    /// The look the list rows were built for: Roast cards carry their theme's colours, so a light/dark flip rebuilds them.
    private var sidebarLook: (roast: Bool, dark: Bool)?
    private let searchField = ChromeSearchField()
    private var searchText = ""
    private let split = ThemedSplitView()
    private var listPane: NSView!
    public var isSidebarHidden: Bool {
        get { listPane.isHidden }
        set {
            guard newValue != listPane.isHidden else { return }
            listPane.isHidden = newValue
            listWidthPref.isActive = !newValue && split.isVertical
            listHeightPref.isActive = !newValue && !split.isVertical
            split.adjustSubviews()
            didPositionSplit = false
            needsLayout = true
        }
    }

    /// The rounded surface holding the detail pane (tests).
    private(set) var detailSurface: ThemedView!

    /// `content` on a rounded surface filled with `fill`, which clips it at its corners.
    private static func surface(_ content: NSView, fill: @escaping (ChromeTheme) -> NSColor) -> ThemedView {
        let v = ThemedView()
        v.fill = fill
        v.cornerRadius = UI.Radius.large
        v.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: v.leadingAnchor), content.trailingAnchor.constraint(equalTo: v.trailingAnchor),
            content.topAnchor.constraint(equalTo: v.topAnchor), content.bottomAnchor.constraint(equalTo: v.bottomAnchor),
        ])
        v.setContentHuggingPriority(.defaultLow, for: .horizontal); v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        v.setContentHuggingPriority(.defaultLow, for: .vertical); v.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return v
    }
    private var didPositionSplit = false
    private var listWidthPref: NSLayoutConstraint!
    private var listHeightPref: NSLayoutConstraint!
    private let listRows = ReviewRowsList()
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let spinner = MokaLoadingView()
    private let numberLabel = lineLabel(font: RV.mono(15, bold: true), color: RV.dim)
    private let titleLabel = NSTextField(wrappingLabelWithString: "Select a request")
    /// The request's state, branches, author, checks and decision, as tags.
    private let metaRow = FlowRow()
    /// Plain text of the meta line, for the harness and tests.
    private(set) var metaText = ""
    private let tabs = FlatTabBar(titles: ["Overview", "Changes", "Discussion"])
    private let discussion = ThemedSplitView()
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
        applySidebarLook()
        themeObserver = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applySidebarLook() }
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) } }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applySidebarLook()
    }

    /// The filter's title in the Roast tabs, short enough for four segments in a sidebar.
    nonisolated static func shortTitle(_ f: ReviewListFilter) -> String { f == .reviewRequested ? "Requested" : f.title }

    private func buildRoastSidebar() {
        roastSpinner.isDisplayedWhenStopped = false
        roastSpinner.widthAnchor.constraint(equalToConstant: UI.Icon.regular).isActive = true
        roastSpinner.heightAnchor.constraint(equalToConstant: UI.Icon.regular).isActive = true
        roastTabs.translatesAutoresizingMaskIntoConstraints = false
        roastTabs.heightAnchor.constraint(equalToConstant: QuietSegmentedControl.height).isActive = true
        roastTabs.setAccessibilityLabel("Request filter")
        roastTabs.select(ReviewListFilter.allCases.firstIndex(of: filter) ?? 0, notify: false)
        roastTabs.onSelect = { [weak self] i in
            guard let self else { return }
            self.filterControl.selectItem(at: i)
            self.filterChanged()
        }
        roastSearch.field.target = self
        roastSearch.field.action = #selector(roastSearchChanged)
        (roastSearch.field.cell as? NSTextFieldCell)?.sendsActionOnEndEditing = false
        NotificationCenter.default.addObserver(self, selector: #selector(roastSearchChanged),
                                               name: NSControl.textDidChangeNotification, object: roastSearch.field)
        roastHeader.toolTip = nil
        let pad = NSStackView(views: [roastTabs, roastSearch])
        pad.orientation = .vertical
        pad.spacing = 10
        pad.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        for v in [roastTabs, roastSearch] as [NSView] { v.widthAnchor.constraint(equalTo: pad.widthAnchor, constant: -12).isActive = true }
        roastTop = NSStackView(views: [roastHeader, pad])
        roastTop.orientation = .vertical
        roastTop.spacing = 4
        roastHeader.widthAnchor.constraint(equalTo: roastTop.widthAnchor, constant: 6).isActive = true
        pad.widthAnchor.constraint(equalTo: roastTop.widthAnchor).isActive = true
    }

    @objc private func roastSearchChanged() {
        searchField.stringValue = roastSearch.field.stringValue
        searchChanged()
    }

    /// Shows the Roast sidebar (heading, quiet tabs, rounded search, cards) under a Roast theme and today's otherwise.
    func applySidebarLook() {
        let roast = IconCatalog.isRoast(for: self)
        titleLabel.font = roast ? UI.Font.heading(19) : RV.sans(15, .semibold)
        roastTop.isHidden = !roast
        plainTop.forEach { $0.isHidden = roast }
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if let look = sidebarLook, look.roast == roast, look.dark == dark { return }
        let flipped = roast != sidebarIsRoast
        sidebarLook = (roast, dark)
        sidebarIsRoast = roast
        guard flipped || roast else { return }
        if roast {
            roastSearch.field.stringValue = searchField.stringValue
            roastTabs.select(ReviewListFilter.allCases.firstIndex(of: filter) ?? 0, notify: false)
        } else {
            searchField.stringValue = roastSearch.field.stringValue
        }
        reloadListUI()
    }

    /// The mono count after the heading, e.g. "3 open".
    static func countsText(_ count: Int, filter: ReviewListFilter) -> String {
        "\(count) " + (filter == .reviewRequested ? "requested" : filter.title.lowercased())
    }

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
        selectionToken += 1; changes.resetNavigation()
        worktree = path
        backend = nil; backendLoaded = false
        requests = []; selected = nil; details = nil; stored = nil; diff = nil; currentHead = ""; currentBase = ""
        navPosition = nil
        reloadListUI(); showDetails()
        refresh()
    }

    public func apply(settings: AppSettings) {
        // A changed GitLab host can turn an earlier "no remote detected" into a match.
        if settings.gitlabHost != self.settings.gitlabHost { backend = nil; backendLoaded = false }
        self.settings = settings
    }

    /// Uses `backend` instead of detecting one from the worktree's remote (tests).
    func useBackend(_ backend: ReviewBackend) {
        self.backend = backend
        backendLoaded = true
        refresh()
    }

    /// Lists `list` as if the backend had returned it (tests and snapshots).
    func showRequestsForTesting(_ list: [PullRequestSummary]) { requests = list; reloadListUI() }
    var listPaneForTesting: NSView { listPane }
    var splitForTesting: NSSplitView { split }
    var listRowViewsForTesting: [NSView] { listRows.rowViewsForTesting }
    var roastCountsForTesting: String { roastHeader.counts }

    /// Selects the request at `row` of the list (tests).
    func selectRequest(at row: Int) { listRows.select(row) }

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
        let wt = worktree, f = filter, query = searchText
        let gitlabHost = settings.gitlabHost
        setStatus("Loading…")
        begin()
        Task { [weak self] in
            var be = self?.backend
            if be == nil, let s = self, !s.backendLoaded {
                be = await ReviewBackendFactory.detect(worktree: wt, gitlabHost: gitlabHost)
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
                let list: [PullRequestSummary]
                if let n = Self.requestNumber(query) {
                    list = [try await be.summary(number: n)]
                } else {
                    list = Self.matching(try await be.list(state: f), query: query)
                }
                guard token == self.loadToken else { self.end(); return }
                self.requests = list
                self.reloadListUI()
                self.setStatus(list.isEmpty ? "No \(be.provider.requestNoun.lowercased()) found." : "")
                if self.selected == nil {
                    self.titleLabel.stringValue = "Select a \(be.provider == .github ? "pull request" : "merge request")"
                }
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
        filterControl.selectItem(at: ReviewListFilter.allCases.firstIndex(of: filter) ?? 0)
        filterControl.target = self
        filterControl.action = #selector(filterChanged)
        filterControl.setContentHuggingPriority(.required, for: .horizontal)

        searchField.placeholderString = "Search or #number"
        searchField.target = self
        searchField.action = #selector(searchChanged)

        spinner.isDisplayedWhenStopped = false
        spinner.widthAnchor.constraint(equalToConstant: UI.Icon.regular).isActive = true
        spinner.heightAnchor.constraint(equalToConstant: UI.Icon.regular).isActive = true
        spinner.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.textColor = RV.secondary
        statusLabel.font = RV.sans(UI.Font.body)
        statusLabel.maximumNumberOfLines = 0
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        statusLabel.setContentHuggingPriority(.required, for: .vertical)

        listRows.onSelect = { [weak self] row in self?.selectRow(row) }

        let filterSpacer = NSView(); filterSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        refreshBtn = ToolbarIconButton(symbol: "arrow.clockwise", tip: "Refresh", target: self, action: #selector(refreshPressed))
        let filterRow = NSStackView(views: [filterControl, spinner, filterSpacer, refreshBtn])
        filterRow.orientation = .horizontal
        buildRoastSidebar()
        plainTop = [filterRow, searchField]
        let left = NSStackView(views: [roastTop, filterRow, searchField, listRows, statusLabel])
        left.orientation = .vertical
        left.alignment = .leading
        left.distribution = .fill
        left.spacing = 6
        left.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        for v in [filterRow, searchField, listRows, statusLabel] as [NSView] {
            v.widthAnchor.constraint(equalTo: left.widthAnchor, constant: -12).isActive = true
        }
        roastTop.widthAnchor.constraint(equalTo: left.widthAnchor, constant: -12).isActive = true
        left.setCustomSpacing(10, after: roastTop)
        listRows.setContentHuggingPriority(.init(1), for: .vertical)
        left.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).withPriority(.init(300)).isActive = true

        titleLabel.font = RV.isRoast ? UI.Font.heading(19) : RV.sans(15, .semibold)
        titleLabel.textColor = RV.text
        titleLabel.maximumNumberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.cell?.truncatesLastVisibleLine = true
        titleLabel.isSelectable = true
        titleLabel.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        numberLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        numberLabel.setContentHuggingPriority(.required, for: .horizontal)

        browserBtn = ToolbarIconButton(symbol: "safari", tip: "Open in Browser", target: self, action: #selector(openInBrowser))
        checkoutBtn = ToolbarIconButton(symbol: "arrow.triangle.branch", tip: "Check Out in Worktree", target: self, action: #selector(checkoutInWorktree))
        commentBtn = ToolbarIconButton(symbol: "text.bubble", tip: "Comment…", target: self, action: #selector(addComment))
        approveBtn = ToolbarIconButton(symbol: "checkmark.seal", tip: "Approve", target: self, action: #selector(approve))
        mergeBtn = ToolbarIconButton(symbol: "arrow.triangle.merge", tip: "Merge…", target: self, action: #selector(merge))
        let buttonRow = NSStackView(views: [browserBtn, checkoutBtn, commentBtn, approveBtn, mergeBtn])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 2
        buttonRow.setContentHuggingPriority(.required, for: .horizontal)
        buttonRow.setContentCompressionResistancePriority(.required, for: .horizontal)
        let titleRow = NSStackView(views: [numberLabel, titleLabel, buttonRow])
        titleRow.orientation = .horizontal
        titleRow.alignment = .top
        titleRow.spacing = 8
        let header = ThemedView()
        header.fill = { $0.panel }
        header.translatesAutoresizingMaskIntoConstraints = false
        let headerStack = NSStackView(views: [titleRow, metaRow])
        headerStack.orientation = .vertical
        headerStack.alignment = .leading
        headerStack.spacing = 8
        headerStack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 10, right: 10)
        headerStack.translatesAutoresizingMaskIntoConstraints = false
        // The header keeps its natural height; the tab content below takes the rest.
        headerStack.setHuggingPriority(.required, for: .vertical)
        header.addSubview(headerStack)
        NSLayoutConstraint.activate([
            headerStack.topAnchor.constraint(equalTo: header.topAnchor), headerStack.bottomAnchor.constraint(equalTo: header.bottomAnchor),
            headerStack.leadingAnchor.constraint(equalTo: header.leadingAnchor), headerStack.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            titleRow.widthAnchor.constraint(equalTo: headerStack.widthAnchor, constant: -24),
            metaRow.widthAnchor.constraint(equalTo: headerStack.widthAnchor, constant: -24),
        ])

        tabs.onSelect = { [weak self] index in
            self?.tab = index
            self?.showTab()
        }

        commentsView.isEditable = false
        commentsView.isSelectable = true
        commentsView.drawsBackground = false
        commentsView.font = RV.sans(UI.Font.base)
        commentsView.textContainerInset = NSSize(width: 12, height: 10)
        commentsView.isVerticallyResizable = true
        commentsView.isHorizontallyResizable = false
        commentsView.autoresizingMask = [.width]
        commentsView.textContainer?.widthTracksTextView = true
        commentsView.delegate = self
        commentsScroll.documentView = commentsView
        commentsScroll.hasVerticalScroller = true
        commentsScroll.borderType = .noBorder
        commentsScroll.drawsBackground = false
        commentsScroll.autohidesScrollers = true
        commentsScroll.translatesAutoresizingMaskIntoConstraints = false

        descView.isEditable = false
        descView.isSelectable = true
        descView.drawsBackground = false
        descView.font = RV.sans(UI.Font.base)
        descView.textColor = RV.text
        descView.textContainerInset = NSSize(width: 12, height: 10)
        descView.isVerticallyResizable = true
        descView.isHorizontallyResizable = false
        descView.autoresizingMask = [.width]
        descView.textContainer?.widthTracksTextView = true
        descScroll.documentView = descView
        descScroll.hasVerticalScroller = true
        descScroll.borderType = .noBorder
        descScroll.drawsBackground = false
        descScroll.autohidesScrollers = true
        descScroll.translatesAutoresizingMaskIntoConstraints = false
        descContainer.translatesAutoresizingMaskIntoConstraints = false
        // Discussion: the description above, the conversation below.
        discussion.isVertical = false
        discussion.dividerStyle = .thin
        discussion.translatesAutoresizingMaskIntoConstraints = false
        discussion.addArrangedSubview(section("Description", descContainer))
        discussion.addArrangedSubview(section("Conversation", commentsScroll))

        changes.loadContents = { [weak self] file in await self?.contents(of: file) }

        let right = NSStackView(views: [header, tabs, overview, changes, discussion])
        right.orientation = .vertical
        right.alignment = .leading
        right.distribution = .fill
        right.spacing = 0
        for v in [header, tabs, overview, changes, discussion] as [NSView] {
            v.widthAnchor.constraint(equalTo: right.widthAnchor).isActive = true
        }
        // The visible tab content takes all the height the detail pane has; the header rows only take what they need.
        for v in [overview, changes, discussion] as [NSView] {
            v.setContentHuggingPriority(.init(1), for: .vertical)
            v.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        }
        for v in [header, tabs] as [NSView] {
            v.setContentHuggingPriority(.required, for: .vertical)
            v.setContentCompressionResistancePriority(.required, for: .vertical)
        }
        right.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).withPriority(.init(300)).isActive = true
        for st in [left, right, filterRow, titleRow] {
            st.setHuggingPriority(.defaultLow, for: .horizontal); st.setClippingResistancePriority(.defaultLow, for: .horizontal)
            st.setHuggingPriority(.defaultLow, for: .vertical); st.setClippingResistancePriority(.defaultLow, for: .vertical)
        }

        let leftSurface = Self.surface(left, fill: { $0.panel })
        leftSurface.cornerRadius = 0
        leftSurface.usesWindowBackdrop = true
        let rightSurface = Self.surface(right, fill: { $0.editor })
        detailSurface = rightSurface
        split.isVertical = true
        split.delegate = self
        split.islandGap = UI.Space.s
        split.translatesAutoresizingMaskIntoConstraints = false
        split.addArrangedSubview(leftSurface)
        split.addArrangedSubview(rightSurface)
        split.setHoldingPriority(.init(260), forSubviewAt: 0)
        split.setHoldingPriority(.init(240), forSubviewAt: 1)
        listPane = leftSurface
        addSubview(split)
        listWidthPref = leftSurface.widthAnchor.constraint(equalToConstant: 320).withPriority(.init(400))
        listHeightPref = leftSurface.heightAnchor.constraint(equalToConstant: 220).withPriority(.init(400))
        NSLayoutConstraint.activate([
            split.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UI.Space.s),
            split.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UI.Space.s),
            split.topAnchor.constraint(equalTo: topAnchor, constant: UI.Space.s),
            split.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -UI.Space.s),
            listWidthPref,
        ])
        updateButtons()
        showTab()
    }

    private func wire() {
        overview.onRun = { [weak self] in self?.askRunReview() }
        overview.onCancel = { [weak self] in self?.cancelSelectedReview() }
        overview.onPost = { [weak self] in self?.postSelected() }
        overview.onStatus = { [weak self] id, status, comment in self?.setFindingStatus(id, status, comment: comment) }
        overview.onSelectFinding = { [weak self] finding in self?.showInChanges(itemID: "finding:\(finding.id)") }
        overview.onEditFinding = { [weak self] finding in self?.editFinding(finding) }
        changes.onEditFinding = { [weak self] finding in self?.editFinding(finding) }
        changes.onStatus = { [weak self] id, status, comment in self?.setFindingStatus(id, status, comment: comment) }
        changes.onPostComment = { [weak self] file, line, body in try await self?.postLineComment(file: file, line: line, body: body) }
    }

    // MARK: Reviewing in Changes

    /// Shows the Changes tab and goes to a finding or comment there (`finding:<id>` / `comment:<id>`).
    func showInChanges(itemID: String) {
        selectTab(1)
        changes.focus(itemID: itemID)
    }

    /// Posts a comment the reviewer wrote in Changes on a line of the displayed diff's head, then refreshes the
    /// request's comments. Throws, so the composer keeps the draft, when it cannot be posted.
    func postLineComment(file: String, line: Int, body: String) async throws {
        guard let be = backend, let sel = selected else { throw ReviewError.failed("Select a request first.") }
        guard !currentHead.isEmpty else { throw ReviewError.failed("The diff is not loaded yet.") }
        let token = selectionToken
        try await ReviewPoster(backend: be).postComment(number: sel.number, headSHA: currentHead, path: file, line: line, body: body)
        guard token == selectionToken else { return }
        setStatus("Comment posted.")
        loadDetails()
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
        guard !isSidebarHidden, bounds.width > 0, bounds.height > 0,
              split.isVertical != wantVertical || !didPositionSplit else { return }
        didPositionSplit = true
        split.isVertical = wantVertical
        listWidthPref.isActive = wantVertical
        listHeightPref.constant = max(140, min(260, bounds.height * 0.3))
        listHeightPref.isActive = !wantVertical
        split.adjustSubviews()
        let target = wantVertical ? listWidthPref.constant : listHeightPref.constant
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isSidebarHidden, self.split.isVertical == wantVertical else { return }
            self.split.setPosition(target, ofDividerAt: 0)
        }
    }

    public func splitViewDidResizeSubviews(_ notification: Notification) {
        guard NSEvent.pressedMouseButtons != 0, let p = listPane, !p.isHidden else { return }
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

    private func begin() { busyCount += 1; spinner.startAnimation(nil); roastSpinner.startAnimation(nil); updateButtons() }
    private func end() {
        busyCount = max(0, busyCount - 1)
        if busyCount == 0 { spinner.stopAnimation(nil); roastSpinner.stopAnimation(nil) }
        updateButtons()
    }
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
        roastRefresh.isEnabled = !reviewing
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
        discussion.isHidden = tab != 2
        if tab == 1 { loadDiffIfNeeded() }
    }

    // MARK: List

    @objc private func filterChanged() {
        filter = ReviewListFilter.allCases[max(0, filterControl.indexOfSelectedItem)]
        refresh()
    }

    @objc private func searchChanged() {
        let text = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != searchText else { return }
        searchText = text
        refresh()
    }

    /// "42", "#42" or "!42" look a request up by number, whatever the selected filter.
    static func requestNumber(_ query: String) -> Int? {
        Int(query.trimmingCharacters(in: CharacterSet(charactersIn: "#!").union(.whitespaces)))
    }

    static func matching(_ list: [PullRequestSummary], query: String) -> [PullRequestSummary] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return list }
        return list.filter { [$0.title, $0.author, $0.sourceBranch, $0.targetBranch].contains { $0.lowercased().contains(q) } }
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
        let roast = sidebarIsRoast
        roastHeader.counts = Self.countsText(requests.count, filter: filter)
        listRows.setRows(requests.map { request in
            let key = backend.map { StoredReview.key(provider: $0.provider.rawValue, number: request.number) }
            let running = key.map { runningTasks[$0] != nil } ?? false
            let badge = Self.scoreBadge(scorecard: scorecard(for: request), running: running)
            if roast { return RequestCardView(request: request, badge: badge) }
            return RequestRowView(title: Self.requestTitle(request), subtitle: Self.requestSubtitle(request), badge: badge)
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
        out.append(RV.attributed("#\(p.number)  ", RV.mono(11), RV.dim))
        if p.isDraft { out.append(RV.attributed("DRAFT  ", RV.mono(10, bold: true), RV.secondary)) }
        out.append(RV.attributed(p.title, RV.sans(UI.Font.base, .medium), RV.text))
        return out
    }

    static func requestSubtitle(_ p: PullRequestSummary) -> NSAttributedString {
        let out = NSMutableAttributedString()
        func add(_ s: String, _ color: NSColor = RV.secondary) { out.append(RV.attributed(s, RV.mono(10), color)) }
        switch p.checksStatus {
        case "success": add("● ", RV.green)
        case "failure": add("● ", RV.red)
        case "pending": add("● ", RV.yellow)
        default: break
        }
        switch p.reviewDecision {
        case "approved": add("✓ approved  ", RV.green)
        case "changes_requested": add("✗ changes requested  ", RV.red)
        default: break
        }
        add("\(p.sourceBranch) → \(p.targetBranch)")
        add("  ·  \(p.author)", RV.dim)
        if p.state != "open" { add("  ·  \(p.state)", RV.dim) }
        return out
    }

    /// The score pill in the request list: the score coloured by its numeric value, or nothing when there is no review.
    static func scoreCell(scorecard: ReviewScorecard?, running: Bool = false) -> NSAttributedString {
        if running {
            return NSAttributedString(string: "  …  ", attributes: [
                .font: UI.Font.ui(12, .semibold), .foregroundColor: NSColor.secondaryLabelColor])
        }
        guard let scorecard else { return NSAttributedString(string: "") }
        guard let score = scorecard.score else {
            return NSAttributedString(string: "–", attributes: [
                .font: UI.Font.ui(12), .foregroundColor: RV.score(nil)])
        }
        let color = RV.score(score)
        let out = NSMutableAttributedString(string: "  \(score)  ", attributes: [
            .font: UI.Font.ui(12, .bold),
            .foregroundColor: color,
            .backgroundColor: color.withAlphaComponent(0.16)])
        return out
    }

    /// The score badge in the request list: the score coloured by its numeric value, "…" while a review runs.
    static func scoreBadge(scorecard: ReviewScorecard?, running: Bool) -> NSView? {
        if running { return TagView("…", color: RV.accent, font: RV.mono(11, bold: true)) }
        guard let scorecard else { return nil }
        guard let score = scorecard.score else { return TagView("–", color: RV.score(nil), filled: false, font: RV.mono(11)) }
        let tag = TagView("\(score)", color: RV.score(score), font: RV.mono(11, bold: true))
        tag.toolTip = ReviewOverviewView.readinessWord(scorecard.readiness)
        return tag
    }

    private func selectRow(_ row: Int?) {
        guard let row, row < requests.count else {
            selectionToken += 1; changes.resetNavigation()
            selected = nil; details = nil; stored = nil; diff = nil; currentHead = ""; currentBase = ""
            diffLoading = false; diffFailed = false; navPosition = nil
            showDetails(); return
        }
        let request = requests[row]
        // Re-selecting the current request (a list refresh, a click on the same row) must not throw away loaded state
        // or a review that is still running.
        if request.number == selected?.number, details != nil || stored != nil || reviewing { return }
        selectionToken += 1; changes.resetNavigation()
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
            numberLabel.stringValue = ""
            metaRow.set([])
            metaText = ""
            showDescription("")
            commentsView.string = ""
            refreshReviewViews()
            return
        }
        let s = details?.summary ?? sel
        numberLabel.stringValue = "#\(s.number)"
        titleLabel.stringValue = s.title
        showMeta(s)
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
                        postable: review?.findings.filter(\.isPostable).count ?? 0,
                        posting: selectedKey.map(postingKeys.contains) ?? false, diff: diff)
        if let key = selectedKey, let progress = runningProgress[key] { overview.setProgress(progress) }
        let message: String? = selected == nil ? "Select a request to see its changes."
            : (diffLoading ? "Loading the diff…" : (diffFailed ? "The diff could not be loaded. Press Refresh to try again." : nil))
        changes.update(diff: diff, findings: review?.findings ?? [], comments: details?.comments ?? [], message: message)
        updateTabTitles()
    }

    static func commentsText(_ comments: [ReviewComment], worktree: String) -> NSAttributedString {
        let out = NSMutableAttributedString()
        if comments.isEmpty {
            return RV.attributed("(no comments)", RV.sans(UI.Font.base), RV.secondary)
        }
        let df = DateFormatter(); df.dateStyle = .medium; df.timeStyle = .short
        let sorted = comments.sorted { ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) }
        for c in sorted {
            out.append(RV.attributed("● ", RV.mono(10), c.isResolved == true ? RV.green : RV.accent))
            out.append(RV.attributed(c.author, RV.sans(UI.Font.base, .semibold), RV.text))
            if let d = c.createdAt { out.append(RV.attributed("  \(df.string(from: d))", RV.mono(10), RV.dim)) }
            if c.isResolved == true { out.append(RV.attributed("  ✓ resolved", RV.mono(10), RV.green)) }
            out.append(NSAttributedString(string: "\n"))
            if let p = c.path {
                let abs = (worktree as NSString).appendingPathComponent(p)
                var comps = URLComponents(); comps.scheme = "moka-open"; comps.host = "file"
                comps.queryItems = [URLQueryItem(name: "path", value: abs), URLQueryItem(name: "line", value: String(max(1, c.line ?? 1))),
                                    URLQueryItem(name: "comment", value: c.id)]
                var attrs: [NSAttributedString.Key: Any] = [.font: RV.mono(11), .foregroundColor: RV.secondary]
                if let u = comps.url { attrs[.link] = u }
                out.append(RV.attributed("└ ", RV.mono(11), RV.dim))
                out.append(NSAttributedString(string: "\(p)\(c.line.map { ":\($0)" } ?? "")\n", attributes: attrs))
            }
            let para = NSMutableParagraphStyle()
            para.firstLineHeadIndent = 14; para.headIndent = 14; para.paragraphSpacing = 14
            out.append(NSAttributedString(string: MarkdownLite.strip(c.body) + "\n", attributes: [
                .font: RV.sans(UI.Font.base), .foregroundColor: RV.text, .paragraphStyle: para]))
        }
        return out
    }

    public func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let url = link as? URL, url.scheme == "moka-open",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return false }
        if let id = items.first(where: { $0.name == "comment" })?.value { showInChanges(itemID: "comment:\(id)") }
        return true
    }

    // MARK: Header and Discussion helpers

    /// "DESCRIPTION" over its content, for the Discussion tab.
    private func section(_ title: String, _ content: NSView) -> NSView {
        let box = NSView()
        box.translatesAutoresizingMaskIntoConstraints = false
        let caption = lineLabel(title.uppercased(), font: RV.sans(UI.Font.caption, .semibold), color: RV.secondary)
        content.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(caption); box.addSubview(content)
        NSLayoutConstraint.activate([
            caption.topAnchor.constraint(equalTo: box.topAnchor, constant: 10),
            caption.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 14),
            content.topAnchor.constraint(equalTo: caption.bottomAnchor, constant: 4),
            content.leadingAnchor.constraint(equalTo: box.leadingAnchor), content.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: box.bottomAnchor),
            box.heightAnchor.constraint(greaterThanOrEqualToConstant: 80),
        ])
        return box
    }

    /// The tags under the title: state, branches, author, checks and the forge's review decision.
    private func showMeta(_ s: PullRequestSummary) {
        var tags: [NSView] = []
        var words: [String] = []
        func tag(_ text: String, _ color: NSColor, filled: Bool = true, font: NSFont = RV.mono(10, bold: true)) {
            tags.append(TagView(text, color: color, filled: filled, font: font)); words.append(text)
        }
        tag(s.state.uppercased(), RV.stateColor(s.state))
        if s.isDraft { tag("DRAFT", RV.secondary) }
        tag("\(s.sourceBranch) → \(s.targetBranch)", RV.secondary, filled: false, font: RV.mono(11))
        tag("@\(s.author)", RV.secondary, filled: false, font: RV.mono(11))
        switch s.checksStatus {
        case "success": tag("● checks passed", RV.green, font: RV.mono(10))
        case "failure": tag("● checks failed", RV.red, font: RV.mono(10))
        case "pending": tag("● checks running", RV.yellow, font: RV.mono(10))
        default: break
        }
        switch s.reviewDecision {
        case "approved": tag("✓ approved", RV.green, font: RV.mono(10))
        case "changes_requested": tag("✗ changes requested", RV.red, font: RV.mono(10))
        case let r?: tag(r.replacingOccurrences(of: "_", with: " "), RV.secondary, font: RV.mono(10))
        case nil: break
        }
        metaRow.set(tags)
        metaText = words.joined(separator: "  ·  ")
    }

    /// Both sides of a changed file for the Changes tab, read from git at the merge base and the head.
    private func contents(of file: ReviewDiffFile) async -> (old: String, new: String)? {
        let base = currentBase, head = currentHead, root = worktree
        guard !base.isEmpty, !head.isEmpty else { return nil }
        func show(_ rev: String, _ path: String) async -> String? {
            guard let r = try? await Shell.run("git", ["show", "\(rev):\(path)"], cwd: root), r.succeeded else { return nil }
            return r.stdout
        }
        let old = file.isNew ? "" : await show(base, file.oldPath.isEmpty ? file.path : file.oldPath)
        let new = file.isDeleted ? "" : await show(head, file.path)
        guard let old, let new else { return nil }
        return (old, new)
    }

    /// Tab titles with counts: files changed and comments.
    private func updateTabTitles() {
        let files = diff?.files.count ?? stored?.stats.files
        tabs.setTitle(files.map { "Changes  \($0)" } ?? "Changes", at: 1)
        let comments = details?.comments.count ?? 0
        tabs.setTitle(comments > 0 ? "Discussion  \(comments)" : "Discussion", at: 2)
    }

    // MARK: Review

    /// The first entry of the model picker: whatever model the agent itself uses.
    static let agentDefaultModel = "Agent default"

    /// What the picker offers for a profile: the agent's own default, then the models it advertised.
    static func modelChoices(profileID: String) -> [String] {
        [agentDefaultModel] + AgentModelCatalog.advertised(profileID: profileID).map(\.value)
    }

    /// The model a picker entry stands for; nil is the agent's own default.
    static func resolvedModel(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (t.isEmpty || t == agentDefaultModel) ? nil : t
    }

    private var reviewProfile: AgentProfile? { settings.reviewAgentProfile }


    /// The agent the review picker preselects: the configured reviewer when it is installed, else the first installed
    /// agent, else the configured one anyway (the picker then shows it as not installed).
    static func preselectedReviewAgent(profiles: [AgentProfile], preferredID: String?,
                                       isInstalled: (AgentProfile) -> Bool) -> Int {
        let preferred = preferredID.flatMap { id in profiles.firstIndex { $0.id == id } }
        if let preferred, isInstalled(profiles[preferred]) { return preferred }
        return profiles.firstIndex(where: isInstalled) ?? preferred ?? 0
    }

    static func reviewMessage(agent: String, source: String, target: String) -> String {
        "\(agent) reviews \(source) → \(target) read-only, in a temporary worktree of its head revision. "
            + "Nothing is posted unless you post it."
    }

    /// Asks which agent and model the review should run with, then starts it. The configured reviewer and its
    /// default model are preselected; agents that are not installed are listed but cannot be picked.
    private func askRunReview() {
        guard let sel = selected, let key = selectedKey, runningTasks[key] == nil else { return }
        let profiles = settings.effectiveAgentProfiles
        guard !profiles.isEmpty else {
            showErrorMessage("No agent profile is configured.", "Add or enable an agent in Settings › Agents.")
            return
        }
        let installed = profiles.map(\.isInstalled)
        let configured = reviewProfile
        let installedIDs = Set(zip(profiles, installed).filter(\.1).map(\.0.id))
        let first = Self.preselectedReviewAgent(profiles: profiles, preferredID: configured?.id) { installedIDs.contains($0.id) }
        func initialModel(_ p: AgentProfile) -> String { p.id == configured?.id ? (settings.reviewModel ?? "") : "" }
        let form = FormPanel(title: "Run an AI review of #\(sel.number)?",
                             message: Self.reviewMessage(agent: profiles[first].name, source: sel.sourceBranch, target: sel.targetBranch),
                             fields: [.choice("Agent", items: profiles.map(\.name),
                                              images: profiles.enumerated().map { i, p in
                                                  AgentBadgeImage.image(for: p, diameter: 22, muted: !installed[i])
                                              },
                                              selected: first),
                                      .suggest("Model", initial: initialModel(profiles[first]), placeholder: Self.agentDefaultModel,
                                               suggestions: Self.modelChoices(profileID: profiles[first].id)),
                                      levelField()],
                             confirm: "Run Review")
        guard let agentPop = form.fieldViews.first as? FieldPopUpButton, form.fieldViews.count > 1,
              let modelBox = form.fieldViews[1] as? FieldSuggestBox else { return }
        agentPop.autoenablesItems = false
        for (i, p) in profiles.enumerated() where !installed[i] {
            guard let item = agentPop.item(at: i) else { continue }
            item.isEnabled = false
            item.toolTip = p.installHint.isEmpty ? "“\(p.command)” is not on your PATH" : p.installHint
            item.title = "\(p.name)  — not installed"
        }
        // An agent's models are only known once one of its sessions has connected: ask it while the panel is up.
        var discovery: Task<Void, Never>?
        let root = worktree
        func show(_ i: Int) {
            let p = profiles[i]
            form.setMessage(Self.reviewMessage(agent: p.name, source: sel.sourceBranch, target: sel.targetBranch))
            modelBox.suggestions = Self.modelChoices(profileID: p.id)
            discovery?.cancel()
            discovery = nil
            guard installed[i], AgentModelCatalog.advertised(profileID: p.id).isEmpty else { return }
            discovery = Task { @MainActor [weak modelBox, weak agentPop] in
                let choices = await AgentModelCatalog.discover(profile: p, cwd: root)
                guard !Task.isCancelled, let modelBox, agentPop?.indexOfSelectedItem == i, !choices.isEmpty else { return }
                modelBox.suggestions = [Self.agentDefaultModel] + choices.map(\.value)
            }
        }
        agentPop.onChange = { i in
            guard profiles.indices.contains(i) else { return }
            modelBox.stringValue = initialModel(profiles[i])
            show(i)
        }
        show(first)
        form.validate = { r in installed.indices.contains(r.index(0)) && installed[r.index(0)] }
        form.begin(for: window) { [weak self] r in
            discovery?.cancel()
            guard let r, profiles.indices.contains(r.index(0)) else { return }
            let levels = ReviewLevel.allCases
            let level = levels.indices.contains(r.index(2)) ? levels[r.index(2)] : nil
            self?.runReview(profile: profiles[r.index(0)], model: Self.resolvedModel(r[1]), level: level)
        }
    }

    /// The run form's pickiness choice, preselecting the project's level.
    func levelField() -> FormField {
        .choice("Pickiness", items: ReviewLevel.allCases.map(\.title),
                selected: ReviewLevel.allCases.firstIndex(of: reviewLevel) ?? 0)
    }

    /// Whether `review` may be posted: a Diff only review asks first.
    func mayPost(_ review: StoredReview) -> Bool {
        !review.isDiffOnly || confirmDiffOnlyPost()
    }

    /// Runs the review with `profile` and `model`; a nil model leaves the choice to the agent. Ignored when the agent
    /// does not advertise it.
    private func runReview(profile: AgentProfile, model: String?, level: ReviewLevel? = nil) {
        guard let be = backend, let sel = selected, let key = selectedKey else { return }
        guard runningTasks[key] == nil else { return }
        let engine = ReviewEngine(backend: be, projectRoot: worktree, projectID: projectID, profile: profile,
                                  model: model, store: store, toolsExecutable: toolsExecutable,
                                  level: level ?? reviewLevel, tickets: ticketSource,
                                  projectInstructions: projectInstructions)
        runningProgress[key] = model.map { "Starting the review with \($0)…" } ?? "Starting the review…"
        runningTasks[key] = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await engine.run(number: sel.number, summary: sel) { [self] progress in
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
        guard let r = FormPanel(title: "Edit the comment for \(finding.locationLabel)",
                                fields: [.longText(initial: finding.comment, height: 150)], confirm: "Save", width: 520).runModal() else { return }
        let edited = r.trimmed(0)
        guard !edited.isEmpty else { return }
        setFindingStatus(finding.id, .edited, comment: edited)
    }

    private func postSelected() {
        guard let be = backend, let stored, let sel = selected else { return }
        // One post at a time per request: a second click while the first is in flight would comment twice.
        guard !postingKeys.contains(stored.key), mayPost(stored) else { return }
        postingKeys.insert(stored.key)
        refreshReviewViews()
        let poster = ReviewPoster(backend: be)
        let token = selectionToken
        begin()
        Task { [weak self] in
            defer {
                self?.postingKeys.remove(stored.key)
                self?.end()
                self?.refreshReviewViews()
            }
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
        guard let r = FormPanel(title: "Comment on #\(s.number)", fields: [.longText(height: 140)], confirm: "Comment", width: 500).runModal()
        else { return }
        let text = r.trimmed(0)
        guard !text.isEmpty else { return }
        perform { try await be.comment(number: s.number, body: text) } then: { [weak self] in self?.loadDetails() }
    }

    @objc private func approve() {
        guard let be = backend, let s = selected else { return }
        perform { try await be.approve(number: s.number) } then: { [weak self] in self?.refresh(); self?.loadDetails() }
    }

    @objc private func merge() {
        guard let be = backend, let s = selected else { return }
        let form = FormPanel(title: "Merge #\(s.number)?",
                             message: "\(s.title)\n\(s.sourceBranch) → \(s.targetBranch)\n\nThis changes the remote repository.",
                             fields: [.choice("Merge method", items: MergeMethod.allCases.map { $0.rawValue.capitalized })], confirm: "Merge")
        guard let r = form.runModal() else { return }
        let method = MergeMethod.allCases[max(0, r.index(0))]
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

    /// Harness: start a review of the selected request with the configured default model.
    public func runReviewForAutomation() {
        guard let profile = reviewProfile else {
            showErrorMessage("No agent profile is configured.", "Add or enable an agent in Settings › Agents.")
            return
        }
        runReview(profile: profile, model: settings.reviewModel)
    }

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
