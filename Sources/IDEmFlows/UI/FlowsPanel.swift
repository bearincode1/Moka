import AppKit
import IDEmCodeReview
import IDEmCore
import IDEmTasks

/// The Flows tool window: the flows on the left; for the selected flow a header with its actions and stage rail,
/// and Spec · Code · Review · Activity.
@MainActor public final class FlowsPanel: ThemedView, NSSplitViewDelegate {
    /// Open a session in the Agents tab.
    public var onOpenSession: ((UUID) -> Void)?
    /// Open a spec file in the editor.
    public var onEditSpec: ((URL) -> Void)?
    /// Finish the flow: receives the coder session id, for the existing finish sheet.
    public var onFinish: ((UUID) -> Void)?
    /// The stage choices of a flow just started, keyed by "plan" | "code" | "review", to keep as the project defaults.
    public var onDefaultsChange: (([String: FlowStageChoice]) -> Void)?
    /// Any flow changed (for the tool stripe badge).
    public var onFlowsChange: (() -> Void)?
    /// The round limit the user set in New Flow, to keep as the project default.
    public var onMaxRoundsChange: ((Int) -> Void)?
    /// Open a file the coder changed (path relative to the coder's worktree) at a line, from the Code tab.
    public var onOpenChangedFile: ((_ coderSession: UUID, _ path: String, _ line: Int) -> Void)?
    /// Open a review finding's file and line (path relative to the coder's worktree).
    public var onOpenFinding: ((ReviewFinding) -> Void)?
    /// Builds the live transcript of a session for the Code tab (the app supplies `SessionTranscriptPane`).
    public var makeSessionView: ((UUID) -> NSView?)? { didSet { codeView.makeSessionView = makeSessionView; refreshDetail() } }

    public var profiles: [AgentProfile]
    public var defaults: [String: FlowStageChoice]
    public var maxRounds: Int

    private let orchestrator: FlowOrchestrator
    private let advertisedModels: (String) -> [String]
    private let discoverModels: (String) async -> [String]
    private let reviews: ReviewStore?
    private let isDirty: () async -> Bool
    private(set) var selectedID: UUID?
    private(set) var newFlowSheet: NewFlowSheet?

    private let split = ThemedSplitView()
    private let list = FlowListView()
    let titleLabel = lineLabel("", font: RV.sans(UI.Font.title, .semibold), color: RV.text)
    private let metaLabel = lineLabel("", font: RV.mono(11), color: RV.dim)
    let rail = FlowStageRail()
    /// The selected flow's reported token usage, per stage and in total; stays visible whichever tab is open.
    let usageView = FlowUsageView()
    private let notice = NSStackView()
    private let noticeStatus = FlowStatusView()
    private let noticeLabel = WrapLabel("", font: RV.sans(UI.Font.body), color: RV.orange)
    let noticeButton = FlatButton(title: "Open Session", style: .secondary, size: .small, target: nil, action: nil)
    let askButton = FlatButton(title: "Ask the Coder…", style: .secondary, size: .small, target: nil, action: nil)
    /// Asks the user what to tell the coder; nil when cancelled. Tests replace it.
    var promptForCoderMessage: (@escaping (String?) -> Void) -> Void = { _ in }
    let tabs = FlatTabBar(titles: ["Spec", "Code", "Review", "Activity"])
    let specView = FlowSpecView()
    let codeView = FlowCodeView()
    let reviewView = FlowReviewView()
    let activityView = FlowActivityView()
    private let header = ThemedView()
    private let placeholder = WrapLabel("Select a flow, or start one with New Flow.", font: RV.sans(UI.Font.base), color: RV.secondary)
    var actionButtons: [FlatButton] = []
    var newFlowButton: FlatButton!
    let roast = FlowsRoastChrome()
    private let deleteButton: ToolbarIconButton
    var tab = 0
    private var noticeSession: UUID?
    private var observerToken: UUID?
    private var themeToken: NSObjectProtocol?
    /// Ticks the rail's durations while a stage runs.
    private var railTimer: Timer?

