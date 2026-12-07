import AppKit
import IDEmCore
import IDEmGit

/// The Agents tool window: a grouped session list plus the selected session's transcript.
/// Side by side when wide, list above detail when narrow.
@MainActor public final class AgentsPanel: NSView, NSTableViewDataSource, NSTableViewDelegate, NSSplitViewDelegate, NSMenuDelegate,
                                              NSMenuItemValidation {
    public var onOpenFile: ((String, Int) -> Void)? { didSet { detail.onOpenFile = onOpenFile } }
    public var onOpenWorktree: ((String) -> Void)? { didSet { detail.onOpenWorktree = onOpenWorktree } }
    public var onReviewFile: ((UUID, PendingReviewFile) -> Void)?
    public var onActivate: ((AgentSessionRecord) -> Void)?
    private let hosted: Bool
    public var onNewSession: (() -> Void)?
    /// Runs `claude --resume <id>` in the IDEm terminal for a CLI session.
    public var onResumeExternal: ((ExternalSession) -> Void)? { didSet { detail.onResumeExternal = onResumeExternal } }
    /// A CLI session was selected (the host shows the conversation pane).
    public var onActivateExternal: ((ExternalSession) -> Void)?
    /// False when a host (the tool window dock) already shows the "Agents" title.
    public var showsTitle = true { didSet { applyTitleVisibility() } }
    public var onFinish: ((UUID) -> Void)? { didSet { detail.onFinish = onFinish } }
    public var onReview: ((UUID) -> Void)? { didSet { detail.onReview = onReview } }
    /// The agent profile an outside Claude Code session continues with inside IDEm.
    public var continueProfileID = "claude"
    /// The ids of the sessions that belong to a flow (the host knows them): records stored before `startedFrom`
    /// existed are placed by this, so existing flow sessions do not show up as started here.
    public var flowSessionIDs: (() -> Set<UUID>)? { didSet { refreshRows(force: true) } }
    /// An outside session was brought into IDEm (the host may want to refresh worktrees).
    public var onContinuedExternal: ((UUID) -> Void)?
    /// Whether the host lets the user finish (and delete) a session.
    public var canFinish: (UUID) -> Bool = { _ in true } { didSet { applyHostRules() } }
    /// Whether a workflow's run owns a workflow session (a step's, or its anchor): the run's Finish and delete own their
    /// branch and worktree, so the session has neither. A workflow session no run owns (its run was deleted) has both.
    /// Every workflow session is owned unless the host says otherwise.
    public var workflowSessionOwned: (UUID) -> Bool = { _ in true } { didSet { applyHostRules() } }
    /// Why the user cannot message a session now (the composer shows it instead of taking text), or nil. Re-read on
    /// every session change and on `refreshComposerLock()`.
    public var composerLock: (UUID) -> String? = { _ in nil } { didSet { applyHostRules() } }
    /// The user sent a message to a session from its composer.
    public var onSendMessage: ((UUID) -> Void)? { didSet { applyHostRules() } }

    public enum Filter: Int { case active, running, done, all }
    var filter: Filter = .active { didSet { if filter != oldValue { filterBar.select(filter.rawValue, notify: false); roast.tabs.select(filter.rawValue, notify: false); refreshRows(force: true) } } }
    /// Sessions started by a flow stay out of the list until the user asks for them: the list is for the sessions started here.
    public var showsFlowSessions = false {
        didSet { if showsFlowSessions != oldValue { applyFlowToggle(); refreshRows(force: true) } }
    }
    /// Sessions started by a workflow are listed while the Workflows plugin is on (the host says so).
    public var showsWorkflowSessions = false {
        didSet { if showsWorkflowSessions != oldValue { refreshRows(force: true) } }
    }

    private enum Row: Equatable {
        case project(String)
        /// Where the sessions below it came from: a flow's stage, or the Agents tool itself.
        case origin(SessionOrigin, Int)
        case header(String, Int)
        case file(UUID, PendingReviewFile)
        case session(AgentSessionRecord, PendingPermission?)
        case externalHeader(Int, Bool)
        case external(ExternalSession)
        func height(roast: Bool) -> CGFloat {
            switch self {
            case .project: return 36
            case .origin: return 30
            case .header: return 26
            case .externalHeader: return 30
            case .external: return 32
            case .file: return 24
            case .session(_, let p): return SessionRowView.height(roast: roast, approval: p != nil)
            }
        }
    }
    private struct PendingPermission: Equatable { var id: UUID; var allow: String?; var reject: String?; var title: String }

    private let manager: SessionManager
    private let settings: AppSettings
    let headerBox = ThemedView()
    let titleLabel = oneLineLabel(size: 13, weight: .semibold)
    let countsLabel = oneLineLabel(size: 11, color: .secondaryLabelColor)
    private var countsAfterTitle: NSLayoutConstraint!
    private var countsAtEdge: NSLayoutConstraint!
    let filterBar = FlatTabBar(titles: ["Active", "Running", "Done", "All"])
    var flowsButton: FlatButton!
    let table = NSTableView()
    let tableScroll = NSScrollView()
    let emptyLabel = NSTextField(wrappingLabelWithString: "")
    private let detail: SessionDetailView
    private var expandedIDs: Set<UUID> = []
    private let split = ThemedSplitView()
    let leftPane = ThemedView()
    private let rightPane = ThemedView()
    private var listWidthPref: NSLayoutConstraint!
    private var listHeightPref: NSLayoutConstraint!
    private var didPositionSplit = false
    private var rows: [Row] = []
    /// A session's place among the idle sessions of its group (most recent first); the roast card fades with it.
    private var idleIndex: [UUID: Int] = [:]
    private var rowsWereRoast = false
    /// The roast chrome (segmented tabs, bottom bar, roast empty state, heading title), built and styled in `AgentsPanel+Roast.swift`.
    let roast = AgentsRoastChrome()
    private var themeToken: NSObjectProtocol?
    private var selectedID: UUID?
    private var selectedExternalID: String?
    private var selectionRevision = 0
    private let scanner: ExternalSessionScanner?
    private var externalSessions: [ExternalSession] = []
    private var externalExpanded = false
    private var externalRefreshing = false
    private lazy var changeThrottle = SessionChangeThrottle { [weak self] id in self?.fire(id) }
    private var detachedWindows: [(window: NSWindow, view: SessionDetailView, closeToken: NSObjectProtocol)] = []
    private var presented: AnyObject?   // alert/sheet kept alive while shown
    private var ticker: Timer?
    private var observer: SessionManager.ObserverToken?

    public init(manager: SessionManager, settings: AppSettings, hosted: Bool = false, externalScanner: ExternalSessionScanner? = ExternalSessionScanner()) {
        self.hosted = hosted
        self.scanner = externalScanner
        self.manager = manager
        self.settings = settings
        detail = SessionDetailView(manager: manager, settings: settings)
        super.init(frame: NSRect(x: 0, y: 0, width: 400, height: 600))
        build()
        rowsWereRoast = IconCatalog.isRoast(for: table)   // heights are queried under the state in effect now
        applyRoastChrome()
        themeToken = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadIfRoastChanged() }
        }
        observer = manager.addObserver { [weak self] id in self?.changeThrottle.submit(id) }
        refreshRows(force: true)
        // Relative times ("2m") age without any session event.
        ticker = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshRows(force: true) }
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit {
        ticker?.invalidate()
        if let themeToken { NotificationCenter.default.removeObserver(themeToken) }
        MainActor.assumeIsolated {
            if let o = observer { manager.removeObserver(o) }
            for d in detachedWindows { NotificationCenter.default.removeObserver(d.closeToken) }
        }
    }

    /// Cards and plain rows have different heights, so a theme or appearance switch across the boundary reloads the table.
    private func reloadIfRoastChanged() {
        let isRoast = IconCatalog.isRoast(for: table)
        if isRoast { refreshRoastEmptyImage() }   // light <-> dark inside a roast swaps the enamel image
        guard isRoast != rowsWereRoast else { return }
        rowsWereRoast = isRoast
        applyRoastChrome()
        table.reloadData()
        syncSelection()
    }
    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); reloadIfRoastChanged() }

    // MARK: Test / host accessors

    /// The session whose detail is shown, if any.
    public var selectedSessionID: UUID? { selectedID }
    public var listPane: NSView { leftPane }
    public var detailPane: NSView { rightPane }
    var isSideBySide: Bool { split.isVertical }
    var headerText: String { countsLabel.stringValue }
    var sectionTitles: [String] {
        rows.compactMap {
            switch $0 {
            case .header(let t, _): return t
            case .externalHeader: return Self.externalTitle
            default: return nil
            }
        }
    }
    static let externalTitle = "Claude Code (outside IDEm)"
    var externalRowTitles: [String] { rows.compactMap { if case .external(let e) = $0 { return e.title }; return nil } }
    /// The origin sections in the list ("Direct sessions", "Flow sessions", "Workflow sessions"), in display order.
    var originTitles: [String] { rows.compactMap { if case .origin(let o, _) = $0 { return o.sectionTitle }; return nil } }
    var externalExpandedState: Bool { get { externalExpanded } set { externalExpanded = newValue; refreshRows(force: true) } }
    var selectedExternalSessionID: String? { selectedExternalID }
    public var detailView: SessionDetailView { detail }
    var externalSessionsForTesting: [ExternalSession] { externalSessions }
    var fileRowNames: [String] { rows.compactMap { if case .file(_, let f) = $0 { return (f.path as NSString).lastPathComponent }; return nil } }
    var projectRowTitles: [String] { rows.compactMap { if case .project(let n) = $0 { return n }; return nil } }
    func continueExternalSession(_ s: ExternalSession) async -> UUID? { await continueExternal(s) }
    /// The heights the table really lays its rows out with, top to bottom.
    var tableRowHeights: [CGFloat] { rows.indices.map { table.rect(ofRow: $0).height } }
    /// The session title of each table row (nil for headers and other rows), aligned with `tableRowHeights`.
    var rowTitlesInTableOrder: [String?] { rows.map { if case .session(let r, _) = $0 { return r.title }; return nil } }
    /// The live cell and row view of a session row, made on demand (the list may be scrolled).
    func sessionCellForTesting(_ title: String) -> SessionRowView? {
        guard let i = rowTitlesInTableOrder.firstIndex(of: title) else { return nil }
        return table.view(atColumn: 0, row: i, makeIfNecessary: true) as? SessionRowView
    }
    func pillRowForTesting(_ title: String) -> PillRowView? {
        guard let i = rowTitlesInTableOrder.firstIndex(of: title) else { return nil }
        return table.rowView(atRow: i, makeIfNecessary: true) as? PillRowView
    }
    var listIsEmpty: Bool { rows.isEmpty }
    var selectedTableRowForTesting: Int { table.selectedRow }
    /// The attributed text of a status group's header row (live cell, made on demand).
    func groupHeaderForTesting(_ title: String) -> NSAttributedString? {
        guard let i = rows.firstIndex(where: { if case .header(let t, _) = $0 { return t == title }; return false }),
              let cell = table.view(atColumn: 0, row: i, makeIfNecessary: true) else { return nil }
        return (cell.subviews.first { $0 is NSTextField } as? NSTextField)?.attributedStringValue
    }
    func refreshForTesting() { refreshRows(force: true) }
    var idleIndexForTesting: [UUID: Int] { idleIndex }
    var rowTitles: [String] { rows.compactMap { if case .session(let r, _) = $0 { return r.title }; return nil } }

    private func applyTitleVisibility() {
        guard countsAfterTitle != nil else { return }
        titleLabel.isHidden = !showsTitle
        countsAfterTitle.isActive = showsTitle
        countsAtEdge.isActive = !showsTitle
    }

    /// The toggle reads as pressed while flow sessions are listed.
    private func applyFlowToggle() {
        guard flowsButton != nil else { return }
        flowsButton.style = showsFlowSessions ? .primary : .secondary
        flowsButton.toolTip = showsFlowSessions ? "Hide sessions started by flows" : "Show sessions started by flows"
        applyRoastFlowToggle()
    }

    // MARK: Build

    private func build() {
        headerBox.fill = { $0.panel }
        titleLabel.stringValue = "Agents"
        let plus = ToolbarIconButton(symbol: "plus", tip: "New Agent Session", target: self, action: #selector(newSession))
        flowsButton = FlatButton(title: "Flows", style: .secondary, size: .small, target: self, action: #selector(toggleFlowSessions))
        applyFlowToggle()
        for v in [titleLabel, countsLabel, flowsButton, plus] as [NSView] { headerBox.addSubview(v) }
        roast.plus = plus
        filterBar.onSelect = { [weak self] i in self?.filter = Filter(rawValue: i) ?? .active }
        filterBar.select(filter.rawValue, notify: false)
        filterBar.translatesAutoresizingMaskIntoConstraints = false
        headerBox.translatesAutoresizingMaskIntoConstraints = false
        buildRoastChrome()
        roast.countsPlainTrailing = countsLabel.trailingAnchor.constraint(lessThanOrEqualTo: flowsButton.leadingAnchor, constant: -6)

        let col = NSTableColumn(identifier: .init("session"))
        col.resizingMask = .autoresizingMask
        table.addTableColumn(col)
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        table.floatsGroupRows = false
        table.allowsEmptySelection = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        UIStyle.styleTable(table)
        table.intercellSpacing = NSSize(width: 0, height: 0)
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        tableScroll.documentView = table
        tableScroll.hasVerticalScroller = true
        tableScroll.drawsBackground = false
        tableScroll.autohidesScrollers = true
        tableScroll.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.stringValue = "No agent sessions yet.\nClick + to start one."
        emptyLabel.alignment = .center
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.font = UI.Font.ui(UI.Font.body)
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        leftPane.fill = { $0.panel }
        for v in [headerBox, tableScroll, emptyLabel] as [NSView] { leftPane.addSubview(v) }
        NSLayoutConstraint.activate([
            headerBox.leadingAnchor.constraint(equalTo: leftPane.leadingAnchor), headerBox.trailingAnchor.constraint(equalTo: leftPane.trailingAnchor),
            headerBox.topAnchor.constraint(equalTo: leftPane.topAnchor), roast.headerHeight,
            titleLabel.leadingAnchor.constraint(equalTo: headerBox.leadingAnchor, constant: 14), titleLabel.centerYAnchor.constraint(equalTo: headerBox.centerYAnchor),
            countsLabel.centerYAnchor.constraint(equalTo: headerBox.centerYAnchor),
            roast.countsPlainTrailing,
            flowsButton.trailingAnchor.constraint(equalTo: plus.leadingAnchor, constant: -4), flowsButton.centerYAnchor.constraint(equalTo: headerBox.centerYAnchor),
            plus.trailingAnchor.constraint(equalTo: headerBox.trailingAnchor, constant: -8), plus.centerYAnchor.constraint(equalTo: headerBox.centerYAnchor),
            tableScroll.leadingAnchor.constraint(equalTo: leftPane.leadingAnchor), tableScroll.trailingAnchor.constraint(equalTo: leftPane.trailingAnchor),
            tableScroll.topAnchor.constraint(equalTo: roast.tabsHost.bottomAnchor, constant: 2), tableScroll.bottomAnchor.constraint(equalTo: roast.bottomBar.topAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: tableScroll.centerXAnchor), emptyLabel.centerYAnchor.constraint(equalTo: tableScroll.centerYAnchor),
            emptyLabel.widthAnchor.constraint(lessThanOrEqualTo: tableScroll.widthAnchor, constant: -24),
        ])
        countsAfterTitle = countsLabel.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 8)
        countsAtEdge = countsLabel.leadingAnchor.constraint(equalTo: headerBox.leadingAnchor, constant: 14)
        applyTitleVisibility()
        titleLabel.setContentCompressionResistancePriority(.init(900), for: .horizontal)
        titleLabel.setContentHuggingPriority(.init(900), for: .horizontal)

        rightPane.fill = { $0.editor }
        detail.translatesAutoresizingMaskIntoConstraints = false
        rightPane.addSubview(detail)
        NSLayoutConstraint.activate([
            detail.leadingAnchor.constraint(equalTo: rightPane.leadingAnchor), detail.trailingAnchor.constraint(equalTo: rightPane.trailingAnchor),
            detail.topAnchor.constraint(equalTo: rightPane.topAnchor), detail.bottomAnchor.constraint(equalTo: rightPane.bottomAnchor),
        ])
        detail.onOpenFile = onOpenFile
        detail.onOpenInWindow = { [weak self] id in self?.openInWindow(id) }
        applyHostRules()
        detail.onContinueExternal = { [weak self] s in Task { @MainActor in _ = await self?.continueExternal(s) } }
        for st in [leftPane, rightPane] as [NSView] {
            st.translatesAutoresizingMaskIntoConstraints = false
            st.setContentHuggingPriority(.defaultLow, for: .horizontal); st.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            st.setContentHuggingPriority(.defaultLow, for: .vertical); st.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        }

        if hosted {
            table.target = self
            table.action = #selector(activateClickedRow)
            return
        }
        split.isVertical = true
        split.delegate = self
        split.translatesAutoresizingMaskIntoConstraints = false
        split.addArrangedSubview(leftPane)
        split.addArrangedSubview(rightPane)
        split.setHoldingPriority(.init(260), forSubviewAt: 0)
        split.setHoldingPriority(.init(240), forSubviewAt: 1)
        addSubview(split)
        listWidthPref = leftPane.widthAnchor.constraint(equalToConstant: 320); listWidthPref.priority = .init(400)
        listHeightPref = leftPane.heightAnchor.constraint(equalToConstant: 260); listHeightPref.priority = .init(400)
        NSLayoutConstraint.activate([
            split.leadingAnchor.constraint(equalTo: leadingAnchor), split.trailingAnchor.constraint(equalTo: trailingAnchor),
            split.topAnchor.constraint(equalTo: topAnchor), split.bottomAnchor.constraint(equalTo: bottomAnchor),
            listWidthPref,
        ])
    }

    public override func layout() {
        super.layout()
        guard !hosted else { return }
        let wantVertical = bounds.width >= 760
        guard bounds.width > 0, bounds.height > 0, split.isVertical != wantVertical || !didPositionSplit else { return }
        didPositionSplit = true
        split.isVertical = wantVertical
        listWidthPref.isActive = wantVertical
        listHeightPref.constant = max(160, min(300, bounds.height * 0.35))
        listHeightPref.isActive = !wantVertical
        split.adjustSubviews()
        let target = wantVertical ? listWidthPref.constant : listHeightPref.constant
        DispatchQueue.main.async { [weak self] in self?.split.setPosition(target, ofDividerAt: 0) }
    }

    public func splitViewDidResizeSubviews(_ notification: Notification) {
        guard NSEvent.pressedMouseButtons != 0 else { return }
        if split.isVertical, leftPane.frame.width > 150 { listWidthPref.constant = leftPane.frame.width }
        if !split.isVertical, leftPane.frame.height > 100 { listHeightPref.constant = leftPane.frame.height }
    }
    public func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt i: Int) -> CGFloat { splitView.isVertical ? 220 : 120 }
    public func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt i: Int) -> CGFloat {
        splitView.isVertical ? splitView.bounds.width - 320 : splitView.bounds.height - 260
    }

    // MARK: Selection

    public func select(_ id: UUID, focusComposer: Bool = false) {
        guard let record = manager.sessions.first(where: { $0.id == id }) else { return }
        if source(of: record, flowIDs: flowSessionIDs?() ?? []) == .flow { showsFlowSessions = true }   // a session that is not listed cannot be the selection
        if filter == .active, manager.sessions.first(where: { $0.id == id })?.status == .done { filter = .all }
        if filter == .running, manager.sessions.first(where: { $0.id == id })?.status.isActive != true { filter = .all }
        if filter == .done, manager.sessions.first(where: { $0.id == id })?.status != .done { filter = .all }
        selectedID = id
        selectedExternalID = nil
        selectionRevision += 1
        manager.markRead(id)
        detail.show(id)
        onActivate?(record)
        if focusComposer { detail.window?.makeFirstResponder(detail.composerView) }
        refreshRows(force: true)
    }

    @objc func newSession() { onNewSession?() }
    @objc func toggleFlowSessions() { showsFlowSessions.toggle() }

    /// The host's state behind `composerLock` changed (a workflow run paused or resumed): the open conversations
    /// re-read it.
    public func refreshComposerLock() {
        detail.refreshComposerLock()
        for d in detachedWindows { d.view.refreshComposerLock() }
    }

    /// Hands the host's rules to the conversation views, the panel's and the detached windows'.
    private func applyHostRules() {
        for view in [detail] + detachedWindows.map(\.view) {
            configure(view)
            view.refresh()
        }
    }

    private func configure(_ view: SessionDetailView) {
        view.canFinish = canFinish
        view.workflowSessionOwned = workflowSessionOwned
        view.composerLock = composerLock
        view.onSend = onSendMessage
    }

    /// Finish and Delete: not for the sessions a workflow's run owns, nor for those the host withholds.
    private func allowsFinishAndDelete(_ r: AgentSessionRecord) -> Bool {
        SessionDetailView.allowsFinishAndDelete(r, canFinish, workflowSessionOwned)
    }

    /// Where a session came from: what it stored, or the flow's session ids for records from before `startedFrom` existed.
    private func source(of r: AgentSessionRecord, flowIDs: Set<UUID>) -> SessionOrigin {
        r.startedFrom ?? (flowIDs.contains(r.id) ? .flow : .agents)
    }

    // MARK: Updates (throttled to 20 Hz per session)

    private func fire(_ id: UUID) {
        if !manager.sessions.contains(where: { $0.id == id }) { changeThrottle.cancel(id) }
        if id == selectedID { manager.markRead(id) }   // activity while visible is not "unread"
        refreshRows(force: false)
        if id == selectedID {
            if manager.sessions.contains(where: { $0.id == id }) { detail.refresh() } else { selectedID = nil; detail.show(nil) }
        }
        for d in detachedWindows where d.view.sessionID == id { d.view.refresh() }
    }

    private func pending(_ r: AgentSessionRecord) -> PendingPermission? {
        guard r.status == .needsApproval else { return nil }
        for item in manager.transcript(r.id).items.reversed() {
            if case .permission(let id, let req, nil) = item {
                // Without a tool title the user cannot know what they would approve: no shortcut buttons, the transcript card only.
                guard let title = SessionFormat.permissionTitle(req.toolCall.title) else { return nil }
                return PendingPermission(id: id, allow: PermissionOption.preferred(in: req.options, allow: true),
                                         reject: PermissionOption.preferred(in: req.options, allow: false), title: title)
            }
        }
        return nil
    }

    private func buildRows() -> [Row] {
        let groups: [(String, [SessionStatus])] = [
            ("Needs you", [.needsApproval, .needsInput]), ("Working", [.starting, .working]),
            ("Ready for review", [.doneUnreviewed]), ("Idle", [.idle]), ("Failed", [.failed]), ("Done", [.done]),
        ]
        var out: [Row] = []
        idleIndex = [:]
        var projectAdded = false
        let flowIDs = flowSessionIDs?() ?? []
        // The sessions started here come first; a flow's stages follow only when the toggle asks for them.
        let origins = SessionOrigin.allCases.sorted(by: { $0.sectionOrder < $1.sectionOrder })
            .filter { (showsFlowSessions || $0 != .flow) && (showsWorkflowSessions || $0 != .workflow) }
        for origin in origins {
            var section: [Row] = []
            var count = 0
            for (title, statuses) in groups {
                switch filter {
                case .active: if title == "Done" { continue }
                case .running: if !statuses.contains(where: \.isActive) { continue }
                case .done: if title != "Done" { continue }
                case .all: break
                }
                let recs = manager.sessions.filter { source(of: $0, flowIDs: flowIDs) == origin && statuses.contains($0.status) }
                    .sorted { $0.lastActivity > $1.lastActivity }
                if recs.isEmpty { continue }
                section.append(.header(title, recs.count))
                for (i, record) in recs.enumerated() {
                    if title == "Idle" { idleIndex[record.id] = i }
                    section.append(.session(record, pending(record)))
                    count += 1
                    guard expandedIDs.contains(record.id) else { continue }
                    let files = manager.pendingFiles(record.id)
                    section.append(contentsOf: (files.filter(\.isLastTurn) + files.filter { !$0.isLastTurn }).map { .file(record.id, $0) })
                }
            }
            guard count > 0 else { continue }
            if !projectAdded { out.append(.project((manager.projectRootPath as NSString).lastPathComponent)); projectAdded = true }
            out.append(.origin(origin, count))
            out.append(contentsOf: section)
        }
        if !externalSessions.isEmpty {
            out.append(.externalHeader(externalSessions.count, externalExpanded))
            if externalExpanded { out.append(contentsOf: externalSessions.map { .external($0) }) }
        }
        return out
    }

    // MARK: Claude Code sessions that ran outside IDEm

    /// Re-scans in the background; cheap because summaries are cached by file mtime.
    public func refreshExternalInBackground() { Task { @MainActor in await refreshExternal() } }

    public func refreshExternal() async {
        guard let scanner, settings.isEnabled(.agents), !externalRefreshing else {
            if scanner == nil || !settings.isEnabled(.agents) { applyExternal([]) }
            return
        }
        externalRefreshing = true
        defer { externalRefreshing = false }
        let root = manager.projectRootPath
        var paths: [String] = []
        if let repo = await GitRepository.discover(path: root), let wts = try? await repo.worktrees() { paths = wts.map(\.path) }
        let found = await Task.detached(priority: .utility) { scanner.scan(projectRoot: root, worktrees: paths) }.value
        let own = Set(manager.sessions.compactMap(\.agentSessionID))
        applyExternal(found.filter { !own.contains($0.id) })
    }

    private func applyExternal(_ list: [ExternalSession]) {
        guard list != externalSessions else { return }
        externalSessions = list
        if let id = selectedExternalID, !list.contains(where: { $0.id == id }) {
            selectedExternalID = nil
            selectionRevision += 1
            detail.show(nil)
        }
        refreshRows(force: true)
    }

    /// Brings an outside session into IDEm: an in-place session seeded with its transcript, resumed through `session/load`.
    private func continueExternal(_ s: ExternalSession) async -> UUID? {
        guard manager.profile(continueProfileID) != nil else {
            let a = NSAlert()
            a.messageText = "Claude Code is not configured"
            a.informativeText = "Add the \"\(continueProfileID)\" agent profile in Settings to continue this session in IDEm, or resume it in the terminal."
            present(a) { _ in }
            return nil
        }
        let revision = selectionRevision
        let events = await Task.detached(priority: .userInitiated) { [scanner] in scanner?.events(for: s) ?? [] }.value
        guard selectionRevision == revision else { return nil }
        do {
            let id = try await manager.adoptExternal(s, events: events, profileID: continueProfileID)
            if selectionRevision == revision {
                externalSessions.removeAll { $0.id == s.id }
                select(id)
            } else {
                applyExternal(externalSessions.filter { $0.id != s.id })
            }
            onContinuedExternal?(id)
            Task { @MainActor [manager] in try? await manager.resume(id) }
            return id
        } catch {
            if selectionRevision == revision { present(NSAlert(error: error)) { _ in } }
            return nil
        }
    }

    @discardableResult
    func selectExternal(_ s: ExternalSession) -> Task<Void, Never> {
        selectedID = nil
        selectedExternalID = s.id
        selectionRevision += 1
        let revision = selectionRevision
        detail.showExternal(s, items: [])
        onActivateExternal?(s)
        refreshRows(force: true)
        let load = Task.detached(priority: .userInitiated) { [scanner] in
            var transcript = Transcript()
            for event in scanner?.events(for: s) ?? [] { transcript.apply(event) }
            return transcript.items
        }
        return Task { @MainActor [weak self] in
            let items = await load.value
            guard let self, self.selectionRevision == revision else { return }
            self.detail.showExternal(s, items: items)
        }
    }

    private func refreshRows(force: Bool) {
        reloadIfRoastChanged()   // a missed theme/appearance change must not leave stale row heights
        let c = manager.counts
        var parts: [String] = []
        if c.working > 0 { parts.append("\(c.working) working") }
        if c.needsUser > 0 { parts.append("\(c.needsUser) need you") }
        countsLabel.stringValue = parts.joined(separator: " · ")

        let new = buildRows()
        updateEmptyState(isEmpty: new.isEmpty)
        if new == rows, !force { return }
        let sameShape = new.count == rows.count && zip(new, rows).allSatisfy { a, b in
            switch (a, b) {
            case (.project(let x), .project(let y)): return x == y
            case (.origin(let x, _), .origin(let y, _)): return x == y
            case (.file(let x, let f), .file(let y, let g)): return x == y && f.path == g.path
            case (.header(let x, _), .header(let y, _)): return x == y
            case (.session(let x, let p), .session(let y, let q)): return x.id == y.id && (p != nil) == (q != nil)
            case (.externalHeader, .externalHeader): return true
            case (.external(let x), .external(let y)): return x.id == y.id
            default: return false
            }
        }
        let old = rows
        rows = new
        if sameShape {
            let changed = IndexSet(new.indices.filter { new[$0] != old[$0] || force })
            if !changed.isEmpty { table.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integer: 0)) }
        } else {
            table.reloadData()
        }
        syncSelection()
    }
    /// Puts the table's selection back on the selected session after a reload.
    private func syncSelection() {
        if let id = selectedExternalID, let i = rows.firstIndex(where: { if case .external(let e) = $0 { return e.id == id }; return false }) {
            if table.selectedRow != i { suppressSelection = true; table.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false); suppressSelection = false }
        } else if let id = selectedID, let i = rows.firstIndex(where: { if case .session(let r, _) = $0 { return r.id == id }; return false }) {
            if table.selectedRow != i { suppressSelection = true; table.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false); suppressSelection = false }
        } else if table.selectedRow >= 0 {
            suppressSelection = true; table.deselectAll(nil); suppressSelection = false
        }
    }
    private var suppressSelection = false

    // MARK: Table

    public func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    public func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { rows[row].height(roast: IconCatalog.isRoast(for: table)) }
    public func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { if case .header = rows[row] { return true }; return false }
    public func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        switch rows[row] {
        case .session, .external, .externalHeader: return true
        default: return false
        }
    }
    public func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        switch rows[row] {
        case .header, .project, .origin, .file: return NSTableRowView()
        default: return PillRowView()
        }
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .project(let name):
            return projectCell(name)
        case .origin(let origin, let n):
            return originCell(origin, count: n)
        case .header(let title, let n):
            return groupCell(title: title, count: n)
        case .externalHeader(let n, let open):
            let l = oneLineLabel(size: 11, weight: .semibold, color: .secondaryLabelColor)
            if IconCatalog.isRoast(for: table) { l.attributedStringValue = roastHeader("\(open ? "▾" : "▸") \(Self.externalTitle)", count: n) } else { l.stringValue = "\(open ? "▾" : "▸") \(Self.externalTitle.uppercased())  \(n)" }
            let v = NSView()
            v.addSubview(l)
            NSLayoutConstraint.activate([
                l.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 18), l.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -10),
                l.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            ])
            return v
        case .external(let e):
            return externalCell(e)
        case .file(_, let file):
            let button = NSButton(title: file.path, target: self, action: #selector(openReviewFile(_:)))
            button.isBordered = false
            button.alignment = .left
            button.imagePosition = .imageLeading
            button.image = FileIcons.icon(for: file.path, size: 15)
            button.imageHugsTitle = true
            button.font = UI.Font.ui(UI.Font.base)
            button.cell?.lineBreakMode = .byTruncatingMiddle
            button.attributedTitle = FileChangeStyle.attributed(path: (file.path as NSString).lastPathComponent, oldPath: nil, kind: file.change.kind, font: UI.Font.ui(UI.Font.base))
            button.toolTip = file.path
            return childCell(button, inset: 52)
        case .session(let r, let p):
            let v = (tableView.makeView(withIdentifier: .init("row"), owner: nil) as? SessionRowView) ?? {
                let n = SessionRowView(); n.identifier = .init("row"); return n
            }()
            let profile = manager.profile(r.profileID) ?? AgentProfile.builtIns.first { $0.id == r.profileID }
            let hasFiles = !manager.pendingFiles(r.id).isEmpty
            v.configure(r, agentName: profile?.name ?? r.profileID, iconName: profile?.icon ?? "sparkles",
                        permission: p.map { ($0.id, $0.allow, $0.reject, $0.title) },
                        expandable: hasFiles, expanded: expandedIDs.contains(r.id), showsCost: manager.sessions.contains { $0.costUSD != nil },
                        flowStep: source(of: r, flowIDs: flowSessionIDs?() ?? []) == .flow ? "flow" : nil,
                        idleIndex: idleIndex[r.id])
            v.onToggle = { [weak self] in
                guard let self else { return }
                if self.expandedIDs.contains(r.id) { self.expandedIDs.remove(r.id) } else { self.expandedIDs.insert(r.id) }
                self.refreshRows(force: true)
            }
            v.onAnswer = { [weak self] pid, opt in
                self?.manager.answer(r.id, permission: pid, optionId: opt)
            }
            return v
        }
    }

    /// Project heading, dim like a sidebar section ("storefront  ⊕").
    private func projectCell(_ name: String) -> NSView {
        let isRoast = IconCatalog.isRoast(for: table)
        let label = oneLineLabel(size: UI.Font.body, weight: .semibold, color: TX.secondary)
        label.stringValue = name
        if isRoast { label.font = UI.Font.ui(13, .semibold); label.textColor = TX.text }
        let plus: NSButton = isRoast ? roastProjectPlus() : ToolbarIconButton(symbol: "plus.circle", tip: "New Agent Session", target: self, action: #selector(newSession))
        let v = NSView()
        v.addSubview(label); v.addSubview(plus)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 18), label.centerYAnchor.constraint(equalTo: v.centerYAnchor, constant: 2),
            label.trailingAnchor.constraint(lessThanOrEqualTo: plus.leadingAnchor, constant: -6),
            plus.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -10), plus.centerYAnchor.constraint(equalTo: label.centerYAnchor),
        ])
        return v
    }

    /// Status group: small caps-ish caption with its count.
    private func groupCell(title: String, count: Int) -> NSView {
        let l = oneLineLabel(size: UI.Font.caption)
        let s = NSMutableAttributedString(string: title, attributes: [.font: UI.Font.ui(UI.Font.caption, .medium), .foregroundColor: TX.dim])
        s.append(NSAttributedString(string: "  \(count)", attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: UI.Font.caption, weight: .regular), .foregroundColor: TX.dim]))
        if IconCatalog.isRoast(for: table) { s.setAttributedString(roastHeader(title, count: count)) }
        l.attributedStringValue = s
        let v = NSView()
        v.addSubview(l)
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 18), l.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -10),
            l.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: -4),
        ])
        return v
    }

    /// Where the sessions below came from: the Flows or Agents symbol, the caption in caps and the session count.
    private func originCell(_ origin: SessionOrigin, count: Int) -> NSView {
        let icon = NSImageView(image: SessionFormat.symbol(origin.sectionSymbol) ?? NSImage())
        icon.contentTintColor = .secondaryLabelColor
        icon.translatesAutoresizingMaskIntoConstraints = false
        let l = oneLineLabel(size: 11, weight: .semibold, color: .secondaryLabelColor)
        if IconCatalog.isRoast(for: table) { l.attributedStringValue = roastHeader(origin.sectionTitle, count: count) } else { l.stringValue = "\(origin.sectionTitle.uppercased())  \(count)" }
        let v = NSView()
        v.toolTip = origin.sectionHint
        v.addSubview(icon); v.addSubview(l)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 18), icon.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 14),
            l.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6), l.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -10),
            l.centerYAnchor.constraint(equalTo: v.centerYAnchor),
        ])
        return v
    }

    private func externalCell(_ e: ExternalSession) -> NSView {
        let icon = NSImageView(image: SessionFormat.symbol("terminal") ?? NSImage())
        icon.contentTintColor = .secondaryLabelColor
        icon.translatesAutoresizingMaskIntoConstraints = false
        let title = oneLineLabel(size: 13)
        title.stringValue = e.title
        let rel = SessionFormat.relative(e.lastActivity)
        let age = oneLineLabel(size: 12, color: TX.dim)
        age.stringValue = rel == "now" ? rel : rel + " ago"
        age.alignment = .right
        age.setContentHuggingPriority(.required, for: .horizontal)
        age.setContentCompressionResistancePriority(.required, for: .horizontal)
        let v = NSView()
        v.toolTip = "Ran in Claude Code CLI\n\(e.cwd)" + (e.branch.map { "\nBranch: \($0)" } ?? "")
        v.addSubview(icon); v.addSubview(title); v.addSubview(age)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 36), icon.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8), title.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            title.trailingAnchor.constraint(lessThanOrEqualTo: age.leadingAnchor, constant: -8),
            age.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -12), age.centerYAnchor.constraint(equalTo: v.centerYAnchor),
        ])
        return v
    }

    private func childCell(_ content: NSView, inset: CGFloat) -> NSView {
        let cell = NSTableCellView()
        content.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: inset),
            content.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8),
            content.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    @objc private func openReviewFile(_ sender: NSButton) {
        let i = table.row(for: sender)
        guard rows.indices.contains(i), case .file(let id, let file) = rows[i] else { return }
        onReviewFile?(id, file)
    }

    @objc private func activateClickedRow() {
        let i = table.clickedRow
        if rows.indices.contains(i), case .session(let r, _) = rows[i], selectedID == r.id { onActivate?(r) }
    }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        guard !suppressSelection else { return }
        let i = table.selectedRow
        guard i >= 0 else { return }
        switch rows[i] {
        case .session(let r, _): select(r.id)
        case .external(let e): selectExternal(e)
        case .externalHeader:
            externalExpanded.toggle()
            refreshRows(force: true)
        default: break
        }
    }

    // MARK: Context menu

    private var menuSession: AgentSessionRecord? {
        let i = table.clickedRow
        guard i >= 0, i < rows.count, case .session(let r, _) = rows[i] else { return nil }
        return manager.sessions.first { $0.id == r.id }
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let ci = table.clickedRow
        if rows.indices.contains(ci), case .external(let e) = rows[ci] {
            for (title, sel) in [("Continue in IDEm", #selector(menuContinueExternal(_:))), ("Resume in Terminal", #selector(menuResumeExternal(_:)))] {
                let it = NSMenuItem(title: title, action: sel, keyEquivalent: "")
                it.target = self; it.representedObject = e.id
                menu.addItem(it)
            }
            return
        }
        guard let r = menuSession else { return }
        addSessionItems(for: r, to: menu)
    }

    private func addSessionItems(for r: AgentSessionRecord, to menu: NSMenu) {
        func add(_ title: String, _ sel: Selector, enabled: Bool = true) {
            let it = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            it.target = self; it.isEnabled = enabled; it.representedObject = r.id
            menu.addItem(it)
        }
        add("Open", #selector(menuOpen(_:)))
        add("Rename…", #selector(menuRename(_:)))
        menu.addItem(.separator())
        add("Open Worktree", #selector(menuOpenWorktree(_:)), enabled: !r.worktreeRemoved)
        add("Reveal in Finder", #selector(menuReveal(_:)), enabled: !r.worktreeRemoved)
        menu.addItem(.separator())
        add("Stop", #selector(menuStop(_:)), enabled: r.status.isActive)
        add("Mark as Done", #selector(menuDone(_:)), enabled: r.status != .done)
        guard allowsFinishAndDelete(r) else { return }
        add("Finish…", #selector(menuFinish(_:)), enabled: !r.worktreeRemoved)
        menu.addItem(.separator())
        add("Delete", #selector(menuDelete(_:)))
    }

    /// The titles of a session's context menu (tests).
    func contextMenuTitles(for id: UUID) -> [String] {
        guard let r = manager.sessions.first(where: { $0.id == id }) else { return [] }
        let menu = NSMenu()
        addSessionItems(for: r, to: menu)
        return menu.items.filter { !$0.isSeparatorItem }.map(\.title)
    }

    /// Refuses Finish and Delete for a session that does not allow them, however the item came to be; every other
    /// item stays enabled, as without validation.
    public func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let action = item.action, [#selector(menuFinish(_:)), #selector(menuDelete(_:))].contains(action) else { return true }
        return rec(item).map(allowsFinishAndDelete) ?? false
    }

    private func external(_ s: Any?) -> ExternalSession? {
        (s as? NSMenuItem).flatMap { $0.representedObject as? String }.flatMap { id in externalSessions.first { $0.id == id } }
    }
    @objc private func menuContinueExternal(_ s: Any?) { if let e = external(s) { Task { @MainActor in _ = await continueExternal(e) } } }
    @objc private func menuResumeExternal(_ s: Any?) { if let e = external(s) { onResumeExternal?(e) } }

    private func id(_ s: Any?) -> UUID? { (s as? NSMenuItem)?.representedObject as? UUID }
    private func rec(_ s: Any?) -> AgentSessionRecord? { id(s).flatMap { i in manager.sessions.first { $0.id == i } } }

    @objc private func menuOpen(_ s: Any?) { if let i = id(s) { select(i) } }
    @objc private func menuOpenWorktree(_ s: Any?) { if let r = rec(s) { onOpenWorktree?(r.worktreePath) } }
    @objc private func menuReveal(_ s: Any?) {
        if let r = rec(s) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: r.worktreePath)]) }
    }
    @objc private func menuStop(_ s: Any?) { if let i = id(s) { manager.stop(i) } }
    @objc private func menuDone(_ s: Any?) { if let i = id(s) { manager.markDone(i) } }
    @objc private func menuFinish(_ s: Any?) { if let r = rec(s), allowsFinishAndDelete(r) { onFinish?(r.id) } }

    @objc private func menuRename(_ s: Any?) {
        guard let r = rec(s) else { return }
        let form = FormPanel(title: "Rename session", fields: [.text("Name", initial: r.title)], confirm: "Rename")
        form.begin(for: window) { [weak self] result in
            if let result { self?.manager.rename(r.id, to: result[0]) }
        }
    }

    static func deleteMessage(branch: String, inPlace: Bool) -> String {
        inPlace
            ? "Only the session record is removed. The project folder, its files and the branch \(branch) are kept as they are."
            : "Its worktree and branch \(branch) will be removed, including uncommitted changes."
    }

    @objc private func menuDelete(_ s: Any?) {
        guard let r = rec(s), allowsFinishAndDelete(r) else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete session “\(r.title)”?"
        alert.informativeText = Self.deleteMessage(branch: r.branch, inPlace: manager.isInPlace(r))
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        present(alert) { [weak self] resp in
            guard resp == .alertFirstButtonReturn, let self else { return }
            Task { @MainActor in
                do {
                    let warnings = try await self.manager.delete(r.id, removeWorktree: true)
                    if !warnings.isEmpty {
                        let w = NSAlert()
                        w.messageText = "Session deleted with warnings"
                        w.informativeText = warnings.joined(separator: "\n")
                        self.present(w) { _ in }
                    }
                } catch {
                    let e = NSAlert(error: error)
                    self.present(e) { _ in }
                }
            }
        }
    }

    /// Shows an alert as a sheet (or modally without a window), retaining it until it is dismissed.
    private func present(_ alert: NSAlert, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        presented = alert
        if let w = window {
            alert.beginSheetModal(for: w) { [weak self] r in self?.presented = nil; completion(r) }
        } else {
            let r = alert.runModal(); presented = nil; completion(r)
        }
    }

    // MARK: Detached window

    private func openInWindow(_ id: UUID) {
        guard let rec = manager.sessions.first(where: { $0.id == id }) else { return }
        let view = SessionDetailView(manager: manager, settings: settings)
        view.onOpenFile = onOpenFile; view.onOpenWorktree = onOpenWorktree; view.onFinish = onFinish; view.onReview = onReview
        configure(view)
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 720), styleMask: [.titled, .closable, .resizable, .miniaturizable],
                         backing: .buffered, defer: false)
        w.title = rec.title
        w.isReleasedWhenClosed = false
        w.contentView = view
        view.show(id)
        let token = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self, weak w] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                for d in self.detachedWindows where d.window === w { NotificationCenter.default.removeObserver(d.closeToken) }
                self.detachedWindows.removeAll { $0.window === w }
            }
        }
        detachedWindows.append((w, view, token))
        w.center()
        w.makeKeyAndOrderFront(nil)
    }
}

