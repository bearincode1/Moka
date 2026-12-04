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

/// The Code tab: the coder session's live transcript and "Open in Agents".
@MainActor final class FlowCodeView: NSView {
    var onOpenSession: ((UUID) -> Void)?
    var makeSessionView: ((UUID) -> NSView?)?
    private let caption = lineLabel(font: RV.mono(11), color: RV.secondary)
    private let openButton = FlatButton(title: "Open in Agents", style: .secondary, size: .small, target: nil, action: nil)
    private let body = NSView()
    private let placeholder = WrapLabel("", font: RV.sans(UI.Font.base), color: RV.secondary)
    private var sessionID: UUID?
    private var sessionViews: [UUID: NSView] = [:]
    private(set) var shownSessionView: NSView?

    override init(frame: NSRect) {
        super.init(frame: frame)
        openButton.target = self; openButton.action = #selector(openTapped)
        let bar = tabBar([caption], [openButton])
        pinBelow(bar, body, in: self)
        body.addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.topAnchor.constraint(equalTo: body.topAnchor, constant: 14),
            placeholder.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 16),
            placeholder.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -16),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(flow: Flow?, profiles: [AgentProfile]) {
        let stage = flow?.stage(.code)
        let sid = stage?.sessionID
        if let stage {
            let agent = profiles.first { $0.id == stage.choice.profileID }?.name ?? stage.choice.profileID
            caption.stringValue = "Coder · \(agent) · \(stage.choice.model ?? "default model")"
        } else { caption.stringValue = "" }
        openButton.isHidden = sid == nil
        guard sid != sessionID || (sid != nil && shownSessionView == nil && makeSessionView != nil) else { return }
        sessionID = sid
        shownSessionView?.removeFromSuperview()
        shownSessionView = nil
        if let sid, let view = sessionViews[sid] ?? makeSessionView?(sid) {
            sessionViews[sid] = view
            view.translatesAutoresizingMaskIntoConstraints = false
            body.addSubview(view)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: body.topAnchor), view.leadingAnchor.constraint(equalTo: body.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: body.trailingAnchor), view.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            ])
            shownSessionView = view
            placeholder.isHidden = true
        } else {
            placeholder.isHidden = false
            placeholder.stringValue = sid == nil ? "The coder starts once the spec is approved."
                : "Open the session in Agents to see its transcript."
        }
    }

    @objc private func openTapped() { if let sessionID { onOpenSession?(sessionID) } }
}

/// The Review tab: the review brief of the chosen round, a round picker, and "Send back again" at the round limit.
@MainActor final class FlowReviewView: NSView {
    var onSendBack: (() -> Void)?
    var onOpenFinding: ((ReviewFinding) -> Void)?
    /// A finding's status changed: review key, finding id, status.
    var onStatus: ((String, String, FindingStatus) -> Void)?
    let overview = ReviewOverviewView(frame: .zero)
    private let picker = FlatPopUpButton()
    private let caption = lineLabel(font: RV.mono(11), color: RV.secondary)
    private let sendBack = FlatButton(title: "Send back again", style: .primary, size: .small, target: nil, action: nil)
    private let placeholder = WrapLabel("", font: RV.sans(UI.Font.base), color: RV.secondary)
    private var flowID: UUID?
    private var roundCount = -1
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
        let bar = tabBar([picker, caption], [sendBack])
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
    var sendBackVisible: Bool { !sendBack.isHidden }

    func update(flow: Flow?, review: @escaping (String) -> StoredReview?) {
        self.review = review
        self.flow = flow
        let rounds = flow?.stage(.review)?.rounds ?? []
        if flow?.id != flowID || rounds.count != roundCount {
            flowID = flow?.id
            roundCount = rounds.count
            round = rounds.count // the latest round on a new result
            picker.removeAllItems()
            for (i, r) in rounds.enumerated().reversed() {
                var title = "Round \(i + 1) · "
                title += r.blocking == 0 ? "clean" : "\(r.blocking) blocking"
                if r.sentBack { title += " · sent back" }
                picker.addItem(withTitle: title)
                picker.lastItem?.tag = i + 1
            }
            picker.selectItem(withTag: round)
        }
        picker.isHidden = rounds.isEmpty
        sendBack.isHidden = flow?.status != .needsUser(.roundLimit)
        if flow?.stage(.review)?.state == .running {
            caption.stringValue = "◐ round \(rounds.count + 1) running…"
            caption.textColor = RV.accent
        } else if flow?.status == .needsUser(.roundLimit) {
            caption.stringValue = "round limit reached (\(flow?.maxRounds ?? 0))"
            caption.textColor = RV.orange
        } else if flow?.status == .needsUser(.nothingToReview) {
            caption.stringValue = "the coder changed no files"
            caption.textColor = RV.orange
        } else {
            caption.stringValue = ""
        }
        show()
    }

    private func show() {
        let rounds = flow?.stage(.review)?.rounds ?? []
        shownKey = (round >= 1 && round <= rounds.count) ? rounds[round - 1].key : nil
        let stored = shownKey.flatMap(review)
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
