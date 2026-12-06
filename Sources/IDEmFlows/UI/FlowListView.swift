import AppKit
import IDEmCodeReview
import IDEmCore

/// Words, glyphs and colours for flow and stage states, shared by the list, the header and the rail.
@MainActor enum FlowFormat {
    static func isRunning(_ f: Flow) -> Bool { f.stages.contains { $0.state == .running } }

    static func needsUser(_ f: Flow) -> Bool { if case .needsUser = f.status { return true }; return false }

    /// The round the review is on: the running one, else the last finished one.
    static func reviewRound(_ f: Flow) -> Int {
        let review = f.stage(.review)
        let done = review?.rounds.count ?? 0
        return review?.state == .running ? done + 1 : max(done, 1)
    }

    static func statusLine(_ f: Flow, now: Date = Date()) -> String {
        switch f.status {
        case .planning: return f.specVersions > 0 ? "Revising the spec" : "Planning"
        case .needsUser(.questions): return "Planner has questions"
        case .needsUser(.specApproval): return "Needs your OK"
        case .needsUser(.roundLimit): return "Round limit · needs you"
        case .needsUser(.nothingToReview): return "Nothing to review"
        case .needsUser(.agentWaiting): return "Agent is waiting for you"
        case .paused: return f.stage(.code)?.state == .done ? "Paused before Review" : "Paused before Code"
        case .coding:
            let rounds = f.stage(.review)?.rounds.count ?? 0
            return rounds > 0 ? "Fixing · round \(rounds)" : "Coding"
        case .reviewing: return "Review · round \(reviewRound(f))"
        case .passed: return "Passed · \(duration(f.updatedAt.timeIntervalSince(f.createdAt)))"
        case .finished(let outcome): return "Finished · \(outcome)"
        case .stopped: return "Stopped"
        case .failed: return "Failed"
        }
    }

    static func statusGlyph(_ f: Flow) -> (String, NSColor) {
        switch f.status {
        case .planning, .coding, .reviewing: return ("◐", RV.accent)
        case .needsUser: return ("▲", RV.orange)
        case .paused: return ("‖", RV.yellow)
        case .passed: return ("✓", RV.green)
        case .finished: return ("●", RV.dim)
        case .stopped: return ("■", RV.dim)
        case .failed: return ("✗", RV.red)
        }
    }

    static func stageGlyph(_ s: FlowStageState) -> (String, NSColor) {
        switch s {
        case .pending: return ("○", RV.dim)
        case .running: return ("◐", RV.accent)
        case .done: return ("●", RV.green)
        case .needsUser: return ("▲", RV.orange)
        case .failed: return ("✗", RV.red)
        case .interrupted: return ("■", RV.yellow)
        }
    }

    static func duration(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60) min" }
        return "\(s / 3600)h \((s % 3600) / 60)m"
    }

    static func stageDuration(_ s: FlowStage, now: Date = Date()) -> String? {
        guard s.state != .pending, let start = s.startedAt else { return nil }
        return duration((s.endedAt ?? now).timeIntervalSince(start))
    }
}

/// One flow in the list: status glyph, title, and one status line. Hover and selection fills follow the theme.
@MainActor final class FlowListRow: NSView {
    let flowID: UUID
    var statusText: String { status.stringValue }
    private let title = lineLabel(font: RV.sans(UI.Font.base, .medium), color: RV.text)
    private let status = lineLabel(font: RV.mono(10.5), color: RV.secondary)
    let icon = NSImageView()
    let spinner = NSProgressIndicator()
    private var flowStatus: FlowStatus
    private var spinning = false
    var onClick: (() -> Void)?
    var menuProvider: (() -> NSMenu?)?
    var isSelected = false { didSet { needsDisplay = true } }
    private var hovering = false { didSet { needsDisplay = true } }
    // Roast card: an enamel disc for the state, the title with its age, the status line and the stage strip.
    let disc = EnamelDiscView(stripe: .lagoon, symbol: "circle")
    let cardTitle = NSTextField(labelWithString: "")
    let cardStatus = NSTextField(labelWithString: "")
    let cardStages = NSTextField(labelWithString: "")
    let cardTime = NSTextField(labelWithString: "")
    private var plainRow: NSStackView!
    private var plainConstraints: [NSLayoutConstraint] = []
    private var cardConstraints: [NSLayoutConstraint] = []
    private var lastFlow: Flow
    private(set) var isCard = false

