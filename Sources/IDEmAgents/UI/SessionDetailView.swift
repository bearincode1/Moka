import AppKit
import IDEmCore

/// Multi-line composer: ⌘↩ sends, ⎋ cancels the running turn.
@MainActor final class ComposerTextView: NSTextView {
    var onSend: (() -> Void)?
    var onEscape: (() -> Void)?
    var placeholder = "" { didSet { needsDisplay = true } }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76, event.modifierFlags.contains(.command) { onSend?(); return }
        if event.keyCode == 53 { onEscape?(); return }
        super.keyDown(with: event)
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty else { return }
        placeholder.draw(at: NSPoint(x: textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0), y: textContainerInset.height),
                         withAttributes: [.font: font ?? .systemFont(ofSize: 13), .foregroundColor: NSColor.placeholderTextColor])
    }
    override func didChangeText() { super.didChangeText(); needsDisplay = true }
}

/// Header + transcript + composer for one session. Used in the panel and in detached windows.
@MainActor public final class SessionDetailView: NSView, NSTextViewDelegate {
    public private(set) var sessionID: UUID?
    var onOpenFile: ((String, Int) -> Void)?
    var onOpenWorktree: ((String) -> Void)?
    var onFinish: ((UUID) -> Void)?
    var onReview: ((UUID) -> Void)?
    var onOpenInWindow: ((UUID) -> Void)?
    var onResumeExternal: ((ExternalSession) -> Void)?
    private(set) var externalSession: ExternalSession?
    private let resumeButton = FlatButton(title: "Resume in Terminal", style: .primary, target: nil, action: nil)

    private let manager: SessionManager
    private let settings: AppSettings
    private let titleLabel = oneLineLabel(size: 14, weight: .semibold)
    private let subtitleLabel = oneLineLabel(size: 11, color: .secondaryLabelColor)
    private let reviewButton = FlatButton(title: "Review Changes", style: .secondary, target: nil, action: nil)
    private let finishButton = FlatButton(title: "Finish…", style: .primary, target: nil, action: nil)
    private let worktreeButton: ToolbarIconButton
    private let stopButton: ToolbarIconButton
    private let windowButton: ToolbarIconButton
    private var divider: ThemedView!
    private let placeholder = oneLineLabel(size: 13, color: .secondaryLabelColor)
    private let headerBox = ThemedView()
    private let content: ThemedView = { let v = ThemedView(); v.fill = { $0.editor }; return v }()
    private let composerBox = ThemedView()
    private let composerScroll = NSScrollView()
    private let composer = ComposerTextView()
    private let modeButton = FlatButton(title: "Mode", style: .secondary, target: nil, action: nil)
    private let modelButton = FlatButton(title: "Model", style: .secondary, target: nil, action: nil)
    private let effortButton = FlatButton(title: "Effort", style: .secondary, target: nil, action: nil)
    private var modeNames: [String] = []
    private var modeIndex = 0
    private let sendButton = FlatButton(title: "Send", style: .primary, target: nil, action: nil)
    private let cancelButton = FlatButton(title: "Cancel", style: .secondary, target: nil, action: nil)
    private var transcriptView: TranscriptView!
    private var modeIDs: [String] = []
    private var shownModes: [String] = []
    private var configMenuChoices: [(id: String, value: String)] = []

