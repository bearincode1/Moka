import AppKit
import IDEmCore

/// The Overview tab: score, monitors, the agent's own risk band, the summary and the findings list.
@MainActor final class ReviewOverviewView: NSView {
    var onRun: (() -> Void)?
    var onCancel: (() -> Void)?
    var onPost: (() -> Void)?
    var onSelectFinding: ((ReviewFinding) -> Void)?
    var onStatus: ((String, FindingStatus, String?) -> Void)?

    private let gauge = ScoreGaugeView()
    private let readinessLabel = NSTextField(labelWithString: "")
    private let advisoryLabel = NSTextField(labelWithString: "Advisory · not calibrated")
    private let runButton = NSButton(title: "Run AI Review", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private let progressLabel = NSTextField(wrappingLabelWithString: "")
    private let staleLabel = NSTextField(wrappingLabelWithString: "")
    private let monitorRow = NSStackView()
    private let monitorDetail = NSTextField(wrappingLabelWithString: "")
    private let riskLabel = NSTextField(wrappingLabelWithString: "")
    private let summaryView = NSTextView()
    private let summaryScroll = NSScrollView()
    private let findingsTable = ReviewTextTable(columns: [("Severity", 76), ("Finding", 300), ("Where", 170),
                                                          ("Status", 110)], rowHeight: 30)
    private let acceptButton = NSButton(title: "Accept", target: nil, action: nil)
    private let editButton = NSButton(title: "Edit…", target: nil, action: nil)
    private let rejectButton = NSButton(title: "Reject", target: nil, action: nil)
    private let postButton = NSButton(title: "Post selected", target: nil, action: nil)

    private var findings: [ReviewFinding] = []
    private var selectedFindingID: String?
    private var readOnly = false
    private var scorecard: ReviewScorecard?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        readinessLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        advisoryLabel.font = .systemFont(ofSize: 10)
        advisoryLabel.textColor = .secondaryLabelColor
        progressLabel.font = .systemFont(ofSize: 11)
        progressLabel.textColor = .secondaryLabelColor
        staleLabel.font = .systemFont(ofSize: 11, weight: .medium)
        staleLabel.textColor = .systemOrange
        staleLabel.isHidden = true
        monitorDetail.font = .systemFont(ofSize: 11)
        monitorDetail.textColor = .secondaryLabelColor
        riskLabel.font = .systemFont(ofSize: 12)

        for b in [runButton, cancelButton, acceptButton, editButton, rejectButton, postButton] {
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.font = .systemFont(ofSize: 11)
            b.target = self
        }
        runButton.action = #selector(runTapped)
        cancelButton.action = #selector(cancelTapped)
        acceptButton.action = #selector(acceptTapped)
        editButton.action = #selector(editTapped)
        rejectButton.action = #selector(rejectTapped)
        postButton.action = #selector(postTapped)

        monitorRow.orientation = .horizontal
        monitorRow.spacing = 6
        for kind in MonitorKind.allCases {
            let b = NSButton(title: kind.displayName, target: self, action: #selector(monitorTapped(_:)))
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.font = .systemFont(ofSize: 11)
            b.identifier = NSUserInterfaceItemIdentifier(kind.rawValue)
            monitorRow.addArrangedSubview(b)
        }

        summaryView.isEditable = false
        summaryView.isSelectable = true
        summaryView.drawsBackground = false
        summaryView.font = .systemFont(ofSize: 12)
        summaryView.textContainerInset = NSSize(width: 4, height: 4)
        summaryView.isVerticallyResizable = true
        summaryView.isHorizontallyResizable = false
        summaryView.autoresizingMask = [.width]
        summaryView.textContainer?.widthTracksTextView = true
        summaryScroll.documentView = summaryView
        summaryScroll.hasVerticalScroller = true
        summaryScroll.borderType = .bezelBorder
        summaryScroll.translatesAutoresizingMaskIntoConstraints = false
        summaryScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 70).isActive = true

        findingsTable.onSelect = { [weak self] row in
            guard let self else { return }
            self.selectedFindingID = row.flatMap { $0 < self.findings.count ? self.findings[$0].id : nil }
            self.updateButtons()
            if let row, row < self.findings.count { self.onSelectFinding?(self.findings[row]) }
        }
        findingsTable.heightAnchor.constraint(greaterThanOrEqualToConstant: 110).isActive = true

        let scoreText = NSStackView(views: [readinessLabel, advisoryLabel, progressLabel])
        scoreText.orientation = .vertical
        scoreText.alignment = .leading
        scoreText.spacing = 2
        let buttons = NSStackView(views: [runButton, cancelButton])
        buttons.orientation = .horizontal
        buttons.spacing = 6
        let top = NSStackView(views: [gauge, scoreText, buttons])
        top.orientation = .horizontal
        top.alignment = .centerY
        top.spacing = 12

        let decisionButtons = NSStackView(views: [acceptButton, editButton, rejectButton])
        decisionButtons.orientation = .horizontal
        decisionButtons.spacing = 6
        let decisionRow = NSStackView(views: [decisionButtons, postButton])
        decisionRow.orientation = .horizontal
        decisionRow.spacing = 12

        let stack = NSStackView(views: [top, staleLabel, monitorRow, monitorDetail,
                                        sectionLabel("AI assessment"), riskLabel,
                                        sectionLabel("Summary"), summaryScroll,
                                        sectionLabel("Findings"), findingsTable, decisionRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.distribution = .fill
        stack.spacing = 5
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        for v in [top, staleLabel, monitorRow, monitorDetail, riskLabel, summaryScroll, findingsTable, decisionRow] as [NSView] {
            v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16).isActive = true
        }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        findingsTable.setContentHuggingPriority(.init(1), for: .vertical)
        updateButtons()
    }

    private func sectionLabel(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text.uppercased())
        l.font = .systemFont(ofSize: 10, weight: .semibold)
        l.textColor = .secondaryLabelColor
        return l
    }

