import AppKit
import IDEmCodeReview
import IDEmCore

/// A strip at the top of a tab: text on the left, controls on the right.
@MainActor private func tabBar(_ left: [NSView], _ right: [NSView]) -> NSStackView {
    let spacer = NSView(); spacer.setContentHuggingPriority(.init(1), for: .horizontal)
    let bar = NSStackView(views: left + [spacer] + right)
    bar.orientation = .horizontal
    bar.alignment = .centerY
    bar.spacing = 8
    bar.edgeInsets = NSEdgeInsets(top: 8, left: 16, bottom: 8, right: 12)
    bar.translatesAutoresizingMaskIntoConstraints = false
    return bar
}

@MainActor private func pinBelow(_ bar: NSView, _ body: NSView, in host: NSView) {
    for v in [bar, body] { v.translatesAutoresizingMaskIntoConstraints = false; host.addSubview(v) }
    NSLayoutConstraint.activate([
        bar.topAnchor.constraint(equalTo: host.topAnchor), bar.leadingAnchor.constraint(equalTo: host.leadingAnchor),
        bar.trailingAnchor.constraint(equalTo: host.trailingAnchor),
        body.topAnchor.constraint(equalTo: bar.bottomAnchor), body.leadingAnchor.constraint(equalTo: host.leadingAnchor),
        body.trailingAnchor.constraint(equalTo: host.trailingAnchor), body.bottomAnchor.constraint(equalTo: host.bottomAnchor),
    ])
}

/// The Code tab: the coder session's live transcript, or the files it changed against the base commit as a diff, and
/// "Open in Agents". A Xal coder's fix rounds run in new sessions: the tab follows the session answering now.
@MainActor final class FlowCodeView: NSView {
    enum Mode: Int { case transcript, changes }

    var onOpenSession: ((UUID) -> Void)?
    var makeSessionView: ((UUID) -> NSView?)?
    /// Open a changed file (relative to the coder's worktree) at a line.
    var onOpenFile: ((String, Int) -> Void)?
    private let caption = lineLabel(font: RV.mono(11), color: RV.secondary)
    private let modePicker = FlatPopUpButton()
    private let openButton = FlatButton(title: "Open in Agents", style: .secondary, size: .small, target: nil, action: nil)
    private let body = NSView()
    private let placeholder = WrapLabel("", font: RV.sans(UI.Font.base), color: RV.secondary)
    let changesView = ReviewChangesListView(frame: .zero)
    private var sessionID: UUID?
    private var sessionViews: [UUID: NSView] = [:]
    private(set) var shownSessionView: NSView?
    private(set) var mode = Mode.transcript
    private var flow: Flow?
    private var sources: FlowCodeSources?
    private var changesSignature = ""
    private var loadToken = 0
    private(set) var changedFiles: [FlowChangedFile] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        openButton.target = self; openButton.action = #selector(openTapped)
        modePicker.addItems(withTitles: ["Transcript", "Changes"])
        modePicker.target = self; modePicker.action = #selector(modeChosen)
        let bar = tabBar([modePicker, caption], [openButton])
        pinBelow(bar, body, in: self)
        changesView.isHidden = true
        changesView.onOpenFile = { [weak self] path, line in self?.onOpenFile?(path, line) }
        for v in [placeholder, changesView] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; body.addSubview(v) }
        NSLayoutConstraint.activate([
            placeholder.topAnchor.constraint(equalTo: body.topAnchor, constant: 14),
            placeholder.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 16),
            placeholder.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -16),
            changesView.topAnchor.constraint(equalTo: body.topAnchor), changesView.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            changesView.trailingAnchor.constraint(equalTo: body.trailingAnchor), changesView.bottomAnchor.constraint(equalTo: body.bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The session answering for the coder now (`sources.currentSession`), for "Open in Agents".
    var currentSessionID: UUID? { sessionID }

    func update(flow: Flow?, profiles: [AgentProfile], sources: FlowCodeSources) {
        self.flow = flow
        self.sources = sources
        let stage = flow?.stage(.code)
        let sid = stage?.sessionID.map(sources.currentSession)
        if let stage {
            let agent = profiles.first { $0.id == stage.choice.profileID }?.name ?? stage.choice.profileID
            let chosen = stage.choice.model?.isEmpty == false ? stage.choice.model : nil
            caption.stringValue = "Coder · \(agent) · \(sid.flatMap(sources.currentModel) ?? chosen ?? "default model")"
        } else { caption.stringValue = "" }
        openButton.isHidden = sid == nil
        modePicker.isHidden = stage?.sessionID == nil
        if mode == .changes { refreshChanges() }
        guard sid != sessionID || (sid != nil && shownSessionView == nil && makeSessionView != nil) else { return applyMode() }
        sessionID = sid
        shownSessionView?.removeFromSuperview()
        shownSessionView = nil
        if let sid, let view = sessionViews[sid] ?? makeSessionView?(sid) {
            sessionViews[sid] = view
            view.translatesAutoresizingMaskIntoConstraints = false
            body.addSubview(view, positioned: .below, relativeTo: changesView)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: body.topAnchor), view.leadingAnchor.constraint(equalTo: body.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: body.trailingAnchor), view.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            ])
            shownSessionView = view
        }
        applyMode()
    }

    func showMode(_ m: Mode) {
        mode = m
        modePicker.selectItem(at: m.rawValue)
        if m == .changes { changesSignature = ""; refreshChanges() }
        applyMode()
    }

    private func applyMode() {
        let changes = mode == .changes && flow?.stage(.code)?.sessionID != nil
        changesView.isHidden = !changes
        shownSessionView?.isHidden = changes
        if changes {
            placeholder.isHidden = true
        } else if shownSessionView != nil {
            placeholder.isHidden = true
        } else {
            placeholder.isHidden = false
            placeholder.stringValue = flow?.stage(.code)?.sessionID == nil ? "The coder starts once the spec is approved."
                : "Open the session in Agents to see its transcript."
        }
    }

    /// Reloads the changed files when the flow moved on (a turn or a review ended), not on every refresh.
    private func refreshChanges() {
        guard let flow, let sources else { return }
        let sig = "\(flow.id)|\(flow.status)|\(flow.events.count)"
        guard sig != changesSignature else { return }
        changesSignature = sig
        loadToken += 1
        let token = loadToken
        let id = flow.id
        changesView.loadContents = { file in await sources.fileVersions(id, file.path) }
        Task { [weak self] in
            let files = await sources.changedFiles(id)
            guard let self, token == self.loadToken else { return }
            self.changedFiles = files
            let diff = ReviewDiff(files: files.map {
                ReviewDiffFile(oldPath: $0.path, newPath: $0.path, hunks: [], additions: $0.additions, deletions: $0.deletions,
                               isNew: $0.status == "A", isDeleted: $0.status == "D", isRenamed: false, isBinary: false, section: "")
            })
            self.changesView.update(diff: diff, findings: [], message: files.isEmpty ? "The coder has not changed any files yet." : nil)
            self.modePicker.item(at: Mode.changes.rawValue)?.title = files.isEmpty ? "Changes" : "Changes · \(files.count)"
        }
    }

    @objc private func modeChosen() { showMode(Mode(rawValue: modePicker.indexOfSelectedItem) ?? .transcript) }
    @objc private func openTapped() { if let sessionID { onOpenSession?(sessionID) } }
}