/// How the list tells the two kinds of session apart.
extension SessionOrigin {
    /// Direct sessions first: the list is for the ones the user drives, a flow's stages and a workflow's steps follow.
    var sectionOrder: Int {
        switch self {
        case .agents: return 0
        case .flow: return 1
        case .workflow: return 2
        }
    }
    var sectionTitle: String {
        switch self {
        case .agents: return "Direct sessions"
        case .flow: return "Flow sessions"
        case .workflow: return "Workflow sessions"
        }
    }
    /// The same symbols the Flows, Workflows and Agents tools have in the tool window stripe.
    var sectionSymbol: String {
        switch self {
        case .agents: return "sparkles"
        case .flow: return "flowchart"
        case .workflow: return "point.3.connected.trianglepath.dotted"
        }
    }
    var sectionHint: String {
        switch self {
        case .agents: return "Started from the Agents tool"
        case .flow: return "Started by a flow in the Flows tool"
        case .workflow: return "Started by a workflow in the Workflows tool"
        }
    }
}

/// Sidebar selection: a soft rounded pill (like a source list), with a faint hover.
@MainActor final class PillRowView: NSTableRowView {
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?
    private var roast: Bool { IconCatalog.isRoast(for: self) }
    private var pill: NSRect { roast ? bounds.insetBy(dx: 8, dy: 4) : bounds.insetBy(dx: 8, dy: 1.5) }
    private let card = CALayer()
    override var isSelected: Bool {
        didSet {
            (subviews.compactMap { $0 as? SessionRowView }).forEach { $0.selected = isSelected }
            updateCard()
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateCard() }
    override func layout() { super.layout(); updateCard() }
    /// Roast: the selected card is a continuous-corner layer with the fill and a 1-px rim (the plain pill is not drawn).
    private func updateCard() {
        let style = SessionRowView.cardStyle(selected: isSelected && selectionHighlightStyle != .none)
        guard roast, style.fillsBackground else { card.removeFromSuperlayer(); return }
        wantsLayer = true
        if card.superlayer == nil { layer?.insertSublayer(card, at: 0); card.cornerCurve = .continuous }
        let t = ChromeTheme.current(for: self)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            card.backgroundColor = t.fill.cgColor
            card.borderColor = t.rim.cgColor
        }
        card.borderWidth = style.rimWidth
        card.cornerRadius = style.radius
        card.frame = pill
    }
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none, !roast else { return }
        let t = ChromeTheme.current(for: self)
        let focused = window?.isKeyWindow ?? true
        (focused ? t.selected : t.hover).setFill()
        NSBezierPath(roundedRect: pill, xRadius: UI.Radius.large, yRadius: UI.Radius.large).fill()
    }
    /// The hover fill. Roast: the theme's quiet fill as it is (already faint); other themes: 60% of the hover colour.
    /// The alpha is scaled, never replaced: replacing it turned the roast's 5% brown into a 60% brown slab.
    static func hoverFill(_ t: ChromeTheme, roast: Bool) -> NSColor {
        roast ? t.hover : t.hover.withAlphaComponent(t.hover.alphaComponent * 0.6)
    }
    override func drawBackground(in dirtyRect: NSRect) {
        guard hovering, !isSelected else { return }
        Self.hoverFill(ChromeTheme.current(for: self), roast: roast).setFill()
        if roast {  // the same continuous-corner card shape as the selected card, without the rim
            let radius = SessionRowView.cardStyle(selected: false).radius
            let path = CGPath(roundedRect: pill, cornerWidth: radius, cornerHeight: radius, transform: nil)
            NSGraphicsContext.current?.cgContext.addPath(path)
            NSGraphicsContext.current?.cgContext.fillPath()
        } else {
            NSBezierPath(roundedRect: pill, xRadius: UI.Radius.large, yRadius: UI.Radius.large).fill()
        }
    }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(tracking!)
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
}
