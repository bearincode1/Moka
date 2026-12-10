import AppKit
import MokaCore
import MokaTasks

/// What a new draft starts with: a task's prompt and names, attachments from the editor, a chosen agent.
public struct DraftPrefill {
    public var prompt = ""
    public var attachments: [Attachment] = []
    public var initialTitle: String?
    public var branchTitle: String?
    public var taskOrigin: TaskOrigin?
    public var profileID: String?
    public init(prompt: String = "", attachments: [Attachment] = [], initialTitle: String? = nil, branchTitle: String? = nil,
                taskOrigin: TaskOrigin? = nil, profileID: String? = nil) {
        self.prompt = prompt; self.attachments = attachments; self.initialTitle = initialTitle; self.branchTitle = branchTitle
        self.taskOrigin = taskOrigin; self.profileID = profileID
    }
}

/// A session before it exists, in the conversation's place: agent and model, where it works, attachments and the
/// first message. Send starts it; Cancel or ⎋ drops it.
@MainActor
public final class NewSessionDraftView: ThemedView {
    public var onStart: ((NewSessionRequest) -> Void)?
    public var onCancel: (() -> Void)?
    /// True while dictation waits on macOS's permission prompt, false once it listens or ends: the toolbar's
    /// popover holds itself open meanwhile.
    public var onDictationStarting: ((Bool) -> Void)?
    /// The checkout the user is viewing: where a "Current checkout" session works.
    public var projectRoot: String?
    /// Overridable for tests; defaults to a PATH lookup.
    public var isInstalled: (AgentProfile) -> Bool = { $0.isInstalled } { didSet { refreshAgent() } }
    /// The models offered for a profile. Defaults to the ones its agent advertised last time.
    public var advertisedModels: (AgentProfile) -> [AgentConfigChoice] = { AgentModelCatalog.advertised(profileID: $0.id) } {
        didSet { refreshModels() }
    }
    /// Asks the agent for its models when none are known yet (the app wires the session manager's lookup).
    public var loadModels: ((AgentProfile) async -> [AgentConfigChoice])? { didSet { refreshModels() } }

    static let title = "New session"
    static let whereTitles = ["Current checkout", "New worktree"]
    static let defaultModelTitle = "Default"
    static let loadingModelsTitle = "Loading models…"
    static func busyLine(_ title: String) -> String { "\(title) is already editing this checkout." }

    private let profiles: [AgentProfile]
    private var attachments: [Attachment]
    /// The editor's selection and open file, offered as dashed chips; one joins the attachments once clicked.
    public var suggestions: [Attachment] = [] { didSet { if suggestions != oldValue { refreshAttachments() } } }
    private var shownSuggestions: [Attachment] = []
    private let initialTitle: String?
    private let branchTitle: String?
    private let taskOrigin: TaskOrigin?
    private var isolate: Bool
    private let busyTitle: String?
    /// A conversation (the database assistant) has no checkout, worktree or branch: Where and the busy line are left out.
    private let conversationOnly: Bool