/// What the Code tab reads from the orchestrator.
@MainActor struct FlowCodeSources {
    var currentSession: (UUID) -> UUID
    var currentModel: (UUID) -> String?
    var changedFiles: (UUID) async -> [FlowChangedFile]
    var fileVersions: (UUID, String) async -> (old: String, new: String)?
}

/// The Review tab: the review brief of the chosen round, a round picker, and "Send back again" at the round limit.
@MainActor final class FlowReviewView: NSView {
    var onSendBack: (() -> Void)?
    var onFixFindings: ((String) -> Void)?
    var onOpenFinding: ((ReviewFinding) -> Void)?
    /// A finding's status changed: review key, finding id, status.
    var onStatus: ((String, String, FindingStatus) -> Void)?
    let overview = ReviewOverviewView(frame: .zero)
    private let picker = FlatPopUpButton()
    private let status = FlowStatusView()
    private let caption = lineLabel(font: RV.mono(11), color: RV.secondary)
    private let fixFindings = FlatButton(title: "Fix review findings", style: .primary, size: .small, target: nil, action: nil)
    private let sendBack = FlatButton(title: "Send back again", style: .primary, size: .small, target: nil, action: nil)
    private let placeholder = WrapLabel("", font: RV.sans(UI.Font.base), color: RV.secondary)
    private var flowID: UUID?
    private var displayedRounds: [FlowReviewRound] = []
    private var round = 0
    private var review: (String) -> StoredReview? = { _ in nil }
    private var flow: Flow?
    private var shownKey: String?