    public init(manager: SessionManager, settings: AppSettings) {
        self.manager = manager
        self.settings = settings
        worktreeButton = ToolbarIconButton(symbol: "folder", tip: "Open Worktree", target: nil, action: nil)
        stopButton = ToolbarIconButton(symbol: "stop.fill", tip: "Stop", target: nil, action: nil)
        windowButton = ToolbarIconButton(symbol: "macwindow.badge.plus", tip: "Open in Window", target: nil, action: nil)
        super.init(frame: .zero)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    private var editorFont: NSFont {
        NSFont(name: settings.fontName, size: max(10, settings.fontSize - 1)) ?? .monospacedSystemFont(ofSize: max(10, settings.fontSize - 1), weight: .regular)
    }

    private func build() {
        headerBox.fill = { $0.editor }
        headerBox.bottomBorder = true
        composerBox.fill = { $0.editor }
        composerBox.topBorder = true
        for v in [headerBox, content, composerBox, placeholder] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        placeholder.stringValue = "Select a session"
        placeholder.alignment = .center

        reviewButton.target = self; reviewButton.action = #selector(review)
        finishButton.target = self; finishButton.action = #selector(finish)
        for b in [worktreeButton, stopButton, windowButton] { b.target = self }
        worktreeButton.action = #selector(openWorktree); stopButton.action = #selector(stop); windowButton.action = #selector(openWindow)
        let titles = NSStackView(views: [titleLabel, subtitleLabel])
        titles.orientation = .vertical; titles.alignment = .leading; titles.spacing = 1
        titles.translatesAutoresizingMaskIntoConstraints = false
        titles.setContentHuggingPriority(.init(100), for: .horizontal)
        titles.setContentCompressionResistancePriority(.init(100), for: .horizontal)
        // One compact strip: [title / subtitle ... Review Finish | folder stop window], all controls 28pt tall.
        let divider = ThemedView(); self.divider = divider; divider.fill = { $0.selected }; divider.translatesAutoresizingMaskIntoConstraints = false
        divider.widthAnchor.constraint(equalToConstant: 1).isActive = true
        divider.heightAnchor.constraint(equalToConstant: 16).isActive = true
        resumeButton.target = self; resumeButton.action = #selector(resumeTapped); resumeButton.isHidden = true
        let controls = NSStackView(views: [resumeButton, reviewButton, finishButton, divider, worktreeButton, stopButton, windowButton])
        controls.orientation = .horizontal; controls.spacing = 4; controls.alignment = .centerY
        controls.setCustomSpacing(6, after: reviewButton); controls.setCustomSpacing(8, after: finishButton); controls.setCustomSpacing(8, after: divider)
        controls.translatesAutoresizingMaskIntoConstraints = false
        controls.setContentHuggingPriority(.required, for: .horizontal)
        controls.setContentCompressionResistancePriority(.init(900), for: .horizontal)
        let strip = NSStackView(views: [titles, controls])
        strip.orientation = .horizontal; strip.spacing = 12; strip.alignment = .centerY
        strip.translatesAutoresizingMaskIntoConstraints = false
        headerBox.addSubview(strip)
        titleLabel.setContentCompressionResistancePriority(.init(100), for: .horizontal)
        NSLayoutConstraint.activate([
            strip.leadingAnchor.constraint(equalTo: headerBox.leadingAnchor, constant: 14), strip.trailingAnchor.constraint(equalTo: headerBox.trailingAnchor, constant: -10),
            strip.topAnchor.constraint(equalTo: headerBox.topAnchor, constant: 8), strip.bottomAnchor.constraint(equalTo: headerBox.bottomAnchor, constant: -8),
        ])

        transcriptView = TranscriptView(context: { [weak self] in self?.makeContext() ?? TranscriptContext(font: .systemFont(ofSize: 13), codeFont: .monospacedSystemFont(ofSize: 12, weight: .regular), worktree: "", queuedUserIDs: [], onOpenFile: { _, _ in }, onAnswer: { _, _ in }) })
        transcriptView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(transcriptView)

        composer.delegate = self
        composer.isRichText = false
        composer.font = .systemFont(ofSize: 13)
        composer.textColor = .labelColor
        composer.drawsBackground = false
        composer.isAutomaticQuoteSubstitutionEnabled = false
        composer.isAutomaticDashSubstitutionEnabled = false
        composer.allowsUndo = true
        composer.isVerticallyResizable = true
        composer.isHorizontallyResizable = false
        composer.autoresizingMask = [.width]
        composer.textContainer?.widthTracksTextView = true
        composer.textContainerInset = NSSize(width: 6, height: 6)
        composer.placeholder = "Message the agent — ⌘↩ to send, ⎋ to cancel"
        composer.onSend = { [weak self] in self?.send() }
        composer.onEscape = { [weak self] in self?.cancelTurn() }
        composerScroll.documentView = composer
        composerScroll.hasVerticalScroller = true
        composerScroll.autohidesScrollers = true
        composerScroll.drawsBackground = false
        composerScroll.wantsLayer = true
        composerScroll.layer?.cornerRadius = 6
        composerScroll.layer?.borderWidth = 1
        composerScroll.translatesAutoresizingMaskIntoConstraints = false
        sendButton.target = self; sendButton.action = #selector(sendTapped)
        cancelButton.target = self; cancelButton.action = #selector(cancelTapped)
        modeButton.target = self; modeButton.action = #selector(showModeMenu)
        modeButton.toolTip = "Agent mode"
        modelButton.target = self; modelButton.action = #selector(showModelMenu)
        modelButton.toolTip = "Model used by this agent session"
        effortButton.target = self; effortButton.action = #selector(showEffortMenu)
        effortButton.toolTip = "Thinking effort used by this agent session"
        let barSpacer = NSView(); barSpacer.translatesAutoresizingMaskIntoConstraints = false
        barSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let bar = NSStackView(views: [modeButton, modelButton, effortButton, barSpacer, cancelButton, sendButton])
        bar.orientation = .horizontal; bar.spacing = 6; bar.alignment = .centerY
        bar.translatesAutoresizingMaskIntoConstraints = false
        composerBox.addSubview(composerScroll); composerBox.addSubview(bar)

        NSLayoutConstraint.activate([
            headerBox.leadingAnchor.constraint(equalTo: leadingAnchor), headerBox.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerBox.topAnchor.constraint(equalTo: topAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor), content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: headerBox.bottomAnchor), content.bottomAnchor.constraint(equalTo: composerBox.topAnchor),
            transcriptView.leadingAnchor.constraint(equalTo: content.leadingAnchor), transcriptView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            transcriptView.topAnchor.constraint(equalTo: content.topAnchor), transcriptView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            composerBox.leadingAnchor.constraint(equalTo: leadingAnchor), composerBox.trailingAnchor.constraint(equalTo: trailingAnchor),
            composerScroll.leadingAnchor.constraint(equalTo: composerBox.leadingAnchor, constant: 12), composerScroll.trailingAnchor.constraint(equalTo: composerBox.trailingAnchor, constant: -12),
            composerScroll.topAnchor.constraint(equalTo: composerBox.topAnchor, constant: 10), composerScroll.heightAnchor.constraint(equalToConstant: 64),
            bar.leadingAnchor.constraint(equalTo: composerBox.leadingAnchor, constant: 12), bar.trailingAnchor.constraint(equalTo: composerBox.trailingAnchor, constant: -12),
            bar.topAnchor.constraint(equalTo: composerScroll.bottomAnchor, constant: 8), bar.bottomAnchor.constraint(equalTo: composerBox.bottomAnchor, constant: -10),
            placeholder.centerXAnchor.constraint(equalTo: centerXAnchor), placeholder.centerYAnchor.constraint(equalTo: centerYAnchor),
            placeholder.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 12),
        ])
        // The split hands the pane a zero-height frame before its first layout; let the edge pin give way then.
        let bottomPin = composerBox.bottomAnchor.constraint(equalTo: bottomAnchor)
        bottomPin.priority = .init(750)
        bottomPin.isActive = true
        refreshComposerBorder()
        show(nil)
    }

    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refreshComposerBorder() }
    private func refreshComposerBorder() {
        composerScroll.layer?.borderColor = ChromeTheme.current(for: self).selected.cgColor
    }

    private func makeContext() -> TranscriptContext {
        let rec = record
        var queued: Set<String> = []
        if let id = sessionID {
            let n = manager.queuedCount(id)
            if n > 0 {
                let users = manager.transcript(id).items.filter { if case .user = $0 { return true }; return false }
                for u in users.suffix(n) { queued.insert(u.id) }
            }
        }
        return TranscriptContext(font: .systemFont(ofSize: 13), codeFont: editorFont, worktree: rec?.worktreePath ?? externalSession?.cwd ?? "",
                                 queuedUserIDs: queued,
                                 onOpenFile: { [weak self] p, l in self?.onOpenFile?(p, l) },
                                 onAnswer: { [weak self] pid, opt in
                                     guard let self, let id = self.sessionID else { return }
                                     self.manager.answer(id, permission: pid, optionId: opt)
                                 })
    }

    private var record: AgentSessionRecord? { sessionID.flatMap { id in manager.sessions.first { $0.id == id } } }

    /// Shows a session (nil clears the view).
    public func show(_ id: UUID?) {
        let changed = id != sessionID || externalSession != nil
        sessionID = id
        if externalSession != nil {
            externalSession = nil
            resumeButton.isHidden = true
            for v in [reviewButton, finishButton, divider, worktreeButton, stopButton, windowButton] as [NSView] { v.isHidden = false }
        }
        let has = record != nil
        for v in [headerBox, content, composerBox] as [NSView] { v.isHidden = !has }
        placeholder.isHidden = has
        if changed { transcriptView.reset(); composer.string = "" }
        refresh(forceBottom: changed)
    }

    /// Shows a Claude Code CLI session read-only, with a Resume in Terminal button instead of the composer.
    func showExternal(_ session: ExternalSession, items: [TranscriptItem]) {
        sessionID = nil
        externalSession = session
        for v in [headerBox, content] as [NSView] { v.isHidden = false }
        composerBox.isHidden = true
        placeholder.isHidden = true
        for v in [reviewButton, finishButton, divider, worktreeButton, stopButton, windowButton] as [NSView] { v.isHidden = true }
        resumeButton.isHidden = false
        titleLabel.stringValue = session.title
        subtitleLabel.stringValue = "Ran in Claude Code CLI · read-only" + (session.branch.map { " · \($0)" } ?? "")
        transcriptView.reset()
        transcriptView.update(items, forceBottom: true)
    }

    var headerNote: String { subtitleLabel.stringValue }
    var isReadOnlyExternal: Bool { externalSession != nil && composerBox.isHidden }
    var resumeVisible: Bool { !resumeButton.isHidden }
    @objc private func resumeTapped() { if let s = externalSession { onResumeExternal?(s) } }

    /// Re-reads the record and transcript; cheap when nothing changed.
    func refresh(forceBottom: Bool = false) {
        guard let rec = record else {
            if sessionID != nil { show(nil) }
            return
        }
        titleLabel.stringValue = rec.title
        let agent = manager.profile(rec.profileID)?.name ?? rec.profileID
        subtitleLabel.stringValue = "\(agent) · \(SessionFormat.statusText(rec.status)) · \(rec.branch)"
        if let d = rec.diffStat, d.added + d.removed > 0 {
            reviewButton.title = "Review Changes (\(SessionFormat.diffText(d)))"
        } else {
            reviewButton.title = "Review Changes"
        }
        reviewButton.invalidateIntrinsicContentSize()
        reviewButton.needsDisplay = true
        reviewButton.isEnabled = true  // Files and Info remain available without pending changes.
        worktreeButton.isEnabled = !rec.worktreeRemoved
        stopButton.isEnabled = rec.status.isActive
        let isXal = manager.profile(rec.profileID)?.runner == .xalHeadless
        composer.isEditable = !rec.worktreeRemoved && !isXal
        sendButton.isEnabled = !rec.worktreeRemoved && !isXal
        modeButton.isEnabled = !rec.worktreeRemoved && !isXal
        if rec.worktreeRemoved {
            composer.placeholder = "The worktree was removed; start a new session to continue."
        } else if isXal {
            composer.placeholder = "Xal runs one task per session. Start a new Xal session for another task."
        } else {
            composer.placeholder = "Message the agent — ⌘↩ to send, ⎋ to cancel"
        }
        composer.needsDisplay = true
        finishButton.isEnabled = !rec.worktreeRemoved && (rec.finish == .none || rec.status != .done)
        let active = rec.status.isActive
        cancelButton.isHidden = !active
        sendButton.title = active ? "Queue" : "Send"
        sendButton.invalidateIntrinsicContentSize()
        sendButton.needsDisplay = true
        refreshModes()
        refreshConfigControls()
        transcriptView.update(manager.transcript(rec.id).items, forceBottom: forceBottom)
    }

    private func refreshModes() {
        guard let id = sessionID else { return }
        let modes = manager.modes(id)
        let ids = modes.map(\.id)
        modeButton.isHidden = modes.isEmpty
        guard ids != shownModes else { return }
        shownModes = ids
        modeIDs = ids
        modeNames = modes.map(\.name)
        modeIndex = min(modeIndex, max(0, ids.count - 1))
        updateModeTitle()
    }

    private func updateModeTitle() {
        modeButton.title = (modeNames.indices.contains(modeIndex) ? modeNames[modeIndex] : "Mode") + "  ▾"
        modeButton.invalidateIntrinsicContentSize()
        modeButton.needsDisplay = true
    }

    private func refreshConfigControls() {
        guard let id = sessionID else {
            modelButton.isHidden = true
            effortButton.isHidden = true
            return
        }
        let options = manager.configOptions(id)
        updateConfigButton(modelButton, option: options.first { $0.category.lowercased() == "model" })
        updateConfigButton(effortButton, option: options.first {
            ["effort", "thought_level"].contains($0.category.lowercased())
        })
    }

    private func updateConfigButton(_ button: NSButton, option: AgentConfigOption?) {
        guard let option else { button.isHidden = true; return }
        button.isHidden = option.options.isEmpty
        let title = option.options.first { $0.value == option.currentValue }?.name ?? option.currentValue
        button.title = title + "  ▾"
        button.invalidateIntrinsicContentSize()
        button.needsDisplay = true
    }

    // MARK: Actions

    @objc private func review() { if let id = sessionID { onReview?(id) } }
    @objc private func finish() { if let id = sessionID { onFinish?(id) } }
    @objc private func openWorktree() { if let r = record { onOpenWorktree?(r.worktreePath) } }
    @objc private func stop() { if let id = sessionID { manager.stop(id) } }
    @objc private func openWindow() { if let id = sessionID { onOpenInWindow?(id) } }
    @objc private func sendTapped() { send() }
    @objc private func cancelTapped() { cancelTurn() }
    @objc private func showModeMenu() {
        let menu = NSMenu()
        for (i, n) in modeNames.enumerated() {
            let item = NSMenuItem(title: n, action: #selector(modePicked(_:)), keyEquivalent: "")
            item.target = self; item.tag = i; item.state = i == modeIndex ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: modeButton.bounds.height + 2), in: modeButton)
    }

    @objc private func showModelMenu() { showConfigMenu(category: "model", from: modelButton) }
    @objc private func showEffortMenu() { showConfigMenu(category: "effort", from: effortButton) }

    private func showConfigMenu(category: String, from button: NSButton) {
        guard let id = sessionID else { return }
        let aliases = category == "model" ? ["model"] : ["effort", "thought_level"]
        let options = manager.configOptions(id).filter { aliases.contains($0.category.lowercased()) }
        let choices = options.flatMap { option in option.options.map { (id: option.id, value: $0.value, name: $0.name) } }
        guard !choices.isEmpty else { return }
        configMenuChoices = choices.map { (id: $0.id, value: $0.value) }
        let menu = NSMenu()
        for (index, choice) in choices.enumerated() {
            let item = NSMenuItem(title: choice.name, action: #selector(configOptionPicked(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 2), in: button)
    }

    @objc private func configOptionPicked(_ item: NSMenuItem) {
        guard configMenuChoices.indices.contains(item.tag) else { return }
        let choice = configMenuChoices[item.tag]
        Task { await selectConfigOption(configID: choice.id, value: choice.value) }
    }

    func selectConfigOption(category: String, value: String) async {
        guard let id = sessionID else { return }
        let aliases = category == "model" ? ["model"] : [category, "thought_level"]
        guard let option = manager.configOptions(id).first(where: { aliases.contains($0.category.lowercased()) }) else { return }
        await selectConfigOption(configID: option.id, value: value)
    }

    private func selectConfigOption(configID: String, value: String) async {
        guard let id = sessionID else { return }
        await manager.setConfigOption(id, configID: configID, value: value)
        refreshConfigControls()
    }

    @objc private func modePicked(_ item: NSMenuItem) {
        guard let id = sessionID, modeIDs.indices.contains(item.tag) else { return }
        modeIndex = item.tag
        updateModeTitle()
        let m = modeIDs[item.tag]
        Task { await manager.setMode(id, m) }
    }

    func send() {
        guard let id = sessionID else { return }
        let text = composer.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        composer.string = ""
        composer.needsDisplay = true
        Task { await manager.send(id, prompt: text, attachments: []) }
    }

    func cancelTurn() {
        guard let id = sessionID, record?.status.isActive == true else { return }
        manager.cancel(id)
    }

    /// Test hook.
    var composerText: String { get { composer.string } set { composer.string = newValue } }
    var composerEnabledForTesting: Bool { composer.isEditable && sendButton.isEnabled }
    var composerPlaceholderForTesting: String { composer.placeholder }
}
