import AppKit
import IDEmCore

/// The Overview tab: score header, monitors, the agent's own assessment, a short summary and the findings list.
@MainActor final class ReviewOverviewView: NSView {
    var onRun: (() -> Void)?
    var onCancel: (() -> Void)?
    var onPost: (() -> Void)?
    var onSelectFinding: ((ReviewFinding) -> Void)?
    var onStatus: ((String, FindingStatus, String?) -> Void)?

    private let gauge = ScoreGaugeView()
    private let readinessLabel = NSTextField(labelWithString: "")
    private let captionLabel = NSTextField(wrappingLabelWithString: "")
    private let progressLabel = NSTextField(wrappingLabelWithString: "")
    private let runButton = NSButton(title: "Run AI Review", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private let postButton = NSButton(title: "Post selected", target: nil, action: nil)
    private let staleLabel = NSTextField(wrappingLabelWithString: "")

    private let monitorGrid = NSGridView()
    private var monitorButtons: [MonitorKind: MonitorCardView] = [:]
    private let reasonsBox = NSView()
    private let reasonsLabel = NSTextField(wrappingLabelWithString: "")

    private let bandLabel = NSTextField(labelWithString: "")
    private let riskBar = RiskBarView()
    private let riskValue = NSTextField(labelWithString: "")
    private let rationaleLabel = NSTextField(wrappingLabelWithString: "")
    private let limitations = DisclosureSection(title: "Limitations", items: [], expanded: false)

    private let verdictChip = NSTextField(labelWithString: "")
    private let headlineLabel = NSTextField(wrappingLabelWithString: "")
    private let sections = NSStackView()

    private let findingsTitle = NSTextField(labelWithString: "")
    private let findingsList = ReviewRowsList(scrolls: false)
    private let acceptButton = NSButton(title: "Accept", target: nil, action: nil)
    private let editButton = NSButton(title: "Edit…", target: nil, action: nil)
    private let rejectButton = NSButton(title: "Reject", target: nil, action: nil)

    private var findings: [ReviewFinding] = []
    private var selectedFindingID: String?
    private var readOnly = false
    private var scorecard: ReviewScorecard?
    private var selectedMonitor: MonitorKind?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Layout

    private func build() {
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

        // Score header
        readinessLabel.font = .systemFont(ofSize: 15, weight: .bold)
        captionLabel.font = .systemFont(ofSize: 10)
        captionLabel.textColor = .secondaryLabelColor
        progressLabel.font = .systemFont(ofSize: 11)
        progressLabel.textColor = .secondaryLabelColor
        staleLabel.font = .systemFont(ofSize: 11, weight: .medium)
        staleLabel.textColor = .systemOrange
        staleLabel.isHidden = true
        let actions = NSStackView(views: [runButton, cancelButton, postButton])
        actions.orientation = .horizontal
        actions.spacing = 6
        let scoreText = NSStackView(views: [readinessLabel, captionLabel, progressLabel, actions])
        scoreText.orientation = .vertical
        scoreText.alignment = .leading
        scoreText.spacing = 3
        let scoreRow = NSStackView(views: [gauge, scoreText])
        scoreRow.orientation = .horizontal
        scoreRow.alignment = .centerY
        scoreRow.spacing = 12

        // Monitors
        let kinds = MonitorKind.allCases
        monitorGrid.rowSpacing = 6
        monitorGrid.columnSpacing = 6
        monitorGrid.addRow(with: kinds.prefix(3).map { monitorCell($0) })
        monitorGrid.addRow(with: kinds.dropFirst(3).map { monitorCell($0) })
        reasonsLabel.font = .systemFont(ofSize: 11)
        reasonsLabel.textColor = .secondaryLabelColor
        reasonsBox.wantsLayer = true
        reasonsBox.layer?.cornerRadius = 5
        reasonsBox.isHidden = true
        reasonsLabel.translatesAutoresizingMaskIntoConstraints = false
        reasonsBox.addSubview(reasonsLabel)
        NSLayoutConstraint.activate([
            reasonsLabel.leadingAnchor.constraint(equalTo: reasonsBox.leadingAnchor, constant: 9),
            reasonsLabel.trailingAnchor.constraint(equalTo: reasonsBox.trailingAnchor, constant: -9),
            reasonsLabel.topAnchor.constraint(equalTo: reasonsBox.topAnchor, constant: 7),
            reasonsLabel.bottomAnchor.constraint(equalTo: reasonsBox.bottomAnchor, constant: -7),
        ])

        // AI assessment
        bandLabel.font = .systemFont(ofSize: 13, weight: .bold)
        riskBar.translatesAutoresizingMaskIntoConstraints = false
        riskBar.widthAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true
        riskValue.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        riskValue.textColor = .secondaryLabelColor
        let riskRow = NSStackView(views: [bandLabel, riskBar, riskValue])
        riskRow.orientation = .horizontal
        riskRow.alignment = .centerY
        riskRow.spacing = 10
        rationaleLabel.font = .systemFont(ofSize: 11)
        rationaleLabel.textColor = .secondaryLabelColor
        let assessment = card(title: "AI assessment", views: [riskRow, rationaleLabel, limitations])

        // Summary
        verdictChip.font = .systemFont(ofSize: 10, weight: .bold)
        verdictChip.wantsLayer = true
        verdictChip.layer?.cornerRadius = 8
        verdictChip.drawsBackground = false
        verdictChip.isBezeled = false
        headlineLabel.font = .systemFont(ofSize: 12)
        let headlineRow = NSStackView(views: [verdictChip, headlineLabel])
        headlineRow.orientation = .horizontal
        headlineRow.alignment = .firstBaseline
        headlineRow.spacing = 8
        sections.orientation = .vertical
        sections.alignment = .leading
        sections.spacing = 4
        let summary = card(title: "Summary", views: [headlineRow, sections])

        // Findings
        findingsTitle.font = .systemFont(ofSize: 10, weight: .semibold)
        findingsTitle.textColor = .secondaryLabelColor
        findingsList.onSelect = { [weak self] row in
            guard let self else { return }
            self.selectedFindingID = row.flatMap { $0 < self.findings.count ? self.findings[$0].id : nil }
            self.updateButtons()
            if let row, row < self.findings.count { self.onSelectFinding?(self.findings[row]) }
        }
        findingsList.heightAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
        let decisions = NSStackView(views: [acceptButton, editButton, rejectButton])
        decisions.orientation = .horizontal
        decisions.spacing = 6

        let scoreCard = cardBox([scoreRow])
        let stack = NSStackView(views: [scoreCard, staleLabel, monitorGrid, reasonsBox, assessment, summary,
                                        findingsTitle, findingsList, decisions])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.distribution = .fill
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 12, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false

        // The whole column scrolls, so nothing is hidden when the tool window is short.
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        let scroll = NSScrollView()
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])
        for v in [scoreCard, staleLabel, monitorGrid, reasonsBox, assessment, summary, findingsTitle,
                  findingsList, decisions] as [NSView] {
            v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -20).isActive = true
        }
        updateButtons()
    }

    private func monitorCell(_ kind: MonitorKind) -> NSView {
        let card = MonitorCardView(kind: kind)
        card.onClick = { [weak self] in self?.selectMonitor(kind) }
        monitorButtons[kind] = card
        return card
    }

    /// A themed card without a title, for the score header.
    private func cardBox(_ views: [NSView]) -> NSView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        let box = NSView()
        box.wantsLayer = true
        box.layer?.cornerRadius = 6
        box.layer?.backgroundColor = NSColor.underPageBackgroundColor.cgColor
        stack.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            stack.topAnchor.constraint(equalTo: box.topAnchor),
            stack.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        for v in views { v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -20).isActive = true }
        return box
    }

    private func card(title: String, views: [NSView]) -> NSView {
        let label = NSTextField(labelWithString: title.uppercased())
        label.font = .systemFont(ofSize: 10, weight: .semibold)
        label.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [label] + views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        let box = NSView()
        box.wantsLayer = true
        box.layer?.cornerRadius = 6
        box.layer?.backgroundColor = NSColor.underPageBackgroundColor.cgColor
        stack.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            stack.topAnchor.constraint(equalTo: box.topAnchor),
            stack.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        for v in views { v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -20).isActive = true }
        return box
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
        if let review {
            let when = RelativeDateTimeFormatter().localizedString(for: review.run.completedAt, relativeTo: Date())
            captionLabel.stringValue = "Advisory · not calibrated · \(review.run.profileName) · \(when)"
        } else {
            captionLabel.stringValue = "Run an AI review to get a score, a summary and inline findings."
        }
        captionLabel.isHidden = false
        progressLabel.stringValue = ""
        runButton.isEnabled = !busy
        runButton.title = review == nil ? "Run AI Review" : "Run AI Review Again"
        cancelButton.isEnabled = busy
        postButton.title = "Post selected (\(postable))"
        postButton.isEnabled = !busy && !stale && postable > 0

        staleLabel.stringValue = "Reviewed on an older revision. Findings are read-only; run the review again to post."
        staleLabel.isHidden = !stale

        for (kind, card) in monitorButtons {
            card.configure(monitor: scorecard?.monitor(kind))
            card.isSelected = kind == selectedMonitor
        }
        showReasons()

        if let review {
            bandLabel.stringValue = review.riskLabel
            bandLabel.textColor = Self.color(for: review.risk)
            riskBar.value = Double(review.risk)
            riskBar.color = Self.color(for: review.risk)
            riskValue.stringValue = "\(review.risk) / 100"
            rationaleLabel.stringValue = review.riskRationale
            rationaleLabel.isHidden = review.riskRationale.isEmpty
            limitations.set(title: "\(review.summary.limitations.count) limitation"
                            + (review.summary.limitations.count == 1 ? "" : "s"),
                            items: review.summary.limitations)
            verdictChip.stringValue = "  \(review.summary.verdict.displayName.uppercased())  "
            verdictChip.textColor = Self.color(for: scorecard?.readiness ?? .unavailable)
            verdictChip.layer?.backgroundColor = Self.color(for: scorecard?.readiness ?? .unavailable)
                .withAlphaComponent(0.16).cgColor
            headlineLabel.stringValue = review.summary.headline
            headlineLabel.isHidden = review.summary.headline.isEmpty
            sections.arrangedSubviews.forEach { $0.removeFromSuperview() }
            for (index, section) in Self.summarySections(review).enumerated() {
                sections.addArrangedSubview(DisclosureSection(title: section.title, items: section.items,
                                                              expanded: index == 0))
            }
        } else {
            bandLabel.stringValue = "—"
            bandLabel.textColor = .secondaryLabelColor
            riskBar.value = 0
            riskValue.stringValue = ""
            rationaleLabel.stringValue = ""
            rationaleLabel.isHidden = true
            limitations.set(title: "0 limitations", items: [])
            verdictChip.stringValue = ""
            verdictChip.layer?.backgroundColor = NSColor.clear.cgColor
            headlineLabel.stringValue = ""
            headlineLabel.isHidden = true
            sections.arrangedSubviews.forEach { $0.removeFromSuperview() }
        }

        findingsTitle.stringValue = "FINDINGS · \(findings.count)"
        findingsList.setRows(findings.map { FindingRowView(finding: $0) })
        if let id = selectedFindingID, let row = findings.firstIndex(where: { $0.id == id }) {
            findingsList.select(row)
        }
        updateButtons()
    }

    func setProgress(_ text: String) { progressLabel.stringValue = text }

    private func selectMonitor(_ kind: MonitorKind) {
        selectedMonitor = selectedMonitor == kind ? nil : kind
        for (k, card) in monitorButtons {
            card.configure(monitor: scorecard?.monitor(k))
            card.isSelected = k == selectedMonitor
        }
        showReasons()
    }

    private func showReasons() {
        guard let kind = selectedMonitor, let monitor = scorecard?.monitor(kind) else {
            reasonsBox.isHidden = true
            return
        }
        reasonsBox.isHidden = false
        reasonsBox.layer?.backgroundColor = Self.color(for: monitor.level).withAlphaComponent(0.10).cgColor
        reasonsLabel.stringValue = "\(kind.displayName) · \(monitor.level.displayName)\n"
            + monitor.reasons.joined(separator: "\n")
    }

    private func updateButtons() {
        let finding = findings.first { $0.id == selectedFindingID }
        let decided = finding?.status == .posted
        acceptButton.isEnabled = !readOnly && finding != nil && !decided && finding?.status != .accepted
        editButton.isEnabled = !readOnly && finding != nil && !decided
        rejectButton.isEnabled = !readOnly && finding != nil && !decided && finding?.status != .rejected
    }

    // MARK: Presentation helpers

    static func summarySections(_ review: StoredReview) -> [(title: String, items: [String])] {
        var out: [(String, [String])] = []
        if !review.summary.changeOverview.isEmpty {
            out.append(("What changed · \(review.summary.changeOverview.count)", review.summary.changeOverview))
        }
        if !review.summary.risks.isEmpty { out.append(("Risks · \(review.summary.risks.count)", review.summary.risks)) }
        if !review.summary.testGaps.isEmpty {
            out.append(("Test gaps · \(review.summary.testGaps.count)", review.summary.testGaps))
        }
        return out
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

    static func color(for risk: Int) -> NSColor {
        switch risk {
        case ..<13: return .systemGreen
        case ..<38: return .systemYellow
        case ..<63: return .systemOrange
        case ..<88: return .systemRed
        default: return .systemPurple
        }
    }

    // MARK: Actions

    @objc private func runTapped() { onRun?() }
    @objc private func cancelTapped() { onCancel?() }
    @objc private func postTapped() { onPost?() }
    @objc private func acceptTapped() { if let id = selectedFindingID { onStatus?(id, .accepted, nil) } }
    @objc private func rejectTapped() { if let id = selectedFindingID { onStatus?(id, .rejected, nil) } }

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

/// One monitor in the grid: an uppercase name and its level with a colour dot.
@MainActor final class MonitorCardButton: NSButton {
    var onTap: (() -> Void)?
    private let kind: MonitorKind

    init(kind: MonitorKind) {
        self.kind = kind
        super.init(frame: .zero)
        isBordered = false
        alignment = .left
        wantsLayer = true
        target = self
        action = #selector(tap)
        heightAnchor.constraint(equalToConstant: 38).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(monitor: ScorecardMonitor?, selected: Bool) {
        let level = monitor?.level ?? .unavailable
        let title = NSMutableAttributedString()
        title.append(NSAttributedString(string: kind.displayName.uppercased(), attributes: [
            .font: NSFont.systemFont(ofSize: 9, weight: .semibold), .foregroundColor: NSColor.secondaryLabelColor]))
        title.append(NSAttributedString(string: "\n●  " + level.displayName, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: ReviewOverviewView.color(for: level)]))
        attributedTitle = title
        layer?.cornerRadius = 5
        layer?.backgroundColor = NSColor.underPageBackgroundColor.cgColor
        layer?.borderWidth = selected ? 1 : 0
        layer?.borderColor = NSColor.controlAccentColor.cgColor
    }

    @objc private func tap() { onTap?() }
}

/// A titled, collapsible list.
@MainActor final class DisclosureSection: NSView {
    private let button = NSButton(title: "", target: nil, action: nil)
    private let content = NSStackView()
    private var items: [String] = []
    var isExpanded: Bool { didSet { refresh() } }

    init(title: String, items: [String], expanded: Bool) {
        self.items = items
        self.isExpanded = expanded
        super.init(frame: .zero)
        button.isBordered = false
        button.alignment = .left
        button.font = .systemFont(ofSize: 11, weight: .medium)
        button.contentTintColor = .secondaryLabelColor
        button.target = self
        button.action = #selector(toggle)
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 2
        let stack = NSStackView(views: [button, content])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        set(title: title, items: items)
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(title: String, items: [String]) {
        self.items = items
        self.title = title
        refresh()
    }

    private var title = ""

    private func refresh() {
        button.title = (isExpanded ? "▾ " : "▸ ") + title
        content.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for item in items {
            let label = NSTextField(wrappingLabelWithString: "• " + item)
            label.font = .systemFont(ofSize: 11)
            label.textColor = .secondaryLabelColor
            label.preferredMaxLayoutWidth = 320
            content.addArrangedSubview(label)
        }
        content.isHidden = !isExpanded || items.isEmpty
    }

    @objc private func toggle() { isExpanded.toggle() }
}

/// A thin 0–100 bar in the risk band's colour.
@MainActor final class RiskBarView: NSView {
    var value: Double = 0 { didSet { needsDisplay = true } }
    var color: NSColor = .systemOrange { didSet { needsDisplay = true } }

    override var intrinsicContentSize: NSSize { NSSize(width: 120, height: 6) }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.tertiaryLabelColor.withAlphaComponent(0.35).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 3, yRadius: 3).fill()
        let width = bounds.width * CGFloat(max(0, min(1, value / 100)))
        guard width > 0 else { return }
        color.setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: width, height: bounds.height),
                     xRadius: 3, yRadius: 3).fill()
    }
}
