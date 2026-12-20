import AppKit
import MokaCore

/// The Overview tab, a review brief: the score and what drives it, then the findings in the order a reviewer works
/// through them (blockers first, each showing the code it is about), then the walkthrough, folded.
@MainActor public final class ReviewOverviewView: NSView {
    public var onRun: (() -> Void)?
    public var onCancel: (() -> Void)?
    public var onPost: (() -> Void)?
    /// Open the finding's line in the editor.
    public var onSelectFinding: ((ReviewFinding) -> Void)?
    public var onStatus: ((String, FindingStatus, String?) -> Void)?
    public var onEditFinding: ((ReviewFinding) -> Void)?
    /// Shows the Run / Re-run / Post buttons; off where reviews are run by someone else (a workflow's review step).
    public var showsActions = true { didSet { rebuild() } }
    /// Shows each finding's decisions (Accept, Edit…, Dismiss); off where no one records them (workflow reviews).
    public var showsFindingActions = true { didSet { rebuild() } }

    private let scroll = NSScrollView()
    private let column = NSStackView()
    private var review: StoredReview?
    private var scorecard: ReviewScorecard?
    private var diff: ReviewDiff?
    private var stale = false, busy = false, posting = false
    private var postable = 0
    private var progress = ""
    private var selectedMonitor: MonitorKind?
    /// Finding cards the reviewer opened or closed, so a rebuild keeps them that way.
    private var expanded: [String: Bool] = [:]
    /// Folded sections the reviewer opened or closed.
    private var folds: [String: Bool] = [:]
    private weak var progressLabel: NSTextField?
    /// The pot heating inside the empty score ring while a first review runs; nil otherwise.
    private(set) weak var ringPot: MokaLoadingView?
    static let ringPotSide: CGFloat = 44
    /// Whether the Diff only warning is shown (tests).
    private(set) var diffOnlyBannerVisible = false

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 18
        column.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 24, right: 16)
        column.translatesAutoresizingMaskIntoConstraints = false
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(column)
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        // The pane it fills is rounded: a system bezel would draw squared corners over them.
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: document.topAnchor), column.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: document.trailingAnchor), column.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])
        rebuild()
        themeObserver = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuildIfLookChanged() }
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) } }

    private var themeObserver: NSObjectProtocol?
    private var builtRoast = RV.isRoast
    /// Fonts and shapes are chosen when the views are built: rebuild when the Roast look comes or goes.
    private func rebuildIfLookChanged() {
        guard RV.isRoast != builtRoast else { return }
        rebuild()
    }
    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); rebuildIfLookChanged() }

    // MARK: State

    public func update(review: StoredReview?, scorecard: ReviewScorecard?, stale: Bool, busy: Bool, postable: Int,
                posting: Bool = false, diff: ReviewDiff? = nil) {
        if review?.key != self.review?.key { expanded = [:]; selectedMonitor = nil }
        self.review = review; self.scorecard = scorecard; self.stale = stale; self.busy = busy
        self.postable = postable; self.posting = posting; self.diff = diff ?? self.diff
        if !busy { progress = "" }
        rebuild()
    }

    func setProgress(_ text: String) {
        progress = text
        if let progressLabel { progressLabel.attributedStringValue = progressText() } else { rebuild() }
    }

    /// Finding cards shown (tests).
    var findingCards: [FindingBlockView] {
        func walk(_ v: NSView) -> [FindingBlockView] { ((v as? FindingBlockView).map { [$0] } ?? []) + v.subviews.flatMap(walk) }
        return walk(column)
    }

    // MARK: Building

    private func put(_ v: NSView, spacingAfter: CGFloat? = nil) {
        v.translatesAutoresizingMaskIntoConstraints = false
        column.addArrangedSubview(v)
        v.widthAnchor.constraint(equalTo: column.widthAnchor, constant: -(column.edgeInsets.left + column.edgeInsets.right)).isActive = true
        if let spacingAfter { column.setCustomSpacing(spacingAfter, after: v) }
    }

    private func rebuild() {
        builtRoast = RV.isRoast
        let origin = scroll.contentView.bounds.origin
        column.arrangedSubviews.forEach { $0.removeFromSuperview() }
        progressLabel = nil
        ringPot?.stopAnimation(nil)
        ringPot = nil
        put(hero())
        diffOnlyBannerVisible = review?.isDiffOnly == true
        if diffOnlyBannerVisible {
            put(bulletRow("Diff only: the reviewer read nothing beyond the changed lines, so its findings rest on the diff "
                          + "alone and may miss how the change fits the rest of the code.",
                          color: RV.orange, textColor: RV.text, symbol: "▲"))
        }
        if let review {
            put(headline(review))
            for (group, items) in FindingGroup.grouped(review.findings) { put(findingsSection(group, items)) }
            if review.findings.isEmpty { put(bulletRow("The agent reported no findings.", color: RV.green, textColor: RV.secondary)) }
            put(walkthrough(review))
        }
        column.layoutSubtreeIfNeeded()
        scroll.contentView.scroll(to: origin)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    // MARK: Score

    private func hero() -> NSView {
        let readiness = scorecard?.readiness ?? .unavailable
        let color = review == nil ? RV.secondary : RV.readiness(readiness)
        let ring = ScoreRingView(side: 76)
        ring.score = review == nil ? nil : scorecard?.score
        ring.color = RV.score(ring.score)

        let word = lineLabel(review == nil ? "No AI review yet" : Self.readinessWord(readiness),
                             font: RV.isRoast ? UI.Font.heading(26) : RV.sans(UI.Font.title + 3, .bold),
                             color: review == nil ? RV.text : color)
        var lines: [NSView] = [word]
        if let review {
            let groups = Dictionary(grouping: review.findings, by: FindingGroup.of)
            let counts = NSMutableAttributedString()
            for (i, g) in [FindingGroup.blockers, .shouldFix, .advisory].enumerated() {
                let n = groups[g]?.count ?? 0
                if i > 0 { counts.append(RV.attributed("  ·  ", RV.label(12), RV.dim)) }
                counts.append(RV.attributed("\(n) ", RV.label(12, bold: true), n == 0 ? RV.dim : g.color))
                counts.append(RV.attributed(g == .blockers && n == 1 ? "blocker" : g.title.lowercased(), RV.label(12), RV.secondary))
            }
            let countLabel = lineLabel(); countLabel.attributedStringValue = counts
            lines.append(countLabel)
            let effort = ReviewEffort.estimate(additions: review.stats.additions, deletions: review.stats.deletions, files: review.stats.files)
            let e = NSMutableAttributedString(attributedString: effortDots(effort.level, color: RV.accent))
            e.append(RV.attributed("  \(effort.label.lowercased()) · \(effort.duration) · \(review.stats.files) files  ",
                                   RV.label(11), RV.secondary))
            e.append(RV.attributed("+\(review.stats.additions)", RV.label(11), RV.green))
            e.append(RV.attributed(" −\(review.stats.deletions)", RV.label(11), RV.red))
            let effortLabel = lineLabel(); effortLabel.attributedStringValue = e
            effortLabel.toolTip = "Estimated review effort from the size of the change (1 trivial – 5 very complex)"
            lines.append(effortLabel)
            let when = RelativeDateTimeFormatter().localizedString(for: review.run.completedAt, relativeTo: Date())
            let model = review.run.model.map { "\($0) · " } ?? ""
            lines.append(lineLabel("\(review.run.profileName) · \(model)\(when)", font: RV.label(11), color: RV.dim))
            ring.toolTip = "Advisory score calculated from the signals below. More severe concerns carry a larger penalty."
        } else {
            lines.append(WrapLabel(busy ? "Reviewing…" : "Run an AI review to get a score, the findings that need your attention and a walkthrough of the change.",
                                   font: RV.sans(UI.Font.base), color: RV.secondary))
        }
        let text = NSStackView(views: lines)
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 5
        text.setHuggingPriority(.init(1), for: .horizontal)

        let run = FolioButton(title: review == nil ? "Run AI Review" : "Re-run", style: review == nil ? .primary : .secondary,
                             compact: true, target: self, action: #selector(runTapped))
        run.isEnabled = !busy
        var buttons: [NSView] = []
        if busy {
            let cancel = FolioButton(title: "Cancel", style: .secondary, compact: true, target: self, action: #selector(cancelTapped))
            buttons.append(cancel)
        } else { buttons.append(run) }
        if review != nil {
            let post = FolioButton(title: posting ? "Posting…" : "Post \(postable)", style: postable > 0 ? .primary : .secondary,
                                  compact: true, target: self, action: #selector(postTapped))
            post.isEnabled = !busy && !stale && !posting && postable > 0
            post.toolTip = stale ? "Run the review again before posting: the request has new commits."
                : "Post the accepted and edited findings as comments on their lines"
            buttons.insert(post, at: 0)
        }
        let actions = NSStackView(views: buttons)
        actions.orientation = .horizontal
        actions.spacing = 6
        actions.setContentHuggingPriority(.required, for: .horizontal)
        actions.isHidden = !showsActions

        // The buttons share the readiness line, so the stats lines under it get the whole width.
        let spacer = NSView(); spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let wordRow = NSStackView(views: [word, spacer, actions])
        wordRow.orientation = .horizontal
        wordRow.alignment = .centerY
        text.insertArrangedSubview(wordRow, at: 0)
        wordRow.widthAnchor.constraint(equalTo: text.widthAnchor).isActive = true
        if busy, review == nil {
            // The ring is empty until there is a score: the wait shows there. A re-run keeps the old score instead.
            let pot = MokaLoadingView()
            pot.translatesAutoresizingMaskIntoConstraints = false
            ring.addSubview(pot)
            NSLayoutConstraint.activate([
                pot.widthAnchor.constraint(equalToConstant: Self.ringPotSide), pot.heightAnchor.constraint(equalToConstant: Self.ringPotSide),
                pot.centerXAnchor.constraint(equalTo: ring.centerXAnchor), pot.centerYAnchor.constraint(equalTo: ring.centerYAnchor),
            ])
            pot.startAnimation(nil)
            ringPot = pot
        }
        let top = NSStackView(views: [ring, text])
        top.orientation = .horizontal
        top.alignment = .top
        top.spacing = 16

        let island = ReviewIsland([top])
        if busy || !progress.isEmpty {
            let label = lineLabel()
            label.attributedStringValue = progressText()
            progressLabel = label
            island.add(label)
        }
        if stale {
            island.add(bulletRow("The request has new commits since this review. Decisions are kept; run it again before posting.",
                                 color: RV.orange, textColor: RV.orange, symbol: "▲"))
        }
        if let scorecard, review != nil {
            let chips = scorecard.monitors.map { monitor -> NSView in
                let chip = SignalChip(monitor: monitor)
                chip.isSelected = monitor.kind == selectedMonitor
                chip.onClick = { [weak self] in
                    guard let self else { return }
                    self.selectedMonitor = self.selectedMonitor == monitor.kind ? nil : monitor.kind
                    self.rebuild()
                }
                return chip
            }
            island.add(FlowRow(chips))
            if let kind = selectedMonitor, let monitor = scorecard.monitor(kind) {
                let box = NSStackView()
                box.orientation = .vertical
                box.alignment = .leading
                box.spacing = 4
                let head = NSMutableAttributedString()
                head.append(RV.attributed(kind.displayName, RV.sans(UI.Font.body, .semibold), RV.text))
                head.append(RV.attributed("  weight \(kind.weight) · \(SignalChip.levelWord(monitor.level))", RV.label(11), RV.level(monitor.level)))
                let h = lineLabel(); h.attributedStringValue = head
                box.addArrangedSubview(h)
                for reason in monitor.reasons {
                    let row = bulletRow(reason, color: RV.level(monitor.level), textColor: RV.secondary, symbol: "└")
                    box.addArrangedSubview(row)
                    row.widthAnchor.constraint(equalTo: box.widthAnchor).isActive = true
                }
                island.add(box)
            }
        }
        return island
    }

    private func progressText() -> NSAttributedString {
        let s = NSMutableAttributedString()
        s.append(RV.attributed("✻ ", RV.label(12, bold: true), RV.accent))
        s.append(RV.attributed(progress.isEmpty ? "Reviewing…" : progress, RV.label(12), RV.accent))
        s.append(RV.attributed("  (esc to cancel)", RV.label(11), RV.dim))
        return s
    }

    static func readinessWord(_ r: ScorecardReadiness) -> String {
        switch r {
        case .ready: return "Looks good"
        case .waiting: return "Waiting for checks"
        case .warnings, .needsAttention, .needsChanges, .unavailable: return r.displayName
        }
    }

    // MARK: Headline

    private func headline(_ review: StoredReview) -> NSView {
        let verdictColor: NSColor = {
            switch review.summary.verdict {
            case .clear: return RV.green
            case .needsAttention: return RV.orange
            case .needsChanges: return RV.red
            case .incomplete, .unknown: return RV.secondary
            }
        }()
        let tag = TagView(RV.isRoast ? review.summary.verdict.displayName : review.summary.verdict.displayName.uppercased(), color: verdictColor)
        let text = WrapLabel(review.summary.headline.isEmpty ? "The agent gave no headline." : review.summary.headline,
                             font: RV.sans(UI.Font.title, .medium), color: RV.text)
        // Top-aligned: the tag has no text baseline, so .firstBaseline centres it against a wrapped headline.
        let row = NSStackView(views: [tag, text])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 10
        return row
    }

    // MARK: Findings

    private func findingsSection(_ group: FindingGroup, _ items: [ReviewFinding]) -> NSView {
        let key = "group-\(group.rawValue)"
        let section = FoldSection(title: group.title, count: "\(items.count)", color: group.color,
                                  expanded: folds[key] ?? (group != .dismissed))
        section.onToggle = { [weak self] open in self?.folds[key] = open; self?.rebuild() }
        section.content.spacing = 2
        for finding in items {
            let open = expanded[finding.id] ?? (group == .blockers)
            let lines = open ? snippet(for: finding) : []
            // Edit… only where someone handles it (a workflow's review step has no editing).
            let card = FindingBlockView(finding: finding, snippet: lines, expanded: open, readOnly: stale,
                                        canOpen: finding.anchored, canEdit: onEditFinding != nil,
                                        showsDecisions: showsFindingActions)
            card.onToggle = { [weak self] now in self?.expanded[finding.id] = now; self?.rebuild() }
            card.onStatus = { [weak self] status in self?.onStatus?(finding.id, status, nil) }
            card.onEdit = { [weak self] in self?.onEditFinding?(finding) }
            card.onOpen = { [weak self] in self?.onSelectFinding?(finding) }
            section.add(card)
        }
        return section
    }

    private func snippet(for finding: ReviewFinding) -> [CodeSnippetView.Line] {
        guard finding.anchored, let file = diff?.file(path: finding.file) else { return [] }
        return CodeSnippetView.lines(in: file, start: finding.startLine, line: finding.line)
    }

    // MARK: Walkthrough

    private func walkthrough(_ review: StoredReview) -> NSView {
        let box = NSStackView()
        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = 14
        func fold(_ key: String, _ title: String, _ items: [String], color: NSColor = RV.dim, symbol: String = "●") {
            guard !items.isEmpty else { return }
            let section = FoldSection(title: title, count: "\(items.count)", color: RV.secondary, expanded: folds[key] ?? false,
                                      views: items.map { bulletRow($0, color: color, symbol: symbol) })
            section.onToggle = { [weak self] open in self?.folds[key] = open; self?.rebuild() }
            box.addArrangedSubview(section)
            section.widthAnchor.constraint(equalTo: box.widthAnchor).isActive = true
        }
        let rule = ThemedView(); rule.fill = { $0.selected }
        rule.translatesAutoresizingMaskIntoConstraints = false
        rule.heightAnchor.constraint(equalToConstant: 1).isActive = true
        box.addArrangedSubview(rule)
        rule.widthAnchor.constraint(equalTo: box.widthAnchor).isActive = true

        fold("changed", "What changed", review.summary.changeOverview, color: RV.green)
        fold("risks", "Risks", review.summary.risks, color: RV.orange, symbol: "▲")
        fold("gaps", "Test gaps", review.summary.testGaps, color: RV.yellow, symbol: "○")

        let band = NSMutableAttributedString()
        band.append(RV.attributed("Risk \(review.riskLabel.lowercased())", RV.sans(UI.Font.base, .semibold), Self.riskColor(review.risk)))
        band.append(RV.attributed("  \(review.risk)/100 · higher means greater estimated risk", RV.label(11), RV.dim))
        let bandLabel = lineLabel(); bandLabel.attributedStringValue = band
        let assessment = FoldSection(title: "Agent risk estimate", count: review.riskLabel.lowercased(), color: Self.riskColor(review.risk),
                                     expanded: folds["assessment"] ?? false,
                                     views: [bandLabel] + (review.riskRationale.isEmpty ? [] :
                                        review.riskRationale.components(separatedBy: "\n\n").map { WrapLabel($0, font: RV.sans(UI.Font.base), color: RV.secondary) }))
        assessment.onToggle = { [weak self] open in self?.folds["assessment"] = open; self?.rebuild() }
        box.addArrangedSubview(assessment)
        assessment.widthAnchor.constraint(equalTo: box.widthAnchor).isActive = true

        fold("limits", "Limitations", review.summary.limitations, color: RV.dim, symbol: "○")
        fold("run", "Run details", runDetails(review), color: RV.dim, symbol: "└")
        return box
    }

    private func runDetails(_ review: StoredReview) -> [String] {
        let df = DateFormatter(); df.dateStyle = .medium; df.timeStyle = .short
        let seconds = Int(review.run.completedAt.timeIntervalSince(review.run.startedAt))
        var out = [
            "\(review.run.profileName)\(review.run.model.map { " · \($0)" } ?? "") · \(df.string(from: review.run.startedAt)) · \(seconds / 60)m \(seconds % 60)s",
            "\(review.run.batchCount) batch\(review.run.batchCount == 1 ? "" : "es") · \(review.run.inputCharacters / 1000)k characters sent · \(review.run.contextMode.replacingOccurrences(of: "_", with: " "))",
            "\(review.coverage.reviewedFiles) of \(review.coverage.totalFiles) files reviewed · head \(String(review.headSHA.prefix(8))) · base \(String(review.baseSHA.prefix(8)))",
        ]
        out += review.coverage.skipped.map { "Skipped \($0.path): \($0.reason)" }
        out += review.coverage.failedBatches.map { failure in
            let line = failure.components(separatedBy: ":").first ?? failure
            return "\(line) failed: its reply could not be read"
        }
        return out
    }

    // MARK: Presentation helpers (kept for the request list and tests)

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

    static func color(for readiness: ScorecardReadiness) -> NSColor { RV.readiness(readiness) }
    static func color(for level: MonitorLevel) -> NSColor { RV.level(level) }
    static func riskColor(_ risk: Int) -> NSColor {
        switch risk {
        case ..<13: return RV.green
        case ..<38: return RV.yellow
        case ..<63: return RV.orange
        default: return RV.red
        }
    }

    // MARK: Actions

    @objc private func runTapped() { onRun?() }
    @objc private func cancelTapped() { onCancel?() }
    @objc private func postTapped() { onPost?() }

    public override func cancelOperation(_ sender: Any?) { if busy { onCancel?() } else { super.cancelOperation(sender) } }
}
