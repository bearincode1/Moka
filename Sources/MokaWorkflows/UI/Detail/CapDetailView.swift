import AppKit
import MokaCodeReview
import MokaCore

// MARK: - Repeat at its cap

/// A repeat waiting at its cap: "code-loop reached 3 passes without approval", and Run One More Pass, Continue Anyway
/// and Stop, enabled while the runner takes the choice (a repeat in a parallel branch waits for its siblings first).
@MainActor final class CapDetailView: NSView {
    let key: String
    private let runID: UUID
    private let runner: WorkflowRunner
    private let node: RepeatNode
    private let captionLabel = detailTitle()
    private let messageLabel = WrapLabel("", font: RV.sans(UI.Font.base), color: RV.text)
    private let noteLabel = WrapLabel(waitingForBranchesNote, font: RV.sans(UI.Font.body), color: RV.secondary)
    private let anotherButton = WorkflowButton(title: "Run One More Pass", style: .primary, size: .small, target: nil,
                                           action: nil)
    private let continueButton = WorkflowButton(title: "Continue Anyway", style: .secondary, size: .small, target: nil,
                                            action: nil)
    private let stopButton = WorkflowButton(title: "Stop", style: .secondary, size: .small, target: nil, action: nil)

    init(runner: WorkflowRunner, runID: UUID, key: String, node: RepeatNode) {
        self.runner = runner
        self.runID = runID
        self.key = key
        self.node = node
        super.init(frame: .zero)
        captionLabel.stringValue = executionCaption(node.title ?? node.id, key: key)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(execution: NodeExecution?) {
        messageLabel.stringValue = "▲ " + Self.capText(node, execution: execution)
        let choosable = runner.canChooseAtCap(runID, key: key)
        for button in [anotherButton, continueButton, stopButton] { button.isEnabled = choosable }
        noteLabel.isHidden = choosable || !runner.isWalking(runID)
    }

    /// "code-loop reached 3 passes without approval": the passes allowed so far (the cap and the passes the user
    /// added), and what the stop condition waited for.
    static func capText(_ node: RepeatNode, execution: NodeExecution?) -> String {
        let passes = node.maxIterations + (execution?.extraPasses ?? 0)
        let unmet: String
        switch node.stopCondition {
        case .verdict(.approved, _)?: unmet = "approval"
        case .verdict(.passed, _)?: unmet = "passing"
        default: unmet = "meeting its stop condition"
        }
        if execution?.changedNothing == true {
            return "\(node.id) changed nothing in pass \(execution?.pass ?? passes) and is still without \(unmet)"
        }
        return "\(node.id) reached \(passes) \(passes == 1 ? "pass" : "passes") without \(unmet)"
    }

    // MARK: Test hooks

    var message: String { String(messageLabel.stringValue.dropFirst(2)) }
    var buttonTitles: [String] { [anotherButton, continueButton, stopButton].map(\.title) }
    var runAnotherPassEnabled: Bool { anotherButton.isEnabled }
    var continueAnywayEnabled: Bool { continueButton.isEnabled }
    var stopEnabled: Bool { stopButton.isEnabled }
    var waitingNoteShown: Bool { !noteLabel.isHidden }
    var waitingNote: String { noteLabel.stringValue }
    func tapRunAnotherPass() { anotherTapped() }
    func tapContinueAnyway() { continueTapped() }
    func tapStop() { stopTapped() }

    // MARK: Actions

    @objc private func anotherTapped() { runner.runAnotherPass(runID, key: key) }
    @objc private func continueTapped() { runner.continueAnyway(runID, key: key) }
    @objc private func stopTapped() { runner.stop(runID) }

    // MARK: Layout

    private func build() {
        anotherButton.target = self
        anotherButton.action = #selector(anotherTapped)
        anotherButton.toolTip = "Allow one more pass and run it"
        continueButton.target = self
        continueButton.action = #selector(continueTapped)
        continueButton.toolTip = "End the loop as it is and go on with the run"
        stopButton.target = self
        stopButton.action = #selector(stopTapped)
        stopButton.toolTip = "Stop the run"
        noteLabel.isHidden = true
        let island = ReviewIsland([messageLabel, detailBar([noteLabel], [stopButton, continueButton, anotherButton])],
                                  spacing: 8)
        let column = NSStackView(views: [detailBar([captionLabel], []), island])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 8
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: topAnchor), column.leadingAnchor.constraint(equalTo: leadingAnchor),
            column.trailingAnchor.constraint(equalTo: trailingAnchor),
            column.arrangedSubviews[0].widthAnchor.constraint(equalTo: column.widthAnchor),
            island.leadingAnchor.constraint(equalTo: column.leadingAnchor, constant: 16),
            island.trailingAnchor.constraint(equalTo: column.trailingAnchor, constant: -16),
        ])
    }
}