    public init(orchestrator: FlowOrchestrator, profiles: [AgentProfile], defaults: [String: FlowStageChoice], maxRounds: Int,
                advertisedModels: @escaping (String) -> [String] = { _ in [] },
                discoverModels: @escaping (String) async -> [String] = { _ in [] },
                reviews: ReviewStore? = nil,
                isDirty: @escaping () async -> Bool = { false }) {
        self.orchestrator = orchestrator
        self.profiles = profiles
        self.defaults = defaults
        self.maxRounds = maxRounds
        self.advertisedModels = advertisedModels
        self.discoverModels = discoverModels
        self.reviews = reviews
        self.isDirty = isDirty
        deleteButton = ToolbarIconButton(symbol: "trash", tip: "Delete Flow…", target: nil, action: nil)
        super.init(frame: NSRect(x: 0, y: 0, width: 1000, height: 600))
        build()
        observerToken = orchestrator.addObserver { [weak self] _ in self?.flowsChanged() }
        selectedID = sortedFlows.first?.id
        tab = selectedID.flatMap(flow).map(Self.naturalTab) ?? 0
        tabs.select(tab, notify: false)
        roast.tabs.select(tab, notify: false)
        reload()
        applyRoastHeader()
        themeToken = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyRoastHeader() }
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); applyRoastHeader() }

    deinit {
        if let themeToken { NotificationCenter.default.removeObserver(themeToken) }
        railTimer?.invalidate()
        if let token = observerToken {
            let orchestrator = orchestrator
            Task { @MainActor in orchestrator.removeObserver(token) }
        }
    }

    // MARK: Public API

    /// Flows that wait on the user (questions, spec approval, round limit, an agent asking).
    public var needsUserCount: Int { orchestrator.flows.filter(FlowFormat.needsUser).count }

    /// The flow shown in the detail pane.
    public var selectedFlowID: UUID? { selectedID }

    public func select(_ flowID: UUID, showCurrentStage: Bool = false) {
        guard flow(flowID) != nil else { return }
        let changed = flowID != selectedID
        selectedID = flowID
        if changed || showCurrentStage, let f = flow(flowID) { showTab(Self.naturalTab(f)) }
        reload()
    }

    /// Opens the New Flow sheet, prefilled from `task` when given.
    public func showNewFlow(task: TaskRecord?) {
        let sheet = NewFlowSheet(profiles: profiles, defaults: defaults, maxRounds: maxRounds,
                                 advertisedModels: advertisedModels, discoverModels: discoverModels, task: task, isDirty: isDirty)
        sheet.onStart = { [weak self] r in self?.start(r) }
        newFlowSheet = sheet
        if let window { sheet.present(in: window) }
    }

    // MARK: Test hooks

    var listedFlowIDs: [UUID] { list.rows.map(\.flowID) }
    var statusLines: [String] { list.rows.map(\.statusText) }
    var listRowsForTesting: [FlowListRow] { list.rows }
    var headerButtonTitles: [String] { visibleHeaderButtonsForTesting.map(\.title).filter { Self.actionTitles.contains($0) } }
    var noticeButtonTitles: [String] { notice.isHidden ? [] : visibleHeaderButtonsForTesting.map(\.title).filter { $0 == "Open Session" || $0 == "Ask the Coder…" } }
    func tapAskCoder() { askCoderTapped() }

    func showTab(_ i: Int) {
        tab = i
        tabs.select(i, notify: false)
        roast.tabs.select(i, notify: false)
        showTabContent()
    }

    /// Deletes without asking (the confirmation is in `confirmDelete`).
    func deleteFlow(_ id: UUID) async {
        await orchestrator.delete(id)
        if selectedID == id { selectedID = sortedFlows.first?.id }
        reload()
    }

    // MARK: Data

    private var sortedFlows: [Flow] { orchestrator.flows.sorted { $0.createdAt > $1.createdAt } }
    private func flow(_ id: UUID) -> Flow? { orchestrator.flows.first { $0.id == id } }
    private var selected: Flow? { selectedID.flatMap(flow) }

    static func naturalTab(_ f: Flow) -> Int {
        switch f.status {
        case .planning, .needsUser(.questions), .needsUser(.specApproval): return 0
        case .coding: return 1
        case .needsUser(.agentWaiting): return f.stage(.plan)?.state == .running ? 0 : 1
        case .paused: return f.stage(.code)?.state == .done ? 2 : 0
        case .reviewing, .needsUser(.roundLimit), .needsUser(.nothingToReview), .passed, .finished: return 2
        case .stopped, .failed: return 3
        }
    }

    private func flowsChanged() {
        if selectedID.flatMap(flow) == nil { selectedID = sortedFlows.first?.id }
        reload()
        onFlowsChange?()
    }

    private func start(_ r: NewFlowRequest) {
        var d = defaults
        for (k, c) in r.choices { d[k.rawValue] = c }
        defaults = d
        onDefaultsChange?(d)
        if r.maxRounds != maxRounds {
            maxRounds = r.maxRounds
            onMaxRoundsChange?(r.maxRounds)
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                let id = try await self.orchestrator.create(title: r.title, task: r.task, taskOrigin: r.taskOrigin,
                                                            choices: r.choices, maxRounds: r.maxRounds, pause: r.pause)
                self.select(id)
            } catch {
                let alert = NSAlert()
                alert.messageText = "Could not start the flow"
                alert.informativeText = error.localizedDescription
                if let w = self.window { alert.beginSheetModal(for: w, completionHandler: nil) } else { alert.runModal() }
            }
        }
    }

    // MARK: Layout

    private func build() {
        let newButton = FlatButton(title: "+ New Flow", style: .secondary, size: .small, target: self, action: #selector(newFlowTapped))
        newFlowButton = newButton
        buildRoastButtons()
        let newRow = NSStackView(views: [newButton])
        newRow.orientation = .horizontal
        list.onSelect = { [weak self] id in self?.select(id) }
        list.menuFor = { [weak self] id in self?.menu(for: id) }
        fill = { _ in .clear }
        // The list pane: a rounded surface of its own, like the detail pane beside it.
        let left = ThemedView()
        left.fill = { $0.panel }
        left.cornerRadius = UI.Radius.large
        for v in [newRow, list] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; left.addSubview(v) }
        NSLayoutConstraint.activate([
            newRow.topAnchor.constraint(equalTo: left.topAnchor, constant: 8),
            newRow.leadingAnchor.constraint(equalTo: left.leadingAnchor, constant: 8),
            list.leadingAnchor.constraint(equalTo: left.leadingAnchor, constant: 6),
            list.trailingAnchor.constraint(equalTo: left.trailingAnchor, constant: -6),
            left.widthAnchor.constraint(greaterThanOrEqualToConstant: 180),
        ])
        buildRoastSidebar(left: left, plainTop: newRow, list: list)

        // Header: title and actions, a meta line, the rail, and a notice when the flow needs something.
        let titles: [(String, Selector)] = [("Continue", #selector(continueTapped)), ("Resume", #selector(resumeTapped)),
                                            ("Stop", #selector(stopTapped)), ("Finish…", #selector(finishTapped))]
        actionButtons = titles.map { t, sel in
            FlatButton(title: t, style: t == "Stop" ? .secondary : .primary, size: .small, target: self, action: sel)
        }
        deleteButton.target = self; deleteButton.action = #selector(deleteTapped)
        titleLabel.setContentCompressionResistancePriority(.init(200), for: .horizontal)
        let spacer = NSView(); spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let titleRow = NSStackView(views: [titleLabel, spacer] + actionButtons + roastActionViews + [deleteButton])
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 6
        titleRow.setCustomSpacing(10, after: actionButtons.last!)
        titleRow.setCustomSpacing(10, after: roastActionViews.last!)
        noticeButton.target = self; noticeButton.action = #selector(noticeTapped)
        askButton.target = self; askButton.action = #selector(askCoderTapped)
        notice.setViews([noticeStatus, noticeLabel, noticeButton, roast.openSession!, askButton, roast.askCoder!], in: .leading)
        notice.orientation = .horizontal
        notice.alignment = .centerY
        notice.spacing = 10
        let headerStack = NSStackView(views: [titleRow, metaLabel, usageView, rail, notice])
        headerStack.orientation = .vertical
        headerStack.alignment = .leading
        headerStack.spacing = 6
        headerStack.setCustomSpacing(12, after: metaLabel)
        headerStack.setCustomSpacing(12, after: usageView)
        headerStack.edgeInsets = NSEdgeInsets(top: 10, left: 16, bottom: 12, right: 10)
        headerStack.translatesAutoresizingMaskIntoConstraints = false
        header.fill = { $0.panel }
        header.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(headerStack)
        NSLayoutConstraint.activate([
            headerStack.topAnchor.constraint(equalTo: header.topAnchor), headerStack.bottomAnchor.constraint(equalTo: header.bottomAnchor),
            headerStack.leadingAnchor.constraint(equalTo: header.leadingAnchor), headerStack.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            titleRow.widthAnchor.constraint(equalTo: headerStack.widthAnchor, constant: -26),
            metaLabel.widthAnchor.constraint(lessThanOrEqualTo: headerStack.widthAnchor, constant: -26),
            usageView.widthAnchor.constraint(equalTo: headerStack.widthAnchor, constant: -26),
            rail.widthAnchor.constraint(equalTo: headerStack.widthAnchor, constant: -26),
            notice.widthAnchor.constraint(equalTo: headerStack.widthAnchor, constant: -26),
        ])

        tabs.onSelect = { [weak self] i in self?.tab = i; self?.roast.tabs.select(i, notify: false); self?.showTabContent() }
        specView.onAnswer = { [weak self] answers in self?.act { self?.orchestrator.answerQuestions($0, answers: answers) } }
        specView.onApprove = { [weak self] in self?.act { self?.orchestrator.approveSpec($0) } }
        specView.onRequestChanges = { [weak self] text in self?.act { self?.orchestrator.requestChanges($0, feedback: text) } }
        specView.onEdit = { [weak self] version in
            guard let self, let id = self.selectedID else { return }
            self.onEditSpec?(self.orchestrator.store.specURL(flow: id, version: version))
        }
        codeView.onOpenSession = { [weak self] id in self?.onOpenSession?(id) }
        codeView.onOpenFile = { [weak self] path, line in
            guard let self, let coder = self.selected?.stage(.code)?.sessionID else { return }
            self.onOpenChangedFile?(self.orchestrator.currentSession(coder), path, line)
        }
        promptForCoderMessage = { [weak self] done in self?.askCoderAlert(done) }
        reviewView.onFixFindings = { [weak self] key in
            guard let self, let flow = self.selected,
                  let stored = self.reviews?.review(key: key) else { return }
            self.orchestrator.fixReviewFindings(flow.id, roundKey: key, findings: stored.findings)
        }
        reviewView.onSendBack = { [weak self] in self?.sendBackAgain() }
        reviewView.onOpenFinding = { [weak self] f in self?.onOpenFinding?(f) }
        reviewView.onStatus = { [weak self] key, id, status in
            guard let self else { return }
            try? self.reviews?.update(key: key) { r in
                if let i = r.findings.firstIndex(where: { $0.id == id }) { r.findings[i].status = status }
            }
            self.reviewView.reloadRound()
        }

        let content = ThemedView()
        content.fill = { $0.editor }
        // The detail pane: header, tabs and tab content on one rounded surface, which clips them at its corners.
        let right = ThemedView()
        right.fill = { $0.editor }
        right.cornerRadius = UI.Radius.large
        buildRoastTabsHost()
        for v in [header, roast.tabsHost, content, placeholder] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; right.addSubview(v) }
        for v in [specView, codeView, reviewView, activityView] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
            NSLayoutConstraint.activate([
                v.topAnchor.constraint(equalTo: content.topAnchor), v.bottomAnchor.constraint(equalTo: content.bottomAnchor),
                v.leadingAnchor.constraint(equalTo: content.leadingAnchor), v.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            ])
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: right.topAnchor), header.leadingAnchor.constraint(equalTo: right.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: right.trailingAnchor),
            roast.tabsHost.topAnchor.constraint(equalTo: header.bottomAnchor), roast.tabsHost.leadingAnchor.constraint(equalTo: right.leadingAnchor),
            roast.tabsHost.trailingAnchor.constraint(equalTo: right.trailingAnchor),
            content.topAnchor.constraint(equalTo: roast.tabsHost.bottomAnchor), content.leadingAnchor.constraint(equalTo: right.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: right.trailingAnchor), content.bottomAnchor.constraint(equalTo: right.bottomAnchor),
            placeholder.centerYAnchor.constraint(equalTo: right.centerYAnchor),
            placeholder.leadingAnchor.constraint(equalTo: right.leadingAnchor, constant: 24),
            placeholder.trailingAnchor.constraint(equalTo: right.trailingAnchor, constant: -24),
            right.widthAnchor.constraint(greaterThanOrEqualToConstant: 360),
        ])
        placeholder.alignment = .center

        split.isVertical = true
        split.delegate = self
        split.islandGap = UI.Space.s
        split.translatesAutoresizingMaskIntoConstraints = false
        split.addArrangedSubview(left)
        split.addArrangedSubview(right)
        split.setHoldingPriority(.init(260), forSubviewAt: 0)
        split.setHoldingPriority(.init(240), forSubviewAt: 1)
        addSubview(split)
        NSLayoutConstraint.activate([
            split.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UI.Space.s),
            split.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UI.Space.s),
            split.topAnchor.constraint(equalTo: topAnchor, constant: UI.Space.s),
            split.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -UI.Space.s),
            left.widthAnchor.constraint(equalToConstant: 250).withPriority(.init(400)),
        ])
    }

    // MARK: Refresh

    func applyListLook() { list.applyLook() }

    private func reload() {
        list.set(sortedFlows, selected: selectedID)
        roast.sidebarHeader.counts = FlowsRoastChrome.counts(sortedFlows)
        refreshDetail()
    }

    private func refreshDetail() {
        let f = selected
        for v in [header, roast.tabsHost, specView.superview!] as [NSView] { v.isHidden = f == nil }
        placeholder.isHidden = f != nil
        guard let f else { return }
        titleLabel.stringValue = f.title
        titleLabel.toolTip = f.task
        var meta = "base \(f.baseCommit.prefix(8)) · max \(f.maxRounds) round\(f.maxRounds == 1 ? "" : "s")"
        if f.pauseBetweenStages { meta += " · pauses between stages" }
        if let origin = f.taskOrigin { meta += " · \(origin.source == .jira ? "Jira" : "Task") \(origin.key)" }
        metaLabel.stringValue = meta
        usageView.update(flow: f)
        rail.update(flow: f, profiles: profiles, reportedModel: reportedModel)

        let running = FlowFormat.isRunning(f)
        let coder = f.stage(.code)?.sessionID
        let finished: Bool = { if case .finished = f.status { return true }; return false }()
        let visible: [String: Bool] = [
            "Continue": f.status == .paused,
            "Resume": f.status == .stopped || f.status == .needsUser(.nothingToReview) || { if case .failed = f.status { return true }; return false }(),
            "Stop": running,
            "Finish…": coder != nil && !running && !finished,
        ]
        for b in actionButtons where b.title == "Finish…" { b.style = f.status == .passed ? .primary : .secondary }
        roast.wantedActions = visible
        roast.finishPrimary = f.status == .passed
        refreshNotice(f)
        showTabContent()
        updateRailTimer()
    }

    /// Runs the rail timer only while the selected flow has a running stage and the panel is in a window.
    private func updateRailTimer() {
        let needed = window != nil && selected.map(FlowFormat.isRunning) == true
        if needed, railTimer == nil {
            railTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let f = self.selected, FlowFormat.isRunning(f) else { self?.updateRailTimer(); return }
                    self.rail.update(flow: f, profiles: self.profiles, reportedModel: self.reportedModel)
                }
            }
        } else if !needed, let t = railTimer {
            t.invalidate()
            railTimer = nil
        }
    }

    var railTimerRunning: Bool { railTimer != nil }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateRailTimer()
    }

    /// Sends the last round back with the findings as triaged in the Review tab (dismissed ones drop out).
    private func sendBackAgain() {
        guard let f = selected else { return }
        let key = f.stage(.review)?.rounds.last?.key
        let findings = key.flatMap { reviews?.review(key: $0) }?.findings
        if let findings, !findings.contains(where: FlowPrompts.isBlocking) {
            reviewView.showNote("Every blocking finding is dismissed; nothing to send back. Finish instead.")
            return
        }
        orchestrator.sendBackAgain(f.id, findings: findings)
    }

    private func refreshNotice(_ f: Flow) {
        noticeSession = nil
        var text: String?
        var color = RV.orange
        var cue: FlowStatusCue?
        switch f.status {
        case .needsUser(.agentWaiting):
            let stage = f.stages.first { $0.state == .running && $0.sessionID != nil }
            noticeSession = stage?.sessionID.map(orchestrator.currentSession)
            text = "The \(stage?.kind.agentName ?? "agent") is asking for permission or input."
            cue = FlowFormat.stageCue(.needsUser)
        case .needsUser(.roundLimit):
            text = "Review still finds blocking problems after \(f.maxRounds) round\(f.maxRounds == 1 ? "" : "s"). Send it back again, fix it by hand, or finish."
            cue = FlowFormat.stageCue(.needsUser)
        case .needsUser(.nothingToReview):
            text = "The coder changed no files, so there is nothing to review. Ask the coder to make the change, or Resume to review again."
            cue = FlowFormat.stageCue(.needsUser)
        case .failed(let message):
            text = message; color = RV.red; cue = FlowFormat.statusCue(f.status)
        case .stopped:
            text = "Stopped. Resume restarts the interrupted stage."; color = RV.secondary; cue = FlowFormat.statusCue(f.status)
        default: break
        }
        notice.isHidden = text == nil
        noticeLabel.stringValue = text ?? ""
        noticeLabel.textColor = color
        if let cue { noticeStatus.show(cue) }
        roast.wantsOpenSession = noticeSession != nil
        roast.wantsAsk = f.status == .needsUser(.nothingToReview)
        applyRoastHeader()
    }

    func showTabContent() {
        let views: [NSView] = [specView, codeView, reviewView, activityView]
        for (i, v) in views.enumerated() { v.isHidden = i != tab }
        let f = selected
        switch tab {
        case 0: specView.update(flow: f) { [weak self] v in f.flatMap { self?.orchestrator.store.spec(flow: $0.id, version: v) } }
        case 1:
            let o = orchestrator
            codeView.update(flow: f, profiles: profiles, sources: FlowCodeSources(
                currentSession: { o.currentSession($0) }, currentModel: { o.currentModel($0) },
                changedFiles: { await o.changedFiles($0) }, fileVersions: { await o.fileVersions($0, path: $1) }))
        case 2:
            reviewView.update(flow: f, review: { [reviews] key in reviews?.review(key: key) },
                              progress: f.flatMap { orchestrator.reviewProgress($0.id) })
        default: activityView.update(events: f?.events ?? [])
        }
    }

    // MARK: Actions

    private func act(_ f: (UUID) -> Void) { if let id = selectedID { f(id) } }

    @objc func newFlowTapped() { showNewFlow(task: nil) }
    @objc func continueTapped() { act { orchestrator.continueFlow($0) } }
    @objc func resumeTapped() { act { orchestrator.resume($0) } }
    @objc func stopTapped() { act { orchestrator.stop($0) } }
    @objc func finishTapped() { if let sid = selected?.stage(.code)?.sessionID { onFinish?(sid) } }
    @objc func noticeTapped() { if let sid = noticeSession { onOpenSession?(sid) } }
    @objc private func deleteTapped() { if let id = selectedID { confirmDelete(id) } }

    @objc func askCoderTapped() {
        guard let id = selectedID else { return }
        promptForCoderMessage { [weak self] text in
            guard let self, let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            self.orchestrator.askCoder(id, message: text)
        }
    }

    private func askCoderAlert(_ done: @escaping (String?) -> Void) {
        let form = FormPanel(title: "Ask the coder",
                             message: "The coder gets your message in its session; the review runs again when it finishes.",
                             fields: [.longText(height: 110)], confirm: "Send", width: 480)
        let go: (FormResult?) -> Void = { r in done(r?[0]) }
        if let window { form.begin(for: window, completion: go) } else { go(form.runModal()) }
    }

    /// The model the stage's session reports, once it has one.
    private func reportedModel(_ s: FlowStage) -> String? { s.sessionID.flatMap(orchestrator.currentModel) }

    private func menu(for id: UUID) -> NSMenu? {
        guard let f = flow(id) else { return nil }
        let menu = NSMenu()
        if let coder = f.stage(.code)?.sessionID {
            let open = NSMenuItem(title: "Open Coder Session in Agents", action: #selector(openCoderFromMenu(_:)), keyEquivalent: "")
            open.target = self; open.representedObject = orchestrator.currentSession(coder)
            menu.addItem(open)
            menu.addItem(.separator())
        }
        let delete = NSMenuItem(title: "Delete Flow…", action: #selector(deleteFromMenu(_:)), keyEquivalent: "")
        delete.target = self; delete.representedObject = id
        menu.addItem(delete)
        return menu
    }

    @objc private func openCoderFromMenu(_ item: NSMenuItem) { if let id = item.representedObject as? UUID { onOpenSession?(id) } }
    @objc private func deleteFromMenu(_ item: NSMenuItem) { if let id = item.representedObject as? UUID { confirmDelete(id) } }

    private func confirmDelete(_ id: UUID) {
        guard let f = flow(id) else { return }
        let alert = NSAlert()
        alert.messageText = "Delete “\(f.title)”?"
        alert.informativeText = "Stops anything the flow is running and removes its spec and history. The coder's session and worktree stay in Agents."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        let go: (NSApplication.ModalResponse) -> Void = { [weak self] r in
            guard r == .alertFirstButtonReturn else { return }
            Task { await self?.deleteFlow(id) }
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: go) } else { go(alert.runModal()) }
    }

    private var didPositionSplit = false
    public override func layout() {
        super.layout()
        if !didPositionSplit, split.bounds.width > 600 {
            didPositionSplit = true
            split.setPosition(250, ofDividerAt: 0)
        }
    }

    public func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        max(proposedMinimumPosition, 180)
    }
    public func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        min(proposedMaximumPosition, splitView.bounds.width - 360)
    }
}
