import AppKit
import MokaAgents
import MokaCodeReview
import MokaCore
import MokaGit

// MARK: - Review

/// A review execution: its stored review as the review brief (as the Flows review tab shows it), the verdict in the
/// caption. With nothing to review, or with files the reviewer could not read: what happened, and Ask the coder (the
/// latest write step's session), Review Again and Skip (Approve Anyway for an incomplete review), enabled while the
/// runner takes the choice (a review in a parallel branch waits for its siblings first).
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
    private static let nothingMessage = "There are no reviewable changes yet. Ask the coder to make the change, then review again, or skip."
    private let messageLabel = WrapLabel(nothingMessage, font: RV.sans(UI.Font.base), color: RV.text)
    private let askButton = WorkflowButton(title: "Ask the Coder", style: .secondary, size: .small, target: nil, action: nil)
    private let againButton = WorkflowButton(title: "Review Again", style: .secondary, size: .small, target: nil, action: nil)
    private let skipButton = WorkflowButton(title: "Skip", style: .primary, size: .small, target: nil, action: nil)
    private let noteLabel = WrapLabel(waitingForBranchesNote, font: RV.sans(UI.Font.body), color: RV.secondary)
    private lazy var choiceIsland = ReviewIsland([messageLabel,
                                                   detailBar([noteLabel], [askButton, againButton, skipButton])],
                                                  spacing: 8)
    private var run: WorkflowRun?
    private var execution: NodeExecution?
    /// Whether the review (or its placeholder) was shown once; afterwards only a changed execution reloads it.
    private var shown = false
    private var coderSession: UUID?
    private var snippets: Task<Void, Never>?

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
        let nothing = execution?.needs == .nothingToReview, incomplete = execution?.needs == .reviewIncomplete
        choiceIsland.isHidden = !nothing && !incomplete
        messageLabel.stringValue = incomplete
            ? "The reviewer found nothing blocking in what it read. \(execution?.error ?? "Some changed files were not reviewed.") "
                + "Check them yourself and approve, or review again."
            : Self.nothingMessage
        skipButton.title = incomplete ? "Approve Anyway" : "Skip"
        coderSession = runner.latestWriteSession(runID)
        let resolvable = runner.canResolveReview(runID, key: key)
        askButton.isEnabled = resolvable && coderSession != nil
        againButton.isEnabled = resolvable
        skipButton.isEnabled = resolvable
        noteLabel.isHidden = resolvable || !runner.isWalking(runID)
        if nothing {
            stateLabel.stringValue = "no reviewable changes"
            stateLabel.textColor = RV.orange
        } else if incomplete {
            stateLabel.stringValue = "not everything was reviewed"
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

    /// The code shown under the opened findings.
    var snippetsForTesting: [String] { overview.snippetsForTesting }
    /// Whether the review asks the user how to go on.
    var choiceShown: Bool { !choiceIsland.isHidden }
    var nothingToReviewShown: Bool { choiceShown && execution?.needs == .nothingToReview }
    var skipTitle: String { skipButton.title }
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
        let finished = execution?.state == .done || execution?.needs == .reviewIncomplete
        let stored = finished ? execution?.reviewKey.flatMap(runner.storedReview) : nil
        overview.isHidden = stored == nil
        placeholder.isHidden = stored != nil
        placeholder.working = stored == nil && execution?.state == .running
        if let stored {
            let card = ReviewScorecardBuilder.build(findings: stored.findings, summary: stored.summary,
                                                    coverage: stored.coverage, stats: stored.stats,
                                                    ciStatus: stored.ciStatus)
            overview.update(review: stored, scorecard: card, stale: false, busy: false, postable: 0)
            showSnippets(stored, card)
            return
        }
        switch execution?.state {
        case .running?: placeholder.stringValue = "The review is running."
        case .done? where execution?.verdict == .changesRequested && execution?.reviewKey == nil:
            placeholder.stringValue = "Not reviewed in this pass: a check failed, so the changes went back to the coder first."
        case .done? where execution?.verdict == nil: placeholder.stringValue = "Skipped: there was nothing to review."
        case .done?: placeholder.stringValue = "The stored review is missing."
        case .failed?: placeholder.stringValue = execution?.error ?? "The review failed."
        case nil, .pending?: placeholder.stringValue = "The review runs when the run reaches it."
        default: placeholder.stringValue = ""
        }
    }

    /// The code each finding is about, from the files as they are now.
    private func showSnippets(_ review: StoredReview, _ card: ReviewScorecard) {
        snippets?.cancel()
        guard let run, let worktree = run.worktree else { return }
        let git = runner.git, base = run.baseCommit
        snippets = Task { [weak self] in
            var files: [ReviewDiffFile] = []
            for path in Set(review.findings.filter(\.anchored).map(\.file)).sorted() {
                let versions = await git.fileVersions(base: base, worktree: worktree, path: path)
                guard !Task.isCancelled else { return }
                if UncomparedFile.reason(old: versions.old, new: versions.new) == nil {
                    files.append(ReviewDiffFile(path: path, old: versions.old, new: versions.new))
                }
            }
            guard let self, !files.isEmpty, !Task.isCancelled else { return }
            self.overview.update(review: review, scorecard: card, stale: false, busy: false, postable: 0, diff: ReviewDiff(files: files))
        }
    }

    @objc private func askTapped() { if let coderSession { onOpenSession?(coderSession) } }
    @objc private func againTapped() { runner.reviewAgain(runID, key: key) }
    @objc private func skipTapped() { runner.skip(runID, key: key) }

    // MARK: Layout

    private func build() {
        overview.showsActions = false
        overview.openTip = "Open in Editor"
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
        choiceIsland.isHidden = true

        let column = NSStackView(views: [detailBar([captionLabel], [stateLabel]), choiceIsland])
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
            choiceIsland.leadingAnchor.constraint(equalTo: column.leadingAnchor, constant: 16),
            choiceIsland.trailingAnchor.constraint(equalTo: column.trailingAnchor, constant: -16),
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