    // MARK: State

    func update(review: StoredReview?, scorecard: ReviewScorecard?, stale: Bool, busy: Bool, postable: Int) {
        self.scorecard = scorecard
        findings = review?.findings ?? []
        readOnly = stale
        if let id = selectedFindingID, !findings.contains(where: { $0.id == id }) { selectedFindingID = nil }

        gauge.score = scorecard?.score
        gauge.color = Self.color(for: scorecard?.readiness ?? .unavailable)
        readinessLabel.stringValue = review == nil ? "No AI review yet"
            : (scorecard?.readiness.displayName ?? "Not scored")
        readinessLabel.textColor = Self.color(for: scorecard?.readiness ?? .unavailable)
        advisoryLabel.isHidden = scorecard?.score == nil
        progressLabel.stringValue = ""
        runButton.isEnabled = !busy
        cancelButton.isEnabled = busy
        runButton.title = review == nil ? "Run AI Review" : "Run AI Review Again"

        staleLabel.stringValue = "This review was made on an older revision. Findings are read-only; run the review again to post."
        staleLabel.isHidden = !stale

        for case let b as NSButton in monitorRow.arrangedSubviews {
            guard let kind = MonitorKind(rawValue: b.identifier?.rawValue ?? "") else { continue }
            let monitor = scorecard?.monitor(kind)
            b.title = "\(kind.displayName): \(monitor?.level.displayName ?? "N/A")"
            b.contentTintColor = Self.color(for: monitor?.level ?? .unavailable)
        }
        monitorDetail.stringValue = ""

        if let review {
            var risk = "\(review.riskLabel) · \(review.risk)/100 advisory risk"
            if !review.riskRationale.isEmpty { risk += "\n" + review.riskRationale }
            if !review.summary.limitations.isEmpty {
                risk += "\n" + review.summary.limitations.map { "• " + $0 }.joined(separator: "\n")
            }
            riskLabel.stringValue = risk
            summaryView.string = Self.summaryText(review)
        } else {
            riskLabel.stringValue = "Run an AI review to get a risk band, a summary and inline findings."
            summaryView.string = ""
        }

        findingsTable.rows = findings.map { finding in
            let severity = NSAttributedString(string: finding.severity.displayName, attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: FindingCardView.color(for: finding.severity)])
            let title = NSAttributedString(string: finding.heading, attributes: [
                .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor])
            let whereText = NSAttributedString(
                string: finding.anchored ? finding.locationLabel : finding.locationLabel + " (unanchored)",
                attributes: [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                             .foregroundColor: finding.anchored ? NSColor.secondaryLabelColor : NSColor.systemOrange])
            let status = NSAttributedString(string: finding.status.displayName, attributes: [
                .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
            return [severity, title, whereText, status]
        }
        if let id = selectedFindingID, let row = findings.firstIndex(where: { $0.id == id }) {
            findingsTable.table.selectRowIndexes([row], byExtendingSelection: false)
        }
        postButton.title = "Post selected (\(postable))"
        postButton.isEnabled = !busy && !stale && postable > 0
        updateButtons()
    }

    func setProgress(_ text: String) { progressLabel.stringValue = text }

    private func updateButtons() {
        let finding = findings.first { $0.id == selectedFindingID }
        let decided = finding?.status == .posted
        acceptButton.isEnabled = !readOnly && finding != nil && !decided && finding?.status != .accepted
        editButton.isEnabled = !readOnly && finding != nil && !decided
        rejectButton.isEnabled = !readOnly && finding != nil && !decided && finding?.status != .rejected
    }

    static func summaryText(_ review: StoredReview) -> String {
        var lines: [String] = []
        lines.append("\(review.summary.verdict.displayName)" + (review.summary.headline.isEmpty ? "" : " — " + review.summary.headline))
        lines += review.summary.changeOverview.map { "• " + $0 }
        lines += review.summary.risks.map { "• Risk: " + $0 }
        lines += review.summary.testGaps.map { "• Test gap: " + $0 }
        let footer = "Reviewed \(review.run.profileName) · \(review.run.batchCount) batch(es) · head \(String(review.headSHA.prefix(8)))"
        lines.append("")
        lines.append(footer)
        return lines.joined(separator: "\n")
    }

    static func color(for readiness: ScorecardReadiness) -> NSColor {
        switch readiness {
        case .ready: return .systemGreen
        case .waiting: return .systemYellow
        case .needsAttention: return .systemOrange
        case .needsChanges: return .systemRed
        case .unavailable: return .secondaryLabelColor
        }
    }

    static func color(for level: MonitorLevel) -> NSColor {
        switch level {
        case .low: return .systemGreen
        case .medium: return .systemOrange
        case .high: return .systemRed
        case .waiting: return .systemYellow
        case .unavailable: return .secondaryLabelColor
        }
    }

    // MARK: Actions

    @objc private func runTapped() { onRun?() }
    @objc private func cancelTapped() { onCancel?() }
    @objc private func postTapped() { onPost?() }

    @objc private func monitorTapped(_ sender: NSButton) {
        guard let kind = MonitorKind(rawValue: sender.identifier?.rawValue ?? ""),
              let monitor = scorecard?.monitor(kind) else { return }
        monitorDetail.stringValue = monitor.reasons.joined(separator: "\n")
    }

    @objc private func acceptTapped() {
        guard let id = selectedFindingID else { return }
        onStatus?(id, .accepted, nil)
    }

    @objc private func rejectTapped() {
        guard let id = selectedFindingID else { return }
        onStatus?(id, .rejected, nil)
    }

    @objc private func editTapped() {
        guard let id = selectedFindingID, let finding = findings.first(where: { $0.id == id }) else { return }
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
        onStatus?(id, .edited, edited)
    }
}
