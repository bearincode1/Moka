import AppKit
import MokaAgents
import MokaCodeReview
import MokaCore

// MARK: - Review

/// A review execution: its stored review as the review brief (as the Flows review tab shows it), the verdict in the
/// caption. With nothing to review: what happened, and Ask the coder (the latest write step's session), Review Again
/// and Skip, enabled while the runner takes the choice (a review in a parallel branch waits for its siblings first).
@MainActor final class ReviewDetailView: NSView {
    var onOpenSession: ((UUID) -> Void)?
    /// Open a file (absolute path) at a 1-based line.
    var onOpenFile: ((String, Int) -> Void)?
    let key: String
    private let runID: UUID
    private let runner: WorkflowRunner
    private let captionLabel = detailTitle()
    private let stateLabel = lineLabel(font: RV.mono(11), color: RV.secondary)
    private let overview = ReviewOverviewView(frame: .zero)
    let placeholder = DetailPlaceholder(font: RV.sans(UI.Font.base))
    private let messageLabel = WrapLabel("There are no reviewable changes yet. Ask the coder to make the change, then "
                                         + "review again, or skip.",
                                         font: RV.sans(UI.Font.base), color: RV.text)
    private let askButton = WorkflowButton(title: "Ask the coder", style: .secondary, size: .small, target: nil, action: nil)
    private let againButton = WorkflowButton(title: "Review Again", style: .secondary, size: .small, target: nil, action: nil)
    private let skipButton = WorkflowButton(title: "Skip", style: .primary, size: .small, target: nil, action: nil)
    private let noteLabel = WrapLabel(waitingForBranchesNote, font: RV.sans(UI.Font.body), color: RV.secondary)
    private lazy var nothingIsland = ReviewIsland([messageLabel,
                                                   detailBar([noteLabel], [askButton, againButton, skipButton])],
                                                  spacing: 8)
    private var run: WorkflowRun?
    private var execution: NodeExecution?
    /// Whether the review (or its placeholder) was shown once; afterwards only a changed execution reloads it.
    private var shown = false
    private var coderSession: UUID?

