import AppKit
import IDEmCodeReview
import IDEmCore
import IDEmTasks

/// What the New Flow sheet starts.
public struct NewFlowRequest: Equatable {
    public var title: String
    public var task: String
    public var taskOrigin: TaskOrigin?
    public var choices: [FlowStageKind: FlowStageChoice]
    public var maxRounds: Int
    public var pause: Bool
}

/// "New Flow": the task, an agent and model per stage, the review round limit and "Pause between stages".
/// Every stage offers every profile; Xal runs Plan and Review in its read-only plan mode.
@MainActor public final class NewFlowSheet: NSObject {
    public var onStart: ((NewFlowRequest) -> Void)?

    private let profiles: [AgentProfile]
    private let advertisedModels: (String) -> [String]
    private let discoverModels: (String) async -> [String]
    private var modelRefreshes: [FlowStageKind: Task<Void, Never>] = [:]
    private static let agentDefault = "Agent default"
    private let taskOrigin: TaskOrigin?
    let panel: NSPanel
    private let titleField = NSTextField()
    private let taskView = PlaceholderTextView()
    private(set) var popups: [FlowStageKind: FlatPopUpButton] = [:]
    private(set) var models: [FlowStageKind: NSComboBox] = [:]
    private let stepper = NSStepper()
    private let roundsLabel = lineLabel(font: RV.mono(12, bold: true), color: RV.text)
    private let pauseToggle = FlatToggleButton(title: "Pause between stages", target: nil, action: nil)
    private let warning = WrapLabel("", font: RV.sans(UI.Font.body), color: RV.orange)
    private let startButton = FlatButton(title: "Start Flow", style: .primary, target: nil, action: nil)
    var startTwin: RoastButtonTwin!
    var cancelTwin: RoastButtonTwin!
    var headingLabel: NSTextField!
    private var roastObserver: RoastAppearanceObserver?
    private static var presented: [NewFlowSheet] = []

    static let stages: [FlowStageKind] = [.plan, .code, .review]

    init(profiles: [AgentProfile], defaults: [String: FlowStageChoice], maxRounds: Int,
         advertisedModels: @escaping (String) -> [String],
         discoverModels: @escaping (String) async -> [String] = { _ in [] }, task: TaskRecord?, isDirty: @escaping () async -> Bool) {
        self.profiles = profiles
        self.advertisedModels = advertisedModels
        self.discoverModels = discoverModels
        self.taskOrigin = task.map { TaskOrigin(source: $0.source, key: $0.key, url: $0.sourceURL, title: $0.title) }
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
        super.init()
        panel.isReleasedWhenClosed = false
        panel.title = "New Flow"
        build(defaults: defaults, maxRounds: maxRounds)
        if let task {
            titleField.stringValue = task.title
            taskView.string = task.description.isEmpty ? task.title : task.description
        }
        updateStart()
        Task { [weak self] in
            let dirty = await isDirty()
            guard let self else { return }
            self.warning.stringValue = Self.dirtyWarning
            self.warning.isHidden = !dirty
        }
    }

    static let dirtyWarning = "▲  Your checkout has uncommitted changes. The flow starts from the last commit and will not see them."

    // MARK: Pure logic

    func offeredProfiles(for kind: FlowStageKind) -> [AgentProfile] {
        profiles
    }

    func profileIDs(for kind: FlowStageKind) -> [String] { offeredProfiles(for: kind).map(\.id) }

    private func selectedProfileID(_ kind: FlowStageKind) -> String? { popups[kind]?.selectedItem?.representedObject as? String }

    func modelChoices(for kind: FlowStageKind) -> [String] { models[kind]?.objectValues.dropFirst().compactMap { $0 as? String } ?? [] }
    func modelText(for kind: FlowStageKind) -> String { (models[kind]?.currentEditor()?.string ?? models[kind]?.stringValue) ?? "" }

    var titleText: String { get { titleField.stringValue } set { titleField.stringValue = newValue; updateStart() } }
    var taskText: String { get { taskView.string } set { taskView.string = newValue; updateStart() } }
    var maxRounds: Int { stepper.integerValue }
    var warningVisible: Bool { !warning.isHidden }
    var isStartEnabled: Bool { startTwin.isEnabled }