    override init(frame: NSRect) {
        super.init(frame: frame)
        overview.showsActions = false
        overview.onSelectFinding = { [weak self] f in self?.onOpenFinding?(f) }
        overview.onStatus = { [weak self] id, status, _ in
            guard let self, let key = self.shownKey else { return }
            self.onStatus?(key, id, status)
        }
        picker.target = self; picker.action = #selector(roundChosen)
        sendBack.target = self; sendBack.action = #selector(sendBackTapped)
        sendBack.toolTip = "Send the blocking findings to the coder for one more round"
        fixFindings.target = self
        fixFindings.action = #selector(fixFindingsTapped)
        let bar = tabBar([picker, status, caption], [sendBack, fixFindings])
        let body = NSView()
        pinBelow(bar, body, in: self)
        for v in [overview, placeholder] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; body.addSubview(v) }
        NSLayoutConstraint.activate([
            overview.topAnchor.constraint(equalTo: body.topAnchor), overview.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            overview.trailingAnchor.constraint(equalTo: body.trailingAnchor), overview.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            placeholder.topAnchor.constraint(equalTo: body.topAnchor, constant: 14),
            placeholder.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 16),
            placeholder.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -16),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    var roundTitles: [String] { picker.itemTitles }
    var captionText: String { caption.stringValue }
    var sendBackVisible: Bool { !sendBack.isHidden }
    var fixFindingsVisible: Bool { !fixFindings.isHidden }

    func selectRound(_ number: Int) {
        picker.selectItem(withTag: number)
        roundChosen()
    }

    /// `progress` is the running review's progress line ("Analyzing batch 2 of 4"), when it reports one.
    func update(flow: Flow?, review: @escaping (String) -> StoredReview?, progress: String? = nil) {
        self.review = review
        self.flow = flow
        let rounds = flow?.stage(.review)?.rounds ?? []
        if flow?.id != flowID || rounds != displayedRounds {
            if flow?.id != flowID || rounds.count != displayedRounds.count { round = rounds.count }
            flowID = flow?.id
            displayedRounds = rounds
            picker.removeAllItems()
            for (i, r) in rounds.enumerated().reversed() {
                var title = "Round \(i + 1) · "
                title += r.blocking == 0 ? "no blocking findings" : "\(r.blocking) blocking"
                if r.sentBack { title += " · sent back" }
                picker.addItem(withTitle: title)
                picker.lastItem?.tag = i + 1
            }
            picker.selectItem(withTag: round)
        }
        picker.isHidden = rounds.isEmpty
        sendBack.isHidden = flow?.status != .needsUser(.roundLimit)
        if flow?.stage(.review)?.state == .running {
            status.isHidden = false
            status.show(FlowFormat.stageCue(.running))
            caption.stringValue = "round \(rounds.count + 1) running" + (progress.map { " · \($0)" } ?? "…")
            caption.textColor = RV.accent
        } else if flow?.status == .needsUser(.roundLimit) {
            status.isHidden = false
            status.show(FlowFormat.stageCue(.needsUser))
            caption.stringValue = "round limit reached (\(flow?.maxRounds ?? 0))"
            caption.textColor = RV.orange
        } else if flow?.status == .needsUser(.nothingToReview) {
            status.isHidden = false
            status.show(FlowFormat.stageCue(.needsUser))
            caption.stringValue = "the coder changed no files"
            caption.textColor = RV.orange
        } else {
            status.isHidden = true
            caption.stringValue = ""
        }
        show()
    }

    private func show() {
        let rounds = flow?.stage(.review)?.rounds ?? []
        shownKey = (round >= 1 && round <= rounds.count) ? rounds[round - 1].key : nil
        let stored = shownKey.flatMap(review)
        fixFindings.isHidden = flow?.status != .passed || round != rounds.count
            || rounds.last?.sentBack != false || stored?.findings.contains(where: { $0.status != .rejected }) != true
        overview.isHidden = stored == nil
        placeholder.isHidden = stored != nil
        if let stored {
            let card = ReviewScorecardBuilder.build(findings: stored.findings, summary: stored.summary, coverage: stored.coverage,
                                                     stats: stored.stats, ciStatus: stored.ciStatus)
            overview.update(review: stored, scorecard: card, stale: false, busy: false, postable: 0)
        } else {
            placeholder.stringValue = rounds.isEmpty ? (flow?.stage(.review)?.state == .running
                ? "The first review is running." : "The review runs once the coder finishes.")
                : "The stored review of this round is missing."
        }
    }

    func reloadRound() { show() }

    @objc private func fixFindingsTapped() {
        guard !fixFindings.isHidden, let shownKey else { return }
        onFixFindings?(shownKey)
    }

    @objc private func roundChosen() { round = picker.selectedTag(); show() }
    /// Sends the round back to the coder (the button; also a test hook).
    func sendBackAgain() { onSendBack?() }
    @objc private func sendBackTapped() { sendBackAgain() }

    /// A one-line note in the caption (e.g. why nothing was sent back).
    func showNote(_ text: String) {
        caption.stringValue = text
        caption.textColor = RV.orange
    }
}