    init(flow: Flow) {
        lastFlow = flow
        flowID = flow.id
        flowStatus = flow.status
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let slot = NSView()
        spinner.style = .spinning
        spinner.isIndeterminate = true
        spinner.controlSize = .small
        for view in [spinner, icon] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            slot.addSubview(view)
            NSLayoutConstraint.activate([
                view.centerXAnchor.constraint(equalTo: slot.centerXAnchor),
                view.centerYAnchor.constraint(equalTo: slot.centerYAnchor),
                view.widthAnchor.constraint(equalToConstant: 16),
                view.heightAnchor.constraint(equalToConstant: 16),
            ])
        }
        NSLayoutConstraint.activate([
            slot.widthAnchor.constraint(equalToConstant: 16),
            slot.heightAnchor.constraint(equalToConstant: 16),
        ])
        let text = NSStackView(views: [title, status])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3
        text.setHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [slot, text])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 7, left: 12, bottom: 7, right: 8)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        plainRow = row
        plainConstraints = [
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor),
        ]
        NSLayoutConstraint.activate(plainConstraints)
        buildCard()
        update(flow)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(displayOptionsChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    private func buildCard() {
        for l in [cardTitle, cardStatus, cardStages, cardTime] {
            l.lineBreakMode = .byTruncatingTail
            l.maximumNumberOfLines = 1
            l.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        }
        cardTime.alignment = .right
        cardTime.setContentCompressionResistancePriority(.required, for: .horizontal)
        cardTime.setContentHuggingPriority(.required, for: .horizontal)
        for v in [disc, cardTitle, cardStatus, cardStages, cardTime] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.isHidden = true
            addSubview(v)
        }
        let inset = SidebarCard.inset
        let left = inset.width + SidebarCard.paddingH, right = -(inset.width + SidebarCard.paddingH)
        cardConstraints = [
            disc.leadingAnchor.constraint(equalTo: leadingAnchor, constant: left),
            disc.centerYAnchor.constraint(equalTo: centerYAnchor),
            cardTitle.leadingAnchor.constraint(equalTo: disc.trailingAnchor, constant: 10),
            cardTitle.topAnchor.constraint(equalTo: topAnchor, constant: inset.height + SidebarCard.paddingV),
            cardTitle.trailingAnchor.constraint(lessThanOrEqualTo: cardTime.leadingAnchor, constant: -8),
            cardTime.trailingAnchor.constraint(equalTo: trailingAnchor, constant: right),
            cardTime.firstBaselineAnchor.constraint(equalTo: cardTitle.firstBaselineAnchor),
            cardStatus.leadingAnchor.constraint(equalTo: cardTitle.leadingAnchor),
            cardStatus.topAnchor.constraint(equalTo: cardTitle.bottomAnchor, constant: 3),
            cardStatus.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: right),
            cardStages.leadingAnchor.constraint(equalTo: cardTitle.leadingAnchor),
            cardStages.topAnchor.constraint(equalTo: cardStatus.bottomAnchor, constant: 3),
            cardStages.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: right),
            cardStages.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -(inset.height + SidebarCard.paddingV)),
        ]
    }

    /// Switches between today's compact row and the Roast card, and refreshes the card's colours.
    func applyLook(roast: Bool) {
        if roast != isCard {
            isCard = roast
            plainRow.isHidden = roast
            for v in [disc, cardTitle, cardStatus, cardStages, cardTime] as [NSView] { v.isHidden = !roast }
            NSLayoutConstraint.deactivate(roast ? plainConstraints : cardConstraints)
            NSLayoutConstraint.activate(roast ? cardConstraints : plainConstraints)
        }
        if roast { updateCard(lastFlow) }
        needsDisplay = true
    }

    /// The disc's colour and symbol for a flow's state.
    static func discLook(_ status: FlowStatus) -> (stripe: ChromeTheme.Stripe, symbol: String) {
        switch status {
        case .planning, .coding, .reviewing: return (.tangerine, "gearshape.fill")
        case .needsUser: return (.marigold, "exclamationmark")
        case .paused: return (.marigold, "pause.fill")
        case .passed: return (.meadow, "checkmark")
        case .finished: return (.meadow, "flag.checkered")
        case .stopped: return (.lagoon, "stop.fill")
        case .failed: return (.poppy, "xmark")
        }
    }

    /// "Plan ● Code ◐ Review ○": each stage with its state glyph, in the stage's colour.
    static func stageStrip(_ flow: Flow, theme t: ChromeTheme) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for (i, stage) in flow.stages.enumerated() {
            if i > 0 { out.append(NSAttributedString(string: "  ", attributes: [.font: UI.Font.ui(12)])) }
            let (glyph, colour) = FlowFormat.stageGlyph(stage.state)
            out.append(NSAttributedString(string: glyph + " ", attributes: [.font: UI.Font.ui(10), .foregroundColor: colour]))
            out.append(NSAttributedString(string: stage.kind.rawValue.capitalized,
                                          attributes: [.font: UI.Font.ui(12), .foregroundColor: t.secondaryText]))
        }
        return out
    }

    private func updateCard(_ flow: Flow) {
        let t = ChromeTheme.current(for: self)
        let look = Self.discLook(flow.status)
        disc.stripe = look.stripe
        disc.symbol = look.symbol
        disc.muted = { if case .finished = flow.status { return true }; return false }()
        let active = [.planning, .coding, .reviewing].contains(flow.status)
        cardTitle.font = UI.Font.ui(13, .medium)
        cardTitle.textColor = t.text
        cardTitle.stringValue = flow.title
        cardStatus.font = UI.Font.ui(12)
        cardStatus.stringValue = FlowFormat.statusLine(flow)
        cardStatus.textColor = FlowFormat.needsUser(flow) ? t.enamel(.marigold) : (active ? t.enamel(.tangerine) : t.secondaryText)
        cardStages.attributedStringValue = Self.stageStrip(flow, theme: t)
        cardTime.font = UI.Font.monoUI(11)
        cardTime.textColor = t.secondaryText
        cardTime.stringValue = Self.relative(flow.updatedAt)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("\(flow.title), \(FlowFormat.statusLine(flow))")
    }

    static func relative(_ d: Date, now: Date = Date()) -> String {
        let s = max(0, Int(now.timeIntervalSince(d)))
        if s < 60 { return "now" }
        if s < 3600 { return "\(s / 60)m" }
        if s < 86400 { return "\(s / 3600)h" }
        if s < 86400 * 30 { return "\(s / 86400)d" }
        return "\(s / (86400 * 30))mo"
    }

    func update(_ flow: Flow) {
        lastFlow = flow
        if isCard { updateCard(flow) }
        title.stringValue = flow.title
        status.stringValue = FlowFormat.statusLine(flow)
        status.textColor = FlowFormat.needsUser(flow) ? RV.orange : RV.secondary
        toolTip = flow.title
        flowStatus = flow.status
        displayOptionsChanged()
    }

    @objc private func displayOptionsChanged() {
        updateIndicator(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    func updateIndicator(reduceMotion: Bool) {
        let animate = !reduceMotion && [.planning, .coding, .reviewing].contains(flowStatus)
        spinner.isHidden = !animate
        icon.isHidden = animate
        if spinning != animate {
            spinning = animate
            if animate { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        }
        guard !animate else { return }
        let symbol: String
        let tint: NSColor
        switch flowStatus {
        case .planning, .coding, .reviewing: (symbol, tint) = ("gearshape", RV.accent)
        case .needsUser: (symbol, tint) = ("exclamationmark.triangle", RV.orange)
        case .paused: (symbol, tint) = ("pause.circle", RV.yellow)
        case .passed: (symbol, tint) = ("checkmark.circle", RV.green)
        case .finished: (symbol, tint) = ("flag.checkered", RV.green)
        case .stopped: (symbol, tint) = ("stop.circle", RV.dim)
        case .failed: (symbol, tint) = ("xmark.circle", RV.red)
        }
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.contentTintColor = tint
    }

    override func draw(_ dirtyRect: NSRect) {
        SidebarCard.drawBackground(in: bounds, for: self, selected: isSelected, hovering: hovering)
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if isCard { updateCard(lastFlow) }
        needsDisplay = true
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func menu(for event: NSEvent) -> NSMenu? { menuProvider?() }
}

/// The flows, newest first, in a scroll view.
@MainActor final class FlowListView: NSView {
    var onSelect: ((UUID) -> Void)?
    var menuFor: ((UUID) -> NSMenu?)?
    private let scroll = NSScrollView()
    private let document = FlowFlippedView()
    private let stack = NSStackView()
    private let empty = WrapLabel("No flows yet. Start one with New Flow.", font: RV.sans(UI.Font.body), color: RV.secondary)
    private(set) var rows: [FlowListRow] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 1
        stack.distribution = .fill
        stack.setHuggingPriority(.required, for: .vertical)
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        addSubview(empty)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 2),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -2),
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            empty.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            empty.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            empty.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(_ flows: [Flow], selected: UUID?) {
        let existing = Dictionary(uniqueKeysWithValues: rows.map { ($0.flowID, $0) })
        let ids = Set(flows.map(\.id))
        for row in rows where !ids.contains(row.flowID) { row.removeFromSuperview() }
        rows = flows.enumerated().map { index, flow in
            let id = flow.id
            let row = existing[id] ?? FlowListRow(flow: flow)
            if existing[id] != nil { row.update(flow) }
            row.isSelected = id == selected
            row.applyLook(roast: IconCatalog.isRoast(for: self))
            row.onClick = { [weak self] in self?.onSelect?(id) }
            row.menuProvider = { [weak self] in self?.menuFor?(id) }
            if row.superview == nil {
                stack.insertArrangedSubview(row, at: index)
                row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            } else if stack.arrangedSubviews[index] !== row {
                stack.removeArrangedSubview(row)
                stack.insertArrangedSubview(row, at: index)
            }
            return row
        }
        empty.isHidden = !flows.isEmpty
    }

    /// Re-applies the theme's look to every row (after a theme change).
    func applyLook() {
        let roast = IconCatalog.isRoast(for: self)
        rows.forEach { $0.applyLook(roast: roast) }
    }
}

final class FlowFlippedView: NSView { override var isFlipped: Bool { true } }

extension NSLayoutConstraint {
    func withPriority(_ p: NSLayoutConstraint.Priority) -> NSLayoutConstraint { priority = p; return self }
}