    public var request: NewFlowRequest? {
        let task = taskView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty else { return nil }
        var choices: [FlowStageKind: FlowStageChoice] = [:]
        for kind in Self.stages {
            guard let id = selectedProfileID(kind) else { return nil }
            let model = modelText(for: kind).trimmingCharacters(in: .whitespacesAndNewlines)
            choices[kind] = FlowStageChoice(profileID: id, model: model.isEmpty || model == Self.agentDefault ? nil : model)
        }
        var title = titleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty {
            let first = task.components(separatedBy: "\n").first ?? task
            title = first.count > 60 ? String(first.prefix(60)) + "…" : first
        }
        return NewFlowRequest(title: title, task: task, taskOrigin: taskOrigin, choices: choices,
                              maxRounds: max(1, stepper.integerValue), pause: pauseToggle.state == .on)
    }

    // MARK: UI

    private func build(defaults: [String: FlowStageChoice], maxRounds: Int) {
        let root = RoastSheetRoot()
        root.fill = { $0.panel }
        panel.contentView = root
        roastObserver = RoastAppearanceObserver { [weak self] in self?.refreshRoast() }
        root.roastObserver = roastObserver

        let heading = lineLabel("New Flow", font: RV.sans(UI.Font.title, .semibold), color: RV.text)
        headingLabel = heading
        let blurb = WrapLabel("A planner writes a short spec for your OK, a coder implements it in its own worktree, and a reviewer checks it until it passes.",
                              font: RV.sans(UI.Font.body), color: RV.secondary)

        titleField.placeholderString = "Title (optional)"
        titleField.font = RV.sans(UI.Font.base)
        titleField.bezelStyle = .roundedBezel
        titleField.delegate = self

        taskView.placeholder = "Describe the task…"
        taskView.isRichText = false
        taskView.font = RV.sans(UI.Font.base)
        taskView.textColor = RV.text
        taskView.drawsBackground = false
        taskView.isAutomaticQuoteSubstitutionEnabled = false
        taskView.isAutomaticDashSubstitutionEnabled = false
        taskView.textContainerInset = NSSize(width: 6, height: 6)
        taskView.isVerticallyResizable = true
        taskView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        taskView.autoresizingMask = [.width]
        taskView.textContainer?.widthTracksTextView = true
        taskView.delegate = self
        let taskScroll = FlatScrollView()
        taskScroll.documentView = taskView
        taskScroll.hasVerticalScroller = true
        taskScroll.autohidesScrollers = true
        taskScroll.translatesAutoresizingMaskIntoConstraints = false
        taskScroll.heightAnchor.constraint(equalToConstant: 120).isActive = true

        let grid = NSGridView(numberOfColumns: 3, rows: 0)
        grid.rowSpacing = 8
        grid.columnSpacing = 10
        grid.addRow(with: [caption("STAGE"), caption("AGENT"), caption("MODEL")])
        for kind in Self.stages {
            let popup = FlatPopUpButton()
            popup.size = .regular
            popup.maxTitleWidth = 170
            for p in offeredProfiles(for: kind) { popup.addItem(withTitle: p.name); popup.lastItem?.representedObject = p.id }
            let choice = defaults[kind.rawValue]
            if let id = choice?.profileID, let i = offeredProfiles(for: kind).firstIndex(where: { $0.id == id }) { popup.selectItem(at: i) }
            popup.target = self; popup.action = #selector(profileChanged(_:))
            popup.tag = Self.stages.firstIndex(of: kind)!
            popups[kind] = popup
            let combo = NSComboBox()
            combo.completes = true
            combo.font = RV.sans(UI.Font.body)
            combo.placeholderString = Self.agentDefault
            combo.translatesAutoresizingMaskIntoConstraints = false
            combo.widthAnchor.constraint(equalToConstant: 220).isActive = true
            models[kind] = combo
            if choice?.profileID == selectedProfileID(kind) { combo.stringValue = choice?.model ?? "" }
            reloadModels(kind)
            let name = lineLabel(kind.title, font: RV.sans(UI.Font.base, .medium), color: RV.text)
            grid.addRow(with: [name, popup, combo])
        }
        grid.column(at: 0).width = 70
        grid.column(at: 1).width = 190
        for r in 0..<grid.numberOfRows { grid.row(at: r).yPlacement = .center }

        stepper.minValue = 1
        stepper.maxValue = 10
        stepper.increment = 1
        stepper.integerValue = max(1, min(10, maxRounds))
        stepper.target = self; stepper.action = #selector(roundsChanged)
        roundsLabel.stringValue = "\(stepper.integerValue)"
        let roundsRow = NSStackView(views: [lineLabel("Max review rounds", font: RV.sans(UI.Font.base), color: RV.text), roundsLabel, stepper])
        roundsRow.orientation = .horizontal
        roundsRow.spacing = 8
        roundsRow.alignment = .centerY
        pauseToggle.toolTip = "Stop with Continue before Code and before the first review"
        let pauseNote = lineLabel("Waits for Continue before Code and before the first review.", font: RV.sans(UI.Font.caption), color: RV.secondary)

        warning.isHidden = true
        let cancel = FlatButton(title: "Cancel", style: .secondary, target: self, action: #selector(cancelTapped))
        cancelTwin = RoastButtonTwin(native: cancel, kind: .text(quiet: false), title: "Cancel", key: "\u{1b}", target: self, action: #selector(cancelTapped))
        startTwin = RoastButtonTwin(native: startButton, kind: .primary(shortcut: "⌘↩"), title: "Start Flow", key: "\r", modifiers: [.command],
                                    target: self, action: #selector(startTapped))
        let spacer = NSView(); spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let buttons = NSStackView(views: [spacer] + cancelTwin.views + startTwin.views)
        buttons.spacing = 8

        let stack = NSStackView(views: [heading, blurb, titleField, taskScroll, grid, roundsRow, pauseToggle, pauseNote, warning, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.setCustomSpacing(16, after: taskScroll)
        stack.setCustomSpacing(16, after: grid)
        stack.setCustomSpacing(4, after: pauseToggle)
        stack.setCustomSpacing(16, after: warning)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            root.widthAnchor.constraint(equalToConstant: 600),
            blurb.widthAnchor.constraint(equalTo: stack.widthAnchor),
            titleField.widthAnchor.constraint(equalTo: stack.widthAnchor),
            taskScroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            warning.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        refreshRoast()
    }

    private func caption(_ s: String) -> NSTextField { lineLabel(s, font: RV.sans(UI.Font.caption, .semibold), color: RV.secondary) }

    private func reloadModels(_ kind: FlowStageKind) {
        modelRefreshes[kind]?.cancel()
        let id = selectedProfileID(kind)
        let cached = id.map(advertisedModels) ?? []
        applyModelChoices(cached, for: kind)
        guard cached.isEmpty, let id else { return }
        modelRefreshes[kind] = Task { [weak self, discoverModels] in
            let choices = await discoverModels(id)
            guard !Task.isCancelled, let self, self.selectedProfileID(kind) == id else { return }
            self.applyModelChoices(choices, for: kind)
        }
    }

    private func applyModelChoices(_ ids: [String], for kind: FlowStageKind) {
        guard let combo = models[kind] else { return }
        let text = modelText(for: kind)
        combo.removeAllItems()
        combo.addItems(withObjectValues: [Self.agentDefault] + ids)
        combo.numberOfVisibleItems = min(10, ids.count + 1)
        if modelText(for: kind) != text { combo.stringValue = text }
    }

    private func updateStart() {
        startTwin.isEnabled = request != nil
        startButton.needsDisplay = true
    }

    // MARK: Actions

    @objc private func profileChanged(_ sender: NSPopUpButton) { reloadModels(Self.stages[sender.tag]); updateStart() }
    @objc private func roundsChanged() { roundsLabel.stringValue = "\(stepper.integerValue)" }
    @objc private func cancelTapped() { close() }

    @objc private func startTapped() {
        guard let r = request else { return }
        let handler = onStart
        close()
        handler?(r)
    }

    /// The sheet's content view (snapshots).
    var snapshotView: NSView { panel.contentView! }

    func present(in window: NSWindow) {
        Self.presented.append(self)
        window.beginSheet(panel) { [weak self] _ in
            guard let self else { return }
            Self.presented.removeAll { $0 === self }
        }
        panel.makeFirstResponder(taskView.string.isEmpty ? taskView : titleField)
    }

    private func close() { panel.sheetParent?.endSheet(panel) }
}

extension NewFlowSheet: NSTextViewDelegate, NSTextFieldDelegate {
    public func textDidChange(_ notification: Notification) { updateStart() }
    public func controlTextDidChange(_ obj: Notification) { updateStart() }
}