    private let agentPopUp = FieldPopUpButton()
    private let modelPopUp = FieldPopUpButton()
    private var modelValues: [String?] = []
    private var loadingModelsFor: Set<String> = []
    private let warning = NSTextField(wrappingLabelWithString: "")
    private let whereControl = QuietSegmentedControl(titles: NewSessionDraftView.whereTitles)
    private let busyLabel = NSTextField(wrappingLabelWithString: "")
    private let chips = ContextChipsView()
    private let composer = ComposerTextView()
    private let composerFrame = ComposerFrame()
    private let dictation: DictationController
    private var dictationButton: DictationButton?
    private var dictationObserver: NSObjectProtocol?
    private var dictationWasStarting = false
    private(set) lazy var dialogButtons = DialogButtonRow(confirm: "Start", shortcut: "⌘↩", modifiers: [.command], cancelKey: "",
                                                          target: self, confirmAction: #selector(sendTapped),
                                                          cancelAction: #selector(cancelTapped))
    let heading = SheetTitleLabel(NewSessionDraftView.title)

    public init(profiles: [AgentProfile], defaultProfileID: String, isolationDefault: (isolate: Bool, busyTitle: String?),
                prefill: DraftPrefill, dictation: DictationController? = nil,
                conversationOnly: Bool = false) {
        self.conversationOnly = conversationOnly
        self.dictation = dictation ?? .shared
        self.profiles = profiles
        attachments = prefill.attachments
        initialTitle = prefill.initialTitle
        branchTitle = conversationOnly ? nil : prefill.branchTitle
        taskOrigin = prefill.taskOrigin
        isolate = conversationOnly ? false : isolationDefault.isolate
        busyTitle = conversationOnly ? nil : isolationDefault.busyTitle
        super.init(frame: .zero)
        fill = { $0.editor }
        for p in profiles {
            agentPopUp.addItem(withTitle: p.name)
            agentPopUp.lastItem?.representedObject = p.id
        }
        let wanted = prefill.profileID ?? defaultProfileID
        if let i = profiles.firstIndex(where: { $0.id == wanted }) { agentPopUp.selectItem(at: i) }
        composer.string = prefill.prompt
        build()
        refreshAgent()
        refreshWhere()
        refreshAttachments()
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let dictationObserver { NotificationCenter.default.removeObserver(dictationObserver) } }

    // MARK: Request

    public var selectedProfile: AgentProfile? {
        let i = agentPopUp.indexOfSelectedItem
        return profiles.indices.contains(i) ? profiles[i] : nil
    }

    /// The chosen model; nil for the agent's own default.
    var selectedModel: String? {
        let i = modelPopUp.indexOfSelectedItem
        return modelValues.indices.contains(i) ? modelValues[i] : nil
    }

    /// The request Send would start right now.
    public var request: NewSessionRequest? {
        guard let p = selectedProfile else { return nil }
        let prompt = composer.string.trimmingCharacters(in: .whitespacesAndNewlines)
        return NewSessionRequest(prompt: prompt, attachments: attachments, profileID: p.id, isolate: isolate, mode: nil,
                                 model: selectedModel, root: projectRoot,
                                 initialTitle: initialTitle, branchTitle: branchTitle, taskOrigin: taskOrigin)
    }

    /// Adds attachments (a second "Ask Agent" while the draft is open); ones already attached are skipped.
    public func addAttachments(_ more: [Attachment]) {
        for a in more where !attachments.contains(a) { attachments.append(a) }
        refreshAttachments()
    }

    /// Ends a dictation run in this draft, keeping its words. For a host that hides the draft without removing it.
    public func stopDictation() { dictationButton?.stopIfActive() }

    /// Puts the cursor in the message.
    public func focus() { window?.makeFirstResponder(composer) }

    // MARK: UI

    private func build() {

        agentPopUp.target = self; agentPopUp.action = #selector(agentChanged)
        agentPopUp.setAccessibilityLabel("Agent")
        modelPopUp.setAccessibilityLabel("Model")
        let pickers = NSStackView(views: [column("Agent", agentPopUp), column("Model", modelPopUp)])
        pickers.distribution = .fillEqually; pickers.spacing = 10; pickers.alignment = .top

        warning.font = UI.Font.ui(UI.Font.body)
        warning.maximumNumberOfLines = 3

        whereControl.onSelect = { [weak self] i in self?.setIsolate(i == 1) }
        whereControl.setAccessibilityLabel("Where")
        whereControl.heightAnchor.constraint(equalToConstant: QuietSegmentedControl.height + 4).isActive = true
        let whereColumn = column("Where", whereControl)
        busyLabel.font = UI.Font.ui(UI.Font.body)
        busyLabel.textColor = .secondaryLabelColor
        busyLabel.maximumNumberOfLines = 2

        chips.onRemove = { [weak self] i in
            guard let self, self.attachments.indices.contains(i) else { return }
            self.attachments.remove(at: i)
            self.refreshAttachments()
        }
        chips.onAddSuggestion = { [weak self] i in
            guard let self, self.shownSuggestions.indices.contains(i) else { return }
            self.addAttachments([self.shownSuggestions[i]])
        }

        composerFrame.isField = true
        composer.isRichText = false
        composer.font = UI.Font.ui(UI.Font.base)
        composer.placeholder = conversationOnly ? "Ask a question… (↩ to start)" : "Describe the change… (↩ to start)"
        composer.drawsBackground = false
        composer.textContainerInset = NSSize(width: 6, height: 8)
        composer.isVerticallyResizable = true
        composer.autoresizingMask = [.width]
        composer.textContainer?.widthTracksTextView = true
        composer.onSend = { [weak self] in self?.sendTapped() }
        composer.onDropFiles = { [weak self] urls in
            guard let self else { return }
            self.addAttachments(urls.map { Attachment.file(path: $0.path, root: self.projectRoot) })
        }
        composer.onEscape = { [weak self] in self?.cancelTapped() }
        composer.onFocusChange = { [weak self] f in self?.composerFrame.focused = f }
        composer.setAccessibilityLabel("Message")
        let scroll = NSScrollView()
        scroll.documentView = composer
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        composerFrame.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: composerFrame.leadingAnchor, constant: 2),
            scroll.trailingAnchor.constraint(equalTo: composerFrame.trailingAnchor, constant: -2),
            scroll.topAnchor.constraint(equalTo: composerFrame.topAnchor, constant: 2),
            scroll.bottomAnchor.constraint(equalTo: composerFrame.bottomAnchor, constant: -2),
            composerFrame.heightAnchor.constraint(greaterThanOrEqualToConstant: 96),
        ])

        buildDictation()

        let buttons = NSStackView(views: [NSView(), dialogButtons])
        buttons.spacing = 8

        let stackViews: [NSView] = conversationOnly ? [heading, pickers, warning, chips, composerFrame, buttons]
            : [heading, pickers, warning, whereColumn, busyLabel, chips, composerFrame, buttons]
        let stack = NSStackView(views: stackViews)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.setCustomSpacing(16, after: heading)
        if !conversationOnly { stack.setCustomSpacing(6, after: whereColumn) }
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -16),
        ])
        for v in stackViews.dropFirst() {
            v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }

    /// The microphone in the message box's bottom trailing corner, where dictation can be offered.
    private func buildDictation() {
        guard dictation.isAvailable else { return }
        let button = DictationButton(controller: dictation)
        button.editor = { [weak self] in
            guard let self, let window = self.window else { return nil }
            if window.firstResponder !== self.composer, !window.makeFirstResponder(self.composer) { return nil }
            return self.composer
        }
        composerFrame.addSubview(button)
        NSLayoutConstraint.activate([
            button.trailingAnchor.constraint(equalTo: composerFrame.trailingAnchor, constant: -6),
            button.bottomAnchor.constraint(equalTo: composerFrame.bottomAnchor, constant: -6),
        ])
        dictationButton = button
        dictationObserver = NotificationCenter.default.addObserver(forName: DictationController.stateDidChange, object: dictation,
                                                                   queue: nil) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let button = self.dictationButton else { return }
                let starting = self.dictation.state(for: button) == .starting
                if starting != self.dictationWasStarting { self.dictationWasStarting = starting; self.onDictationStarting?(starting) }
            }
        }
    }

    private func column(_ title: String, _ field: NSView) -> NSStackView {
        let l = NSTextField(labelWithString: title)
        l.font = UI.Font.ui(12, .medium)
        l.textColor = .secondaryLabelColor
        let c = NSStackView(views: [l, field])
        c.orientation = .vertical; c.alignment = .leading; c.spacing = 6
        field.widthAnchor.constraint(equalTo: c.widthAnchor).isActive = true
        return c
    }

    /// Each agent's badge, dimmed (and marked) when its executable is missing; the warning and Send follow the choice.
    private func refreshAgent() {
        for (i, p) in profiles.enumerated() {
            guard let item = agentPopUp.item(at: i) else { continue }
            let installed = isInstalled(p)
            item.image = SessionBadgeView.image(provider: p.id, symbol: p.icon, diameter: 22, muted: !installed)
            item.toolTip = installed ? p.command : (p.installHint.isEmpty ? "“\(p.command)” is not on your PATH" : p.installHint)
            item.attributedTitle = installed ? nil : NSAttributedString(string: "\(p.name)  — not installed",
                attributes: [.font: UI.Font.ui(13), .foregroundColor: NSColor.secondaryLabelColor])
        }
        refreshModels()
        if let p = selectedProfile {
            if isInstalled(p) {
                warning.textColor = .secondaryLabelColor
                warning.stringValue = p.command == "npx" && !p.installHint.isEmpty ? "Fetched on first run if needed: \(p.installHint)" : ""
            } else {
                warning.textColor = UI.Status.danger
                warning.stringValue = "“\(p.command)” was not found on your PATH." + (p.installHint.isEmpty ? "" : " Install: \(p.installHint)")
            }
        } else {
            warning.stringValue = ""
        }
        warning.isHidden = warning.stringValue.isEmpty
        dialogButtons.confirm.isEnabled = selectedProfile.map(isInstalled) ?? false
    }

    /// The agent's default, then the models it advertises; when none are known yet, "Loading models…" while it is asked.
    private func refreshModels() {
        let previous = selectedModel
        modelPopUp.removeAllItems()
        modelValues = []
        modelPopUp.autoenablesItems = false
        modelPopUp.addItem(withTitle: Self.defaultModelTitle)
        modelValues.append(nil)
        guard let p = selectedProfile else { modelPopUp.isEnabled = false; return }
        let choices = advertisedModels(p)
        for c in choices {
            modelPopUp.addItem(withTitle: c.name)
            modelPopUp.lastItem?.toolTip = c.description
            modelValues.append(c.value)
        }
        if choices.isEmpty, isInstalled(p), let loadModels, !loadingModelsFor.contains(p.id) {
            loadingModelsFor.insert(p.id)
            modelPopUp.addItem(withTitle: Self.loadingModelsTitle)
            modelPopUp.lastItem?.isEnabled = false
            modelValues.append(nil)
            Task { @MainActor [weak self] in
                let found = await loadModels(p)
                guard let self else { return }
                if !found.isEmpty { let known = self.advertisedModels; self.advertisedModels = { $0.id == p.id ? found : known($0) } }
                else if self.selectedProfile?.id == p.id { self.refreshModels() }
            }
        }
        modelPopUp.isEnabled = modelPopUp.numberOfItems > 1 || choices.isEmpty
        if let previous, let i = modelValues.firstIndex(of: previous) { modelPopUp.selectItem(at: i) } else { modelPopUp.selectItem(at: 0) }
    }

    private func setIsolate(_ on: Bool) {
        isolate = on
        refreshWhere()
    }

    /// The control shows the choice; the busy line says why it defaulted to a worktree (only while it still does).
    private func refreshWhere() {
        if whereControl.selectedSegment != (isolate ? 1 : 0) { whereControl.select(isolate ? 1 : 0, notify: false) }
        busyLabel.stringValue = busyTitle.map(Self.busyLine) ?? ""
        busyLabel.isHidden = busyTitle == nil
    }

    private func refreshAttachments() {
        shownSuggestions = suggestions.filter { !attachments.contains($0) }
        chips.show(attachments.map(\.chipName), suggested: shownSuggestions.map(\.chipName))
    }

    @objc private func agentChanged() { refreshAgent() }
    @objc private func sendTapped() {
        dictation.stop()   // what is sent is what is shown
        guard !composer.hasMarkedText(), dialogButtons.confirm.isEnabled, let r = request else { return }
        onStart?(r)
    }
    @objc private func cancelTapped() { dictation.stop(); onCancel?() }

    // MARK: Test hooks

    var whereIsIsolated: Bool { isolate }
    var showsWhereChoice: Bool { whereControl.isDescendant(of: self) }
    var busyLine: String? { busyLabel.isHidden ? nil : busyLabel.stringValue }
    var promptText: String {
        get { composer.string }
        set { composer.string = newValue }
    }
    func chooseWhere(isolated: Bool) { setIsolate(isolated) }
    func selectProfile(_ id: String) {
        guard let i = profiles.firstIndex(where: { $0.id == id }) else { return }
        agentPopUp.selectItem(at: i)
        refreshAgent()
    }
    func selectModel(title: String) { modelPopUp.selectItem(withTitle: title) }
    var modelTitles: [String] { modelPopUp.itemTitles }
    var agentNames: [String] { profiles.map(\.name) }
    var selectedAgentName: String? { selectedProfile?.name }
    var installedStates: [Bool] { profiles.map(isInstalled) }
    var isSendEnabled: Bool { dialogButtons.confirm.isEnabled }
    var warningText: String { warning.stringValue }
    var attachmentLabels: [String] { attachments.map(\.label) }
    var agentPopUpForTesting: FieldPopUpButton { agentPopUp }
    var chipsForTesting: ContextChipsView { chips }
    var composerForTesting: ComposerTextView { composer }
    var dictationButtonForTesting: DictationButton? { dictationButton }
    var composerFrameForTesting: ComposerFrame { composerFrame }
    func clickSend() { sendTapped() }
    func pressEscape() { composer.onEscape?() }
}
