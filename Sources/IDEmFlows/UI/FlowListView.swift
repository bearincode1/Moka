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

    init(flow: Flow) {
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
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        update(flow)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(displayOptionsChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ flow: Flow) {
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
        let t = ChromeTheme.current(for: self)
        guard isSelected || hovering else { return }
        (isSelected ? t.selected : t.hover).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        if isSelected {
            t.accent.setFill()
            NSBezierPath(roundedRect: NSRect(x: 0, y: 6, width: 3, height: bounds.height - 12), xRadius: 1.5, yRadius: 1.5).fill()
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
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
}

final class FlowFlippedView: NSView { override var isFlipped: Bool { true } }

extension NSLayoutConstraint {
    func withPriority(_ p: NSLayoutConstraint.Priority) -> NSLayoutConstraint { priority = p; return self }
}