    init(runner: WorkflowRunner, runID: UUID, key: String, node: ReviewNode) {
        self.runner = runner
        self.runID = runID
        self.key = key
        super.init(frame: .zero)
        captionLabel.stringValue = executionCaption(node.title ?? node.id, key: key)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(run: WorkflowRun, execution: NodeExecution?) {
        self.run = run
        let nothing = execution?.needs == .nothingToReview
        nothingIsland.isHidden = !nothing
        coderSession = runner.latestWriteSession(runID)
        let resolvable = runner.canResolveReview(runID, key: key)
        askButton.isEnabled = resolvable && coderSession != nil
        againButton.isEnabled = resolvable
        skipButton.isEnabled = resolvable
        noteLabel.isHidden = resolvable || !runner.isWalking(runID)
        if nothing {
            stateLabel.stringValue = "no reviewable changes"
            stateLabel.textColor = RV.orange
        } else {
            switch execution?.state {
            case .running?:
                stateLabel.stringValue = "◐ reviewing…"
                stateLabel.textColor = RV.accent
            case .done? where execution?.verdict != nil:
                let (word, color) = WorkflowStyle.verdictText(execution?.verdict)
                stateLabel.stringValue = word
                stateLabel.textColor = color
            default:
                stateLabel.stringValue = ""
            }
        }
        guard execution != self.execution || !shown else { return }
        shown = true
        self.execution = execution
        showReview()
    }

    // MARK: Test hooks

    var nothingToReviewShown: Bool { !nothingIsland.isHidden }
    var messageText: String { messageLabel.stringValue }
    var askCoderEnabled: Bool { askButton.isEnabled }
    var reviewAgainEnabled: Bool { againButton.isEnabled }
    var skipEnabled: Bool { skipButton.isEnabled }
    var waitingNoteShown: Bool { !noteLabel.isHidden }
    /// Whether the stored review's brief is shown.
    var showsReview: Bool { !overview.isHidden }
    /// The titles of the buttons in the brief (the finding cards' included).
    var briefButtonTitles: [String] {
        func buttons(_ v: NSView) -> [WorkflowButton] { ((v as? WorkflowButton).map { [$0] } ?? []) + v.subviews.flatMap(buttons) }
        return buttons(overview).map(\.title)
    }
    func tapAskCoder() { askTapped() }
    func tapReviewAgain() { againTapped() }
    func tapSkip() { skipTapped() }

    // MARK: Content

    private func showReview() {
        let stored = execution?.state == .done ? execution?.reviewKey.flatMap(runner.storedReview) : nil
        overview.isHidden = stored == nil
        placeholder.isHidden = stored != nil
        placeholder.working = stored == nil && execution?.state == .running
        if let stored {
            let card = ReviewScorecardBuilder.build(findings: stored.findings, summary: stored.summary,
                                                    coverage: stored.coverage, stats: stored.stats,
                                                    ciStatus: stored.ciStatus)
            overview.update(review: stored, scorecard: card, stale: false, busy: false, postable: 0)
            return
        }
        switch execution?.state {
        case .running?: placeholder.stringValue = "The review is running."
        case .done? where execution?.verdict == nil: placeholder.stringValue = "Skipped: there was nothing to review."
        case .done?: placeholder.stringValue = "The stored review is missing."
        case .failed?: placeholder.stringValue = execution?.error ?? "The review failed."
        case nil, .pending?: placeholder.stringValue = "The review runs when the run reaches it."
        default: placeholder.stringValue = ""
        }
    }

    @objc private func askTapped() { if let coderSession { onOpenSession?(coderSession) } }
    @objc private func againTapped() { runner.reviewAgain(runID, key: key) }
    @objc private func skipTapped() { runner.skip(runID, key: key) }

    // MARK: Layout

    private func build() {
        overview.showsActions = false
        overview.showsFindingActions = false // no one records the decisions on a workflow's review
        overview.onSelectFinding = { [weak self] f in
            guard let worktree = self?.run?.worktree else { return }
            self?.onOpenFile?((worktree as NSString).appendingPathComponent(f.file), max(1, f.line))
        }
        askButton.target = self
        askButton.action = #selector(askTapped)
        askButton.toolTip = "Open the coder's session to ask for the change"
        againButton.target = self
        againButton.action = #selector(againTapped)
        skipButton.target = self
        skipButton.action = #selector(skipTapped)
        nothingIsland.isHidden = true

        let column = NSStackView(views: [detailBar([captionLabel], [stateLabel]), nothingIsland])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 8
        let body = NSView()
        for v in [column, body] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        for v in [overview, placeholder] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            body.addSubview(v)
        }
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: topAnchor), column.leadingAnchor.constraint(equalTo: leadingAnchor),
            column.trailingAnchor.constraint(equalTo: trailingAnchor),
            column.arrangedSubviews[0].widthAnchor.constraint(equalTo: column.widthAnchor),
            nothingIsland.leadingAnchor.constraint(equalTo: column.leadingAnchor, constant: 16),
            nothingIsland.trailingAnchor.constraint(equalTo: column.trailingAnchor, constant: -16),
            body.topAnchor.constraint(equalTo: column.bottomAnchor, constant: 4),
            body.leadingAnchor.constraint(equalTo: leadingAnchor), body.trailingAnchor.constraint(equalTo: trailingAnchor),
            body.bottomAnchor.constraint(equalTo: bottomAnchor),
            overview.topAnchor.constraint(equalTo: body.topAnchor), overview.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            overview.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            overview.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            placeholder.topAnchor.constraint(equalTo: body.topAnchor, constant: 14),
            placeholder.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 16),
            placeholder.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -16),
        ])
    }
}
