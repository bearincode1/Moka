import AppKit
import MokaCore
import MokaGit

/// The Agents tool window: a flat session list, newest first, plus the selected session's transcript. Hosted in the
/// dock, the panel is the list alone and the host shows `detailPane` in the centre; detached, the two sit side by side
/// when wide and the list above the detail when narrow.
@MainActor public final class AgentsPanel: NSView, NSTableViewDataSource, NSTableViewDelegate, NSSplitViewDelegate, NSMenuDelegate,
                                              NSMenuItemValidation {
    public var onOpenFile: ((String, Int) -> Void)? { didSet { detail.onOpenFile = onOpenFile } }
    /// Switch to Worktree: makes this path Moka's active worktree.
    public var onOpenWorktree: ((String) -> Void)? { didSet { detail.onOpenWorktree = onOpenWorktree } }
    /// The worktree Moka is on, for the Switch to Worktree buttons.
    public var currentWorktree: String? {
        didSet { for view in [detail] + detachedWindows.map(\.view) { view.currentWorktree = currentWorktree } }
    }
    public var onReviewFile: ((UUID, PendingReviewFile) -> Void)?
    public var onActivate: ((AgentSessionRecord) -> Void)?
    private let hosted: Bool
    /// The database assistant's mode: only conversations are listed, new ones are plain read-only chats in the project
    /// root, and nothing about branches, worktrees, pull requests or finishing is shown.
    public let conversationsOnly: Bool
    public var onNewSession: (() -> Void)?
    /// Runs `claude --resume <id>` in the Moka terminal for a CLI session.
    public var onResumeExternal: ((ExternalSession) -> Void)? { didSet { detail.onResumeExternal = onResumeExternal } }
    /// A CLI session was selected (the host shows the conversation pane).
    public var onActivateExternal: ((ExternalSession) -> Void)?
    /// False when a host (the tool window dock) already shows the "Agents" title.
    public var showsTitle = true { didSet { applyTitleVisibility() } }
    public var onFinish: ((UUID) -> Void)? { didSet { detail.onFinish = onFinish } }
    public var onReview: ((UUID) -> Void)? { didSet { detail.onReview = onReview } }
    /// A changed file of a session whose worktree is gone, opened from its kept history.
    public var onOpenHistoryFile: ((UUID, HistoryFile) -> Void)? { didSet { detail.onOpenHistoryFile = onOpenHistoryFile } }
    /// The agent profile an outside Claude Code session continues with inside Moka.
    public var continueProfileID = "claude"
    /// An outside session was brought into Moka (the host may want to refresh worktrees).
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

    /// Which kinds of sessions are listed. The list is for the sessions started here; flows', workflows' and outside
    /// ones are shown on demand. Selecting a session turns its source on.
    public var sources: SessionSources = .default {
        didSet { if sources != oldValue { applySourcesTitle(); refreshRows(force: true) } }
    }
    /// The user changed `sources` from the filter menu (the host remembers it).
    public var onSourcesChange: ((SessionSources) -> Void)?
    /// Recent (the last days and anything live) or History (every session).
    public var listMode: SessionListMode = .recent {
        didSet {
            guard listMode != oldValue else { return }
            listModeControl.select(listMode == .recent ? 0 : 1, notify: false)
            refreshRows(force: true)
        }
    }
    /// The user switched Recent / History (the host remembers it).
    public var onListModeChange: ((SessionListMode) -> Void)?
    /// Filters the listed sessions by title.
    var searchText: String {
        get { searchField.stringValue }
        set { searchField.stringValue = newValue; refreshRows(force: true) }
    }
    /// Whether the Workflows plugin is on: its source is offered in the filter menu only then.
    public var workflowsAvailable = true

    static let outsideTitle = "Outside Moka"

    private enum Row: Equatable {
        /// The open new-session draft, first in the list.
        case draft
        case header(String, Int)
        case file(UUID, PendingReviewFile)
        case session(AgentSessionRecord, PendingPermission?)
        case external(ExternalSession)
        func height(roast: Bool) -> CGFloat {
            switch self {
            case .header: return 26
            case .draft: return 32
            case .external: return 32
            case .file: return 24
            case .session(_, let p): return SessionRowView.height(roast: roast, approval: p != nil)
            }
        }
    }
    private struct PendingPermission: Equatable { var id: UUID; var allow: String?; var reject: String?; var title: String }

    private let manager: SessionManager
    private var settings: AppSettings
    let headerBox = ThemedView()
    let titleLabel = oneLineLabel(size: 13, weight: .semibold)
    let countsLabel = oneLineLabel(size: 11, color: .secondaryLabelColor)
    private var countsAfterTitle: NSLayoutConstraint!
    private var countsAtEdge: NSLayoutConstraint!
    /// The sources filter: today's flat button, or a roast text button (see `AgentsPanel+Roast.swift`).
    var sourcesButton: FlatButton!
    let sourcesMenu = NSMenu()
    let searchField = ChromeSearchField()
    let table = NSTableView()
    let tableScroll = NSScrollView()
    let emptyLabel = NSTextField(wrappingLabelWithString: "")
    private let detail: SessionDetailView
    /// Recent / History, beside the search field.
    let listModeControl = QuietSegmentedControl(titles: ["Recent", "History"])
    private var expandedIDs: Set<UUID> = []
    private let split = ThemedSplitView()
    let leftPane = ThemedView()
    private let rightPane = ThemedView()
    private var listWidthPref: NSLayoutConstraint!
    private var listHeightPref: NSLayoutConstraint!
    private var didPositionSplit = false
    private var rows: [Row] = []
    /// A session's place among the listed idle sessions (most recent first); the roast card fades with it.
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
    private var externalRefreshing = false
    private lazy var changeThrottle = SessionChangeThrottle { [weak self] id in self?.fire(id) }
    private var detachedWindows: [(window: NSWindow, view: SessionDetailView, closeToken: NSObjectProtocol)] = []
    private var presented: AnyObject?   // alert/sheet kept alive while shown
    /// Replaces showing an alert (tests): gets the alert and answers it.
    var presentAlert: ((NSAlert, @escaping (NSApplication.ModalResponse) -> Void) -> Void)?
    /// Before a session whose request is still open is deleted: close the request (`close`) or leave it open, and stop
    /// following it. Awaited; an error stops the delete.
    public var onLetGoOfRequest: ((UUID, _ close: Bool) async throws -> Void)?
    private var ticker: Timer?
    private var observer: SessionManager.ObserverToken?

    public init(manager: SessionManager, settings: AppSettings, hosted: Bool = false, externalScanner: ExternalSessionScanner? = ExternalSessionScanner(),
                conversationsOnly: Bool = false) {
        self.conversationsOnly = conversationsOnly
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
    /// The session on screen for passing code to: none while the draft shows (context then joins the draft).
    public var contextSessionID: UUID? { draftActive ? nil : selectedID }
    public var listPane: NSView { leftPane }
    public var detailPane: NSView { rightPane }
    var isSideBySide: Bool { split.isVertical }
    var listModeControlForTesting: QuietSegmentedControl { listModeControl }
    var headerText: String { countsLabel.stringValue }
    /// The section headers in display order (only the outside sessions have one).
    var sectionTitles: [String] { rows.compactMap { if case .header(let t, _) = $0 { return t }; return nil } }
    var externalRowTitles: [String] { rows.compactMap { if case .external(let e) = $0 { return e.title }; return nil } }
    var sourcesMenuForTesting: NSMenu { rebuildSourcesMenu(); return sourcesMenu }
    func setExternalSessionsForTesting(_ list: [ExternalSession]) { applyExternal(list) }
    var selectedExternalSessionID: String? { selectedExternalID }
    public var detailView: SessionDetailView { detail }
    var externalSessionsForTesting: [ExternalSession] { externalSessions }
    var fileRowNames: [String] { rows.compactMap { if case .file(_, let f) = $0 { return (f.path as NSString).lastPathComponent }; return nil } }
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
    /// The attributed text of a section header row (live cell, made on demand).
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
        applyRoastChrome()   // under a roast the header row goes when it would hold nothing
    }

    static let mineTitle = "My brews"

    /// "My brews" for the panel's own sessions, a single other source by its name, and "Blend" for a mix of sources.
    static func sourcesTitle(_ s: SessionSources) -> String {
        let named: [(SessionSources, String)] = [(.mine, mineTitle), (.workflows, "Recipes"), (.outside, outsideTitle)]
        let on = named.filter { s.contains($0.0) }
        return (on.count == 1 ? on[0].1 : "Blend") + " ▾"
    }

    func applySourcesTitle() {
        guard sourcesButton != nil else { return }
        sourcesButton.title = Self.sourcesTitle(sources)
        applyRoastSourcesTitle()
    }

    /// The filter menu: one checkable item per source; plugins that are off are not offered.
    func rebuildSourcesMenu() {
        sourcesMenu.removeAllItems()
        let items: [(String, SessionSources, Bool)] = [(Self.mineTitle, .mine, true),
                                                       ("Recipes", .workflows, workflowsAvailable), (Self.outsideTitle, .outside, true)]
        for (title, source, available) in items {
            let it = NSMenuItem(title: title, action: #selector(toggleSource(_:)), keyEquivalent: "")
            it.target = self
            it.tag = source.rawValue
            it.state = sources.contains(source) ? .on : .off
            it.isHidden = !available
            sourcesMenu.addItem(it)
        }
    }

    @objc private func toggleSource(_ item: NSMenuItem) {
        sources.formSymmetricDifference(SessionSources(rawValue: item.tag))
        onSourcesChange?(sources)
    }

    @objc func showSourcesMenu(_ sender: NSView) {
        rebuildSourcesMenu()
        sourcesMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    @objc private func searchChanged() { refreshRows(force: true) }

    @objc private func listModeChanged() {
        let mode: SessionListMode = listModeControl.selectedSegment == 1 ? .history : .recent
        guard mode != listMode else { return }
        listMode = mode
        onListModeChange?(mode)
    }

    // MARK: Build

    private func build() {
        headerBox.fill = { $0.panel }
        titleLabel.stringValue = "Agents"
        let plus = ToolbarIconButton(symbol: "plus", tip: "New Agent Session", target: self, action: #selector(newSession))
        sourcesButton = FlatButton(title: Self.sourcesTitle(sources), style: .secondary, size: .small, target: self, action: #selector(showSourcesMenu(_:)))
        sourcesButton.toolTip = "Which sessions to list"
        for v in [titleLabel, countsLabel, plus] as [NSView] { headerBox.addSubview(v) }
        roast.plus = plus
        searchField.placeholderString = "Search sessions"
        searchField.font = UI.Font.ui(UI.Font.base)
        searchField.sendsSearchStringImmediately = true
        searchField.target = self
        searchField.action = #selector(searchChanged)
        searchField.translatesAutoresizingMaskIntoConstraints = false
        headerBox.translatesAutoresizingMaskIntoConstraints = false
        buildRoastChrome()
        roast.countsPlainTrailing = countsLabel.trailingAnchor.constraint(lessThanOrEqualTo: plus.leadingAnchor, constant: -6)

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
            plus.trailingAnchor.constraint(equalTo: headerBox.trailingAnchor, constant: -8), plus.centerYAnchor.constraint(equalTo: headerBox.centerYAnchor),
            tableScroll.leadingAnchor.constraint(equalTo: leftPane.leadingAnchor), tableScroll.trailingAnchor.constraint(equalTo: leftPane.trailingAnchor),
            tableScroll.topAnchor.constraint(equalTo: roast.searchHost.bottomAnchor, constant: 2), tableScroll.bottomAnchor.constraint(equalTo: roast.bottomBar.topAnchor),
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
        listModeControl.target = self
        listModeControl.action = #selector(listModeChanged)
        listModeControl.select(0, notify: false)
        listModeControl.toolTip = "Recent: the last 3 days, and anything running or waiting for you. History: every session."
        detail.onOpenFile = onOpenFile
        // A detached window would outlive the database window's manager, which is shut down with the assistant.
        if !conversationsOnly { detail.onOpenInWindow = { [weak self] id in self?.openInWindow(id) } }
        applyHostRules()
        detail.onContinueExternal = { [weak self] s in Task { @MainActor in _ = await self?.continueExternal(s) } }
        for st in [leftPane, rightPane] as [NSView] {
            st.translatesAutoresizingMaskIntoConstraints = false
            st.setContentHuggingPriority(.defaultLow, for: .horizontal); st.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            st.setContentHuggingPriority(.defaultLow, for: .vertical); st.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        }

        if hosted {
            // In the dock the panel is the list alone: the host shows `detailPane` in the centre.
            table.target = self
            table.action = #selector(activateClickedRow)
            addSubview(leftPane)
            NSLayoutConstraint.activate([
                leftPane.leadingAnchor.constraint(equalTo: leadingAnchor), leftPane.trailingAnchor.constraint(equalTo: trailingAnchor),
                leftPane.topAnchor.constraint(equalTo: topAnchor), leftPane.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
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
        // A wide detached panel puts the list beside the conversation, a narrow one above it.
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
        // A session that is not listed cannot be the selection: its source is turned on, History shown if it is
        // older than Recent keeps, and the search cleared if it still hides it.
        let revealed = listModel().sourcesRevealing(record)
        if revealed != sources { sources = revealed; onSourcesChange?(revealed) }
        if listMode == .recent, !listModel().rows(mode: .recent).contains(where: { $0.id == id }) {
            listMode = .history
            onListModeChange?(.history)
        }
        if !listModel().rows(mode: listMode).contains(where: { $0.id == id }) { searchField.stringValue = "" }
        selectedID = id
        selectedExternalID = nil
        selectionRevision += 1
        showDraftPane(false)
        manager.markRead(id)
        detail.show(id)
        onActivate?(record)
        if focusComposer { detail.window?.makeFirstResponder(detail.composerView) }
        refreshRows(force: true)
    }

    @objc func newSession() {
        if conversationsOnly, onNewSession == nil { showConversationDraft() } else { onNewSession?() }
    }

    /// New settings for the next drafts (agent profiles, default agent); the open views keep what they show.
    public func apply(settings: AppSettings) { self.settings = settings }

    /// "+" in conversation mode: a draft with the agent and model pickers (no Where), shown in the conversation's place.
    private func showConversationDraft() {
        let profiles = settings.effectiveAgentProfiles
        guard !profiles.isEmpty else { return }
        let wanted = settings.defaultAgentProfileID
        let draft = NewSessionDraftView(profiles: profiles, defaultProfileID: profiles.contains { $0.id == wanted } ? wanted : profiles[0].id,
                                        isolationDefault: (isolate: false, busyTitle: nil), prefill: DraftPrefill(),
                                        conversationOnly: true)
        draft.projectRoot = manager.projectRootPath
        draft.loadModels = { [weak manager] profile in await manager?.discoverModels(profileID: profile.id) ?? [] }
        showDraft(draft)
    }

    private func startConversation(_ req: NewSessionRequest) {
        do {
            let id = try manager.startConversation(title: req.initialTitle ?? "", profileID: req.profileID, model: req.model,
                                                   effort: req.effort, prompt: req.prompt, attachments: req.attachments)
            select(id, focusComposer: true)
        } catch {
            present(NSAlert(error: error)) { _ in }
        }
    }

    // MARK: Draft

    private var draft: NewSessionDraftView?
    /// The draft is what the conversation pane shows (it stays listed while another session is looked at).
    private var draftActive = false
    /// Send in the draft: the host starts the session.
    public var onStartDraft: ((NewSessionRequest) -> Void)?
    public var hasDraft: Bool { draft != nil }
    /// Context with no session to go to and no draft open: the host opens a draft carrying it, its message prefilled.
    public var onRequestDraft: (([Attachment], String) -> Void)?

    /// Add to Agent Context: into `session`'s composer (selecting it), or with no session into the open draft, or a
    /// new one.
    public func addContext(_ items: [Attachment], to session: UUID?) {
        guard !items.isEmpty else { return }
        guard let id = session, manager.sessions.contains(where: { $0.id == id }) else {
            if let draft { draft.addAttachments(items); activateDraft() } else { onRequestDraft?(items, "") }
            return
        }
        if selectedID != id || draftActive { select(id) }
        detail.addContext(items)
        detail.window?.makeFirstResponder(detail.composerView)
    }

    /// Ask Agent / Fix with Agent: the code goes as a chip to the session on screen when it can take a message now,
    /// else to the open draft (keeping what was typed), else to a new draft. `prefill` fills an empty composer.
    /// Nothing is sent.
    public func ask(_ item: Attachment, prefill: String) {
        if let id = contextSessionID, canTakeMessage(id) {
            addContext([item], to: id)
            if detail.composerText.isEmpty { detail.composerText = prefill }
        } else if let draft {
            draft.addAttachments([item])
            if draft.promptText.isEmpty { draft.promptText = prefill }
            activateDraft()
        } else {
            onRequestDraft?([item], prefill)
        }
    }

    /// Whether a message typed now would go to the session: not while a turn runs, nor to a finished session, one
    /// whose worktree is gone, or one the host locks (a workflow's).
    func canTakeMessage(_ id: UUID) -> Bool {
        guard let r = manager.sessions.first(where: { $0.id == id }) else { return false }
        if r.worktreeRemoved || composerLock(id) != nil { return false }
        return ![.starting, .working, .done].contains(r.status)
    }

    /// Shows a new-session draft first in the list and in the conversation's place. With one already open, that one
    /// stays (keeping what was typed) and takes the new draft's attachments.
    public func showDraft(_ d: NewSessionDraftView) {
        d.suggestions = editorSuggestions
        if let open = draft {
            open.addAttachments(d.request?.attachments ?? [])
        } else {
            draft = d
            d.onStart = { [weak self] req in
                guard let self else { return }
                self.closeDraft()
                if self.conversationsOnly { self.startConversation(req) } else { self.onStartDraft?(req) }
            }
            d.onCancel = { [weak self] in self?.closeDraft() }
            d.translatesAutoresizingMaskIntoConstraints = false
            rightPane.addSubview(d)
            NSLayoutConstraint.activate([
                d.leadingAnchor.constraint(equalTo: detail.leadingAnchor), d.trailingAnchor.constraint(equalTo: detail.trailingAnchor),
                d.topAnchor.constraint(equalTo: detail.topAnchor), d.bottomAnchor.constraint(equalTo: detail.bottomAnchor),
            ])
        }
        activateDraft()
    }

    /// The editor's selection and open file as the host sees them now; both composers offer them as dashed chips.
    private var editorSuggestions: [Attachment] = []
    public func setEditorSuggestions(_ items: [Attachment]) {
        editorSuggestions = items
        detail.suggestions = items
        draft?.suggestions = items
    }

    private func activateDraft() {
        guard draft != nil else { return }
        showDraftPane(true)
        refreshRows(force: true)
        draft?.focus()
    }

    private func showDraftPane(_ on: Bool) {
        draftActive = on && draft != nil
        draft?.isHidden = !draftActive
        detail.isHidden = draftActive
    }

    /// Drops the draft; the conversation pane goes back to the selected session.
    func closeDraft() {
        draft?.removeFromSuperview()
        draft = nil
        showDraftPane(false)
        refreshRows(force: true)
    }

    private func draftCell() -> NSView {
        let icon = NSImageView(image: SessionFormat.symbol("square.and.pencil") ?? NSImage())
        icon.contentTintColor = .secondaryLabelColor
        icon.translatesAutoresizingMaskIntoConstraints = false
        let title = oneLineLabel(size: 13)
        title.font = NSFontManager.shared.convert(UI.Font.ui(13), toHaveTrait: .italicFontMask)
        title.stringValue = NewSessionDraftView.title
        let v = NSView()
        v.addSubview(icon); v.addSubview(title)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 18), icon.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8), title.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            title.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor, constant: -12),
        ])
        return v
    }

    var draftViewForTesting: NewSessionDraftView? { draft }
    /// Whether the conversation menu offers "Open in New Window" (tests).
    var offersOpenInWindowForTesting: Bool { detail.onOpenInWindow != nil }
    /// The branch / checkout line each session row shows (tests).
    var rowBranchTexts: [String] {
        rows.indices.compactMap { i in (table.view(atColumn: 0, row: i, makeIfNecessary: true) as? SessionRowView)?.branchText }
    }
    /// Row titles in table order: the draft as "New session", sessions by title; headers and other rows left out.
    var rowTitlesForTesting: [String] {
        rows.compactMap {
            switch $0 {
            case .draft: return NewSessionDraftView.title
            case .session(let r, _): return r.title
            default: return nil
            }
        }
    }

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
        view.onRename = { [weak self] id in self?.rename(id) }
        view.onDelete = { [weak self] id in self?.confirmDelete(id) }
    }

    /// Finish and Delete: not for the sessions a workflow's run owns, nor for those the host withholds.
    private func allowsFinishAndDelete(_ r: AgentSessionRecord) -> Bool {
        SessionDetailView.allowsFinishAndDelete(r, canFinish, workflowSessionOwned)
    }

    /// Where a session came from: what it stored; records from before `startedFrom` existed count as started here.
    private func source(of r: AgentSessionRecord) -> SessionOrigin {
        r.startedFrom ?? .agents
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

    /// The list's model over the manager's sessions, with the current sources and search.
    func listModel() -> AgentListModel {
        let sessions = conversationsOnly ? manager.sessions.filter { $0.conversationOnly == true } : manager.sessions
        return AgentListModel(sessions: sessions, source: { [unowned self] in self.source(of: $0) },
                              sources: sources, search: searchField.stringValue)
    }

    private func buildRows() -> [Row] {
        var out: [Row] = draft == nil ? [] : [.draft]
        idleIndex = [:]
        for record in listModel().rows(mode: listMode) {
            if record.status == .idle || record.status == .failed { idleIndex[record.id] = idleIndex.count }
            out.append(.session(record, pending(record)))
            guard expandedIDs.contains(record.id) else { continue }
            let files = manager.pendingFiles(record.id)
            out.append(contentsOf: (files.filter(\.isLastTurn) + files.filter { !$0.isLastTurn }).map { .file(record.id, $0) })
        }
        let q = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let outside = externalSessions.filter { q.isEmpty || $0.title.localizedCaseInsensitiveContains(q) }
        if sources.contains(.outside), !outside.isEmpty {
            out.append(.header(Self.outsideTitle, outside.count))
            out.append(contentsOf: outside.map { .external($0) })
        }
        return out
    }

    // MARK: Claude Code sessions that ran outside Moka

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

    /// Brings an outside session into Moka: an in-place session seeded with its transcript, resumed through `session/load`.
    private func continueExternal(_ s: ExternalSession) async -> UUID? {
        guard manager.profile(continueProfileID) != nil else {
            let a = NSAlert()
            a.messageText = "Claude Code is not configured"
            a.informativeText = "Add the \"\(continueProfileID)\" agent profile in Settings to continue this session in Moka, or resume it in the terminal."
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
        showDraftPane(false)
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
            case (.draft, .draft): return true
            case (.file(let x, let f), .file(let y, let g)): return x == y && f.path == g.path
            case (.header(let x, _), .header(let y, _)): return x == y
            case (.session(let x, let p), .session(let y, let q)): return x.id == y.id && (p != nil) == (q != nil)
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
        if draftActive, let i = rows.firstIndex(of: .draft) {
            if table.selectedRow != i { suppressSelection = true; table.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false); suppressSelection = false }
        } else if let id = selectedExternalID, let i = rows.firstIndex(where: { if case .external(let e) = $0 { return e.id == id }; return false }) {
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
        case .session, .external, .draft: return true
        default: return false
        }
    }
    public func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        switch rows[row] {
        case .header, .file: return NSTableRowView()
        default: return PillRowView()
        }
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .header(let title, let n):
            return groupCell(title: title, count: n)
        case .draft:
            return draftCell()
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
                        flowStep: nil, idleIndex: idleIndex[r.id],
                        whereText: conversationsOnly ? "" : (manager.isInPlace(r) ? "here" : "wt"), source: source(of: r))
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

    /// Status group: small caps-ish caption with its count.
    private func groupCell(title: String, count: Int) -> NSView {
        let l = oneLineLabel(size: UI.Font.caption)
        let s = NSMutableAttributedString(string: title, attributes: [.font: UI.Font.ui(UI.Font.caption, .medium), .foregroundColor: TX.dim])
        s.append(NSAttributedString(string: "  \(count)", attributes: [.font: UI.Font.monoUI(UI.Font.caption), .foregroundColor: TX.dim]))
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
        case .draft: activateDraft()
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
            for (title, sel) in [("Continue in Moka", #selector(menuContinueExternal(_:))), ("Resume in Terminal", #selector(menuResumeExternal(_:)))] {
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
        if !conversationsOnly {
            add("Switch to Worktree", #selector(menuOpenWorktree(_:)), enabled: !r.worktreeRemoved)
            add("Reveal in Finder", #selector(menuReveal(_:)), enabled: !r.worktreeRemoved)
            menu.addItem(.separator())
        }
        add("Stop", #selector(menuStop(_:)), enabled: r.status.isActive)
        add("Mark as Done", #selector(menuDone(_:)), enabled: r.status != .done)
        guard allowsFinishAndDelete(r) else { return }
        if !conversationsOnly {
            add("Finish…", #selector(menuFinish(_:)), enabled: !r.worktreeRemoved)
            menu.addItem(.separator())
        }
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

    @objc private func menuRename(_ s: Any?) { if let i = id(s) { rename(i) } }

    func rename(_ id: UUID) {
        guard let r = manager.sessions.first(where: { $0.id == id }) else { return }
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

    @objc private func menuDelete(_ s: Any?) { if let i = id(s) { confirmDelete(i) } }

    /// Asks, then deletes the session (and its worktree); refused for sessions a workflow's run owns. A session whose
    /// pull/merge request is still open asks whether to close it too or leave it open.
    func confirmDelete(_ id: UUID) {
        guard let r = manager.sessions.first(where: { $0.id == id }), allowsFinishAndDelete(r) else { return }
        if let ask = PullRequestAlerts.openRequest(r, verb: "Deleting") {
            present(ask) { [weak self] resp in
                guard let self, resp != .alertThirdButtonReturn else { return }
                let close = resp == .alertFirstButtonReturn
                Task { @MainActor in
                    do {
                        try await self.onLetGoOfRequest?(id, close)
                        await self.delete(r)
                    } catch {
                        self.present(NSAlert(error: error)) { _ in }
                    }
                }
            }
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete session “\(r.title)”?"
        alert.informativeText = conversationsOnly ? "The conversation and its transcript are removed."
            : Self.deleteMessage(branch: r.branch, inPlace: manager.isInPlace(r))
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        present(alert) { [weak self] resp in
            guard resp == .alertFirstButtonReturn, let self else { return }
            Task { @MainActor in await self.delete(r) }
        }
    }

    private func delete(_ r: AgentSessionRecord) async {
        do {
            let warnings = try await manager.delete(r.id, removeWorktree: !conversationsOnly)
            if !warnings.isEmpty {
                let w = NSAlert()
                w.messageText = "Session deleted with warnings"
                w.informativeText = warnings.joined(separator: "\n")
                present(w) { _ in }
            }
        } catch {
            present(NSAlert(error: error)) { _ in }
        }
    }

    /// Shows an alert as a sheet (or modally without a window), retaining it until it is dismissed.
    private func present(_ alert: NSAlert, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        if let presentAlert { presentAlert(alert, completion); return }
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
        view.onOpenFile = onOpenFile; view.onOpenWorktree = onOpenWorktree; view.currentWorktree = currentWorktree; view.onFinish = onFinish; view.onReview = onReview
        view.onOpenHistoryFile = onOpenHistoryFile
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
    /// The same symbols the Workflows and Agents tools have in the tool window stripe (a flow's: the removed Flows tool's).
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
        case .flow: return "Started by a flow (Flows were removed)"
        case .workflow: return "Started by a recipe run in the Recipes tool"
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
