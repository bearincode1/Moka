import AppKit
import MokaCore
import MokaTasks

/// Multi-line composer: Enter sends, Shift+Enter (or ⌥↩) inserts a newline, ⌘↩ also sends, ⎋ cancels the running turn.
@MainActor final class ComposerTextView: NSTextView {
    var onSend: (() -> Void)?
    var onEscape: (() -> Void)?
    var onFocusChange: ((Bool) -> Void)?
    /// Files dropped on the composer become attachments instead of pasted paths.
    var onDropFiles: (([URL]) -> Void)?
    var placeholder = "" { didSet { needsDisplay = true } }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if let onDropFiles,
           let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            onDropFiles(urls)
            return true
        }
        return super.performDragOperation(sender)
    }

    override func keyDown(with event: NSEvent) {
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        if isReturn, !hasMarkedText() {
            let mods = event.modifierFlags.intersection([.shift, .option, .command, .control])
            if mods.isEmpty || mods == .command { onSend?(); return }
            if mods == .shift || mods == .option { insertNewline(nil); return }
        }
        if event.keyCode == 53 { onEscape?(); return }
        super.keyDown(with: event)
    }
    override func becomeFirstResponder() -> Bool { let r = super.becomeFirstResponder(); if r { onFocusChange?(true) }; return r }
    override func resignFirstResponder() -> Bool { let r = super.resignFirstResponder(); if r { onFocusChange?(false) }; return r }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty else { return }
        let p = NSMutableParagraphStyle(); p.lineBreakMode = .byTruncatingTail
        let x = textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0)
        placeholder.draw(in: NSRect(x: x, y: textContainerInset.height, width: max(0, bounds.width - x - textContainerInset.width), height: 20),
                         withAttributes: [.font: font ?? UI.Font.base(), .foregroundColor: TX.secondary, .paragraphStyle: p])
    }
    override func didChangeText() { super.didChangeText(); needsDisplay = true }
}

/// The composer's card: the document fill, a hairline rim (the accent while the text has focus), radius 12.
@MainActor final class ComposerFrame: NSView {
    var focused = false { didSet { refresh() } }
    /// Draws as a form field (raised fill, field radius, input rim) instead of the chat composer's card.
    var isField = false { didSet { refresh() } }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); refresh() }
    func refresh() {
        let t = ChromeTheme.current(for: self)
        if isField {
            layer?.cornerRadius = FieldStyle.radius
            layer?.backgroundColor = t.inputFill.cgColor
            layer?.borderWidth = focused ? 1.5 : 1
            layer?.borderColor = (focused ? t.accent : t.inputRim).cgColor
            return
        }
        layer?.cornerRadius = FolioAgent.cardRadius
        layer?.backgroundColor = t.document.cgColor
        layer?.borderWidth = 1
        layer?.borderColor = (focused ? t.accent : t.hairline).cgColor
    }
}

/// Header, transcript and composer for one session. Used in the panel (in the centre or beside the editor) and in
/// detached windows. Folio II: a "My brews" header with the session's title and actions, the conversation, and the
/// composer card ("Ask a follow-up…", the attach button, the agent's picker and the send button).
@MainActor public final class SessionDetailView: NSView, NSTextViewDelegate {
    public private(set) var sessionID: UUID?
    var onOpenFile: ((String, Int) -> Void)?
    /// Makes the session's worktree Moka's active one; nil leaves the header's button out.
    var onOpenWorktree: ((String) -> Void)? { didSet { syncWorktreeButton() } }
    var onFinish: ((UUID) -> Void)?
    var onReview: ((UUID) -> Void)?
    /// A changed file of a session whose worktree is gone, opened from its kept history.
    var onOpenHistoryFile: ((UUID, HistoryFile) -> Void)?
    var onOpenInWindow: ((UUID) -> Void)?
    var onResumeExternal: ((ExternalSession) -> Void)?
    var onContinueExternal: ((ExternalSession) -> Void)?
    /// Why the user cannot message a session now (shown in place of the composer's placeholder), or nil.
    var composerLock: (UUID) -> String? = { _ in nil }
    /// Whether the host lets the user finish a session.
    var canFinish: (UUID) -> Bool = { _ in true }
    /// Whether a workflow's run owns the workflow session (its Finish and delete do): such a session never shows Finish.
    var workflowSessionOwned: (UUID) -> Bool = { _ in true }
    /// The user sent a message to the session.
    var onSend: ((UUID) -> Void)?
    private(set) var externalSession: ExternalSession?
    private let resumeButton = FolioButton(.secondary, title: "Resume in Terminal", compact: true)
    private let continueButton = FolioButton(.primary, title: "Continue in Moka", compact: true)

    private let manager: SessionManager
    private let settings: AppSettings
    /// "My brews": the conversation column's heading, with the cup.
    let brewsLabel = oneLineLabel(size: 15)
    private let cupIcon = NSImageView()
    /// The session's title, after the heading.
    let titleLabel = oneLineLabel(size: 13)
    static let titleCompression = NSLayoutConstraint.Priority(300)
    /// Agent · model · where · cost · files, after the title while the header is wide.
    let subtitleLabel = oneLineLabel(size: 12)
    private let headerSpinner = MokaLoadingView()
    var themeObserver: NSObjectProtocol?
    private var appliedLookKey: String?
    let moreButton = FolioIconButton(icon: "more", tip: "More")
    private let inspectorButton = FolioIconButton(icon: "info.circle", tip: "Show / Hide Session Details (⌥⌘I)")
    /// Beside the editor ⇄ in the centre (the host moves this view); nil (detached windows) hides it.
    let besideButton = FolioIconButton(icon: "right", tip: "Show Beside Editor")
    /// The heading's +: a new session (the host's draft); nil hides it.
    private let newButton = FolioIconButton(icon: "plus", tip: "New Session")
    public var onToggleBeside: (() -> Void)? { didSet { syncHeaderButtons() } }
    public var onNewSession: (() -> Void)? { didSet { syncHeaderButtons() } }
    /// Whether the host shows this view beside the editor now: the button says where it goes next.
    public var besideShown = false {
        didSet {
            besideButton.active = besideShown
            besideButton.toolTip = besideShown ? "Show in Center" : "Show Beside Editor"
            besideButton.setAccessibilityLabel(besideButton.toolTip)
            syncHeaderButtons()
        }
    }
    /// Shows or hides the details sidebar beside the conversation (the host owns it); nil (detached windows) hides
    /// the button.
    public var onToggleInspector: (() -> Void)? { didSet { syncHeaderButtons() } }
    /// Whether the host shows the details sidebar now: the button is tinted while it does.
    public var inspectorShown = false { didSet { inspectorButton.active = inspectorShown } }
    /// Opens a terminal in the session's worktree (the ⋯ menu); nil leaves the item out.
    public var onOpenTerminal: ((UUID) -> Void)?
    /// Rename / delete from the ⋯ menu (the panel owns the dialogs).
    var onRename: ((UUID) -> Void)?
    var onDelete: ((UUID) -> Void)?
    /// "Changes +n −m": opens the review.
    let reviewButton = FolioButton(.secondary, title: "Changes", compact: true)
    /// Finish has no key binding, so it shows no shortcut either.
    let finishButton = FolioButton(.primary, title: "Finish…", compact: true)
    /// Switch to Worktree: a titled button where there is room, the icon alone in a narrower header.
    let worktreeButton = FolioIconButton(icon: "folder", tip: "Switch to Worktree")
    let worktreeTextButton = FolioButton(.quiet, title: "Switch to Worktree", compact: true)
    /// The worktree Moka is on (the host keeps it up to date).
    public var currentWorktree: String? { didSet { if currentWorktree != oldValue { syncWorktreeButton() } } }
    private let placeholder = EmptyState(symbol: "cup", title: "Select a session")
    private let headerBox = ThemedView()
    private let headerRule = HairlineView()
    private let content: ThemedView = { let v = ThemedView(); v.fill = { $0.editor }; return v }()
    let composerBox = ThemedView()
    let composerFrame = ComposerFrame()
    private let composerScroll = NSScrollView()
    let composer = ComposerTextView()
    private var composerHeight: NSLayoutConstraint!
    private let attachButton = FolioIconButton(icon: "plus", tip: "Attach files")
    private let attachmentChips = ContextChipsView()
    private var attachments: [(name: String, block: ContentBlock)] = []
    /// The editor's selection and open file, offered as dashed chips; one goes with the message once clicked.
    public var suggestions: [Attachment] = [] { didSet { if suggestions != oldValue { refreshChips() } } }
    private var shownSuggestions: [Attachment] = []
    /// "Codex ⌄": the session's agent, and a menu of its model, effort and mode when it reports them.
    let agentChip = AgentChipButton()
    let sendButton = SendButton()
    private let cancelButton = FolioIconButton(icon: "pause", tip: "Cancel the running turn (⎋)")
    private var transcriptView: TranscriptView!
    /// Shown in the middle of the conversation while the session starts and its transcript is still empty.
    let startingPot = MokaLoadingView()
    private let startingLabel = oneLineLabel(size: 13)
    static let startingPotSide: CGFloat = 40
    /// The text under the starting pot, or nil when it is not shown (tests).
    var startingNote: String? { startingLabel.isHidden ? nil : startingLabel.stringValue }
    private var configMenuChoices: [(id: String, value: String)] = []

    public init(manager: SessionManager, settings: AppSettings) {
        self.manager = manager
        self.settings = settings
        super.init(frame: .zero)
        build()
        themeObserver = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.themeChanged() }
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let o = themeObserver { NotificationCenter.default.removeObserver(o) } }
    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); themeChanged() }

    private var editorFont: NSFont {
        NSFont(name: settings.fontName, size: max(10, settings.fontSize - 1)) ?? UI.Font.monoUI(max(10, settings.fontSize - 1))
    }

    private func build() {
        headerBox.fill = { $0.editor }
        composerBox.fill = { $0.editor }
        for v in [headerBox, headerRule, content, composerBox] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        placeholder.center(in: self, of: self)

        reviewButton.target = self; reviewButton.action = #selector(review)
        reviewButton.toolTip = "Review changes"
        finishButton.target = self; finishButton.action = #selector(finish)
        for b in [worktreeButton, worktreeTextButton] as [NSButton] { b.target = self; b.action = #selector(openWorktree) }
        // Header: [cup] My brews  title  subtitle  [spinner] … actions.
        cupIcon.image = FolioAgent.icon("cup", size: 17)
        cupIcon.contentTintColor = TX.accent
        cupIcon.translatesAutoresizingMaskIntoConstraints = false
        cupIcon.setAccessibilityElement(false)
        brewsLabel.stringValue = "My brews"
        brewsLabel.setContentHuggingPriority(.required, for: .horizontal)
        brewsLabel.setContentCompressionResistancePriority(.init(950), for: .horizontal)
        headerSpinner.isDisplayedWhenStopped = false
        headerSpinner.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.setContentHuggingPriority(.init(100), for: .horizontal)
        // Above the stack's own hugging (250), so free space goes to the spacer and not into cutting the title;
        // below the controls (900), so a narrow header still cuts the title first.
        titleLabel.setContentCompressionResistancePriority(Self.titleCompression, for: .horizontal)
        subtitleLabel.setContentCompressionResistancePriority(.init(200), for: .horizontal)
        resumeButton.target = self; resumeButton.action = #selector(resumeTapped); resumeButton.isHidden = true
        continueButton.target = self; continueButton.action = #selector(continueTapped); continueButton.isHidden = true
        moreButton.target = self; moreButton.action = #selector(showMoreMenu)
        inspectorButton.target = self; inspectorButton.action = #selector(toggleInspector)
        besideButton.target = self; besideButton.action = #selector(toggleBeside)
        newButton.target = self; newButton.action = #selector(newSessionTapped)
        for b in [worktreeButton, worktreeTextButton, inspectorButton, besideButton, newButton] as [NSView] { b.isHidden = true }
        let controls = NSStackView(views: [continueButton, resumeButton, worktreeButton, worktreeTextButton, reviewButton, finishButton,
                                           newButton, besideButton, moreButton, inspectorButton])
        headerControls = controls
        controls.orientation = .horizontal; controls.spacing = 2; controls.alignment = .centerY
        for v in [worktreeTextButton, reviewButton, finishButton] as [NSView] { controls.setCustomSpacing(UI.Space.s, after: v) }
        controls.translatesAutoresizingMaskIntoConstraints = false
        controls.setContentHuggingPriority(.required, for: .horizontal)
        controls.setContentCompressionResistancePriority(.init(900), for: .horizontal)
        let spacer = NSView(); spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let strip = NSStackView(views: [cupIcon, brewsLabel, titleLabel, subtitleLabel, headerSpinner, spacer, controls])
        strip.orientation = .horizontal; strip.spacing = UI.Space.s; strip.alignment = .centerY
        strip.setCustomSpacing(6, after: cupIcon)
        strip.setCustomSpacing(10, after: brewsLabel)
        strip.translatesAutoresizingMaskIntoConstraints = false
        headerBox.addSubview(strip)
        NSLayoutConstraint.activate([
            cupIcon.widthAnchor.constraint(equalToConstant: 17), cupIcon.heightAnchor.constraint(equalToConstant: 17),
            headerSpinner.widthAnchor.constraint(equalToConstant: 14), headerSpinner.heightAnchor.constraint(equalToConstant: 14),
            headerBox.heightAnchor.constraint(equalToConstant: FolioAgent.headerHeight),
            strip.leadingAnchor.constraint(equalTo: headerBox.leadingAnchor, constant: 20), strip.trailingAnchor.constraint(equalTo: headerBox.trailingAnchor, constant: -12),
            strip.centerYAnchor.constraint(equalTo: headerBox.centerYAnchor),
        ])

        transcriptView = TranscriptView(context: { [weak self] in self?.makeContext() ?? TranscriptContext(font: UI.Font.ui(UI.Font.base), codeFont: UI.Font.monoUI(UI.Font.body), worktree: "", queuedUserIDs: [], onOpenFile: { _, _ in }, onAnswer: { _, _ in }) })
        transcriptView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(transcriptView)
        for v in [startingPot, startingLabel] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(v) }
        startingLabel.alignment = .center
        startingLabel.textColor = TX.secondary
        startingLabel.isHidden = true
        NSLayoutConstraint.activate([
            startingPot.widthAnchor.constraint(equalToConstant: Self.startingPotSide),
            startingPot.heightAnchor.constraint(equalToConstant: Self.startingPotSide),
            startingPot.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            startingPot.centerYAnchor.constraint(equalTo: content.centerYAnchor, constant: -16),
            startingLabel.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            startingLabel.topAnchor.constraint(equalTo: startingPot.bottomAnchor, constant: 10),
            startingLabel.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: 12),
        ])

        composer.delegate = self
        composer.isRichText = false
        composer.textColor = TX.text
        composer.drawsBackground = false
        composer.isAutomaticQuoteSubstitutionEnabled = false
        composer.isAutomaticDashSubstitutionEnabled = false
        composer.allowsUndo = true
        composer.isVerticallyResizable = true
        composer.isHorizontallyResizable = false
        composer.autoresizingMask = [.width]
        composer.textContainer?.widthTracksTextView = true
        composer.textContainerInset = NSSize(width: 0, height: 2)
        composer.placeholder = Self.composerPlaceholder
        composer.toolTip = Self.composerKeys
        composer.setAccessibilityLabel("Message")
        composer.onDropFiles = { [weak self] urls in self?.attach(urls) }
        composer.onSend = { [weak self] in self?.send() }
        composer.onEscape = { [weak self] in self?.cancelTurn() }
        composer.onFocusChange = { [weak self] f in self?.composerFrame.focused = f }
        composerScroll.documentView = composer
        composerScroll.hasVerticalScroller = true
        composerScroll.autohidesScrollers = true
        composerScroll.drawsBackground = false
        composerScroll.translatesAutoresizingMaskIntoConstraints = false
        sendButton.target = self; sendButton.action = #selector(sendTapped)
        // Return sends from the text view; ⌘↵ sends from anywhere in the window (repeated IME guard in sendTapped).
        sendButton.keyEquivalent = "\r"
        sendButton.keyEquivalentModifierMask = .command
        cancelButton.target = self; cancelButton.action = #selector(cancelTapped)
        attachButton.target = self; attachButton.action = #selector(attachTapped)
        agentChip.target = self; agentChip.action = #selector(showAgentMenu)
        attachmentChips.isHidden = true
        attachmentChips.onRemove = { [weak self] i in self?.removeAttachment(at: i) }
        attachmentChips.onAddSuggestion = { [weak self] i in
            guard let self, self.shownSuggestions.indices.contains(i) else { return }
            self.addContext([self.shownSuggestions[i]])
        }
        let barSpacer = NSView(); barSpacer.translatesAutoresizingMaskIntoConstraints = false
        barSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        barSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let bar = NSStackView(views: [attachButton, agentChip, attachmentChips, barSpacer, cancelButton, sendButton])
        bar.orientation = .horizontal; bar.spacing = 4; bar.alignment = .centerY
        bar.setCustomSpacing(8, after: agentChip)
        bar.translatesAutoresizingMaskIntoConstraints = false
        composerFrame.addSubview(composerScroll); composerFrame.addSubview(bar)
        composerBox.addSubview(composerFrame)
        composerHeight = composerScroll.heightAnchor.constraint(equalToConstant: Self.composerMinHeight)

        NSLayoutConstraint.activate([
            headerBox.leadingAnchor.constraint(equalTo: leadingAnchor), headerBox.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerBox.topAnchor.constraint(equalTo: topAnchor),
            headerRule.leadingAnchor.constraint(equalTo: leadingAnchor), headerRule.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerRule.topAnchor.constraint(equalTo: headerBox.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor), content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: headerRule.bottomAnchor), content.bottomAnchor.constraint(equalTo: composerBox.topAnchor),
            transcriptView.leadingAnchor.constraint(equalTo: content.leadingAnchor), transcriptView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            transcriptView.topAnchor.constraint(equalTo: content.topAnchor), transcriptView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            composerBox.leadingAnchor.constraint(equalTo: leadingAnchor), composerBox.trailingAnchor.constraint(equalTo: trailingAnchor),
            composerFrame.centerXAnchor.constraint(equalTo: composerBox.centerXAnchor),
            composerFrame.widthAnchor.constraint(lessThanOrEqualToConstant: TX.column),
            composerFrame.leadingAnchor.constraint(greaterThanOrEqualTo: composerBox.leadingAnchor, constant: Self.composerInset),
            composerFrame.topAnchor.constraint(equalTo: composerBox.topAnchor, constant: 8),
            composerFrame.bottomAnchor.constraint(equalTo: composerBox.bottomAnchor, constant: -Self.composerInset),
            composerScroll.leadingAnchor.constraint(equalTo: composerFrame.leadingAnchor, constant: 14), composerScroll.trailingAnchor.constraint(equalTo: composerFrame.trailingAnchor, constant: -14),
            composerScroll.topAnchor.constraint(equalTo: composerFrame.topAnchor, constant: 14), composerHeight,
            bar.leadingAnchor.constraint(equalTo: composerFrame.leadingAnchor, constant: 8), bar.trailingAnchor.constraint(equalTo: composerFrame.trailingAnchor, constant: -14),
            bar.topAnchor.constraint(equalTo: composerScroll.bottomAnchor, constant: 8), bar.bottomAnchor.constraint(equalTo: composerFrame.bottomAnchor, constant: -12),
        ])
        let wide = composerFrame.leadingAnchor.constraint(equalTo: composerBox.leadingAnchor, constant: Self.composerInset)
        wide.priority = .init(490); wide.isActive = true   // below the window's stay-put 500: the composer never resizes its window
        let fill = composerFrame.trailingAnchor.constraint(equalTo: composerBox.trailingAnchor, constant: -Self.composerInset)
        fill.priority = .init(490); fill.isActive = true
        // The split hands the pane a zero-height frame before its first layout; let the edge pin give way then.
        let bottomPin = composerBox.bottomAnchor.constraint(equalTo: bottomAnchor)
        bottomPin.priority = .init(750)
        bottomPin.isActive = true
        applyLook()
        show(nil)
    }

    /// The conversation's width when it sits beside the editor (the editor takes every other change).
    public static let besideWidth: CGFloat = FolioAgent.besideWidth
    static let composerPlaceholder = "Ask a follow-up…"
    static let composerKeys = "⏎ send  ·  ⇧⏎ new line  ·  ⎋ interrupt"
    static let composerMinHeight: CGFloat = 40
    static let composerMaxHeight: CGFloat = 200
    static let composerInset: CGFloat = 18

    public func textDidChange(_ notification: Notification) {
        guard notification.object as? NSTextView === composer, let lm = composer.layoutManager, let tc = composer.textContainer else { return }
        lm.ensureLayout(for: tc)
        let h = lm.usedRect(for: tc).height + composer.textContainerInset.height * 2
        composerHeight.constant = min(Self.composerMaxHeight, max(Self.composerMinHeight, ceil(h)))
        saveDraft()
    }

    // MARK: Drafts

    /// Keeps the unsent text and attachments with the session (shared with detached windows through the manager).
    private func saveDraft() {
        guard let id = sessionID, record != nil else { return }
        manager.setDraft(id, SessionManager.Draft(text: composer.string, attachments: attachments))
    }

    private func restoreDraft() {
        let d = sessionID.flatMap { manager.draft($0) }
        composer.string = d?.text ?? ""
        attachments = d?.attachments ?? []
        refreshChips()
        composer.needsDisplay = true
        if let lm = composer.layoutManager, let tc = composer.textContainer {
            lm.ensureLayout(for: tc)
            let h = lm.usedRect(for: tc).height + composer.textContainerInset.height * 2
            composerHeight.constant = min(Self.composerMaxHeight, max(Self.composerMinHeight, ceil(h)))
        }
        if !composer.string.isEmpty { composer.setSelectedRange(NSRange(location: (composer.string as NSString).length, length: 0)) }
    }

    @objc private func attachTapped() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true; panel.canChooseDirectories = true; panel.allowsMultipleSelection = true
        panel.prompt = "Attach"
        let apply: (NSApplication.ModalResponse) -> Void = { [weak self] r in
            guard r == .OK, let self else { return }
            self.attach(panel.urls)
        }
        if let w = window { panel.beginSheetModal(for: w, completionHandler: apply) } else { apply(panel.runModal()) }
    }

    /// Adds files to the next message (sent as resource links).
    func attach(_ urls: [URL]) {
        for u in urls { attachments.append((u.lastPathComponent, .resourceLink(uri: u.absoluteString, name: u.lastPathComponent))) }
        refreshChips()
        saveDraft()
    }

    /// Adds code or files to the next message as chips; ones already attached are skipped.
    public func addContext(_ items: [Attachment]) {
        for a in items where !attachments.contains(where: { $0.block == a.block }) { attachments.append((a.chipName, a.block)) }
        refreshChips()
        saveDraft()
    }

    private func removeAttachment(at i: Int) {
        guard attachments.indices.contains(i) else { return }
        attachments.remove(at: i)
        refreshChips()
        saveDraft()
    }
    /// The attachments, then the suggestions not attached yet (none while the composer takes no messages).
    private func refreshChips() {
        shownSuggestions = record != nil && composer.isEditable
            ? suggestions.filter { s in !attachments.contains { $0.block == s.block } } : []
        attachmentChips.show(attachments.map(\.name), suggested: shownSuggestions.map(\.chipName))
    }
    var chipsForTesting: ContextChipsView { attachmentChips }
    var pendingAttachmentNames: [String] { attachments.map(\.name) }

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
        let removed = rec?.worktreeRemoved ?? false
        var c = TranscriptContext(font: UI.Font.ui(UI.Font.base), codeFont: editorFont, worktree: rec?.worktreePath ?? externalSession?.cwd ?? "",
                                  queuedUserIDs: queued,
                                  onOpenFile: { [weak self] p, l in self?.onOpenFile?(p, l) },
                                  onAnswer: { [weak self] pid, opt in
                                      guard let self, let id = self.sessionID else { return }
                                      self.manager.answer(id, permission: pid, optionId: opt)
                                  },
                                  // With the worktree gone there is nothing to review: reveal the kept Changes list instead.
                                  onReview: { [weak self] in if removed { self?.showDetails() } else { self?.review() } })
        if let id = sessionID {
            c.onAnswerQuestion = { [weak self] q, answers in self?.manager.answerQuestion(id, question: q, answers) }
            c.questionDraft = { [weak self] q in self?.manager.questionDraft(id, question: q) }
            // A workflow's step goes on through its run (Retry).
            if rec?.status == .failed, rec?.origin != .workflow { c.goesOnAt = rec?.limitResetsAt?.addingTimeInterval(manager.limitMargin) }
            c.onGoOnAfterLimit = { [weak self] in self?.manager.goOnAfterLimit(id) }
            c.onQuestionDraft = { [weak self] q, answers in self?.manager.setQuestionDraft(id, question: q, answers) }
            if let undo = manager.turnUndo(id) {
                let messages = manager.transcript(id).items.reduce(0) { if case .user = $1 { return $0 + 1 } else { return $0 } }
                c.undo = (undo, max(0, messages - undo.message))
            }
            c.onUndo = { [weak self] in self?.undoTurn() }
        }
        c.worktreeRemoved = removed
        c.agentName = rec.map(agentName)
        c.lastActivity = rec?.lastActivity
        if removed, let rec, manager.hasHistory(rec.id), onOpenHistoryFile != nil {
            let id = rec.id
            c.onOpenHistoryFile = { [weak self] rel in
                guard let self else { return }
                let known = self.record?.historyFiles?.first { $0.path == rel }
                self.onOpenHistoryFile?(id, known ?? HistoryFile(path: rel, status: "M"))
            }
        }
        return c
    }

    var record: AgentSessionRecord? { sessionID.flatMap { id in manager.sessions.first { $0.id == id } } }

    /// Shows a session (nil clears the view).
    public func show(_ id: UUID?) {
        let changed = id != sessionID || externalSession != nil
        if changed { saveDraft() }
        sessionID = id
        if externalSession != nil {
            externalSession = nil
            resumeButton.isHidden = true; continueButton.isHidden = true
        }
        let has = record != nil
        for v in [headerBox, headerRule, content, composerBox] as [NSView] { v.isHidden = !has }
        placeholder.isHidden = has
        if changed { transcriptView.reset(); restoreDraft() }
        refresh(forceBottom: changed)
        syncHeaderButtons()
    }

    /// Shows a Claude Code CLI session read-only, with a Resume in Terminal button instead of the composer.
    func showExternal(_ session: ExternalSession, items: [TranscriptItem]) {
        saveDraft()
        sessionID = nil
        externalSession = session
        for v in [headerBox, headerRule, content] as [NSView] { v.isHidden = false }
        composerBox.isHidden = true
        placeholder.isHidden = true
        resumeButton.isHidden = false; continueButton.isHidden = false
        titleLabel.stringValue = session.title
        titleLabel.toolTip = session.title
        subtitleLabel.stringValue = "Ran in Claude Code CLI · read-only" + (session.branch.map { " · \($0)" } ?? "")
        headerSpinner.stopAnimation(nil)
        showStarting(false)
        transcriptView.reset()
        transcriptView.update(items, forceBottom: true)
        syncHeaderButtons()
    }

    var headerNote: String { subtitleLabel.stringValue }
    var isReadOnlyExternal: Bool { externalSession != nil && composerBox.isHidden }
    var resumeVisible: Bool { !resumeButton.isHidden }
    var continueVisible: Bool { !continueButton.isHidden }
    @objc private func resumeTapped() { if let s = externalSession { onResumeExternal?(s) } }
    @objc private func continueTapped() { if let s = externalSession { onContinueExternal?(s) } }

    /// Re-reads the record and transcript; cheap when nothing changed.
    func refresh(forceBottom: Bool = false) {
        guard let rec = record else {
            if sessionID != nil { show(nil) }
            return
        }
        titleLabel.stringValue = rec.title
        titleLabel.toolTip = rec.title
        let agent = agentName(rec)
        let task = rec.taskOrigin.map { " · \($0.source == .jira ? "Jira" : "Task") \($0.key)" } ?? ""
        let changed = manager.pendingFiles(rec.id).filter(\.isLastTurn).count
        subtitleLabel.stringValue = Self.headerSubtitle(rec, agent: agent, inPlace: manager.isInPlace(rec), model: modelName(rec.id),
                                                        cost: rec.costUSD, changedFiles: changed) + task
        subtitleLabel.toolTip = subtitleLabel.stringValue
        if rec.status == .working || rec.status == .starting { headerSpinner.startAnimation(nil) } else { headerSpinner.stopAnimation(nil) }
        if let d = rec.diffStat, d.added + d.removed > 0 {
            reviewButton.title = "Changes  " + SessionFormat.diffText(d)
            reviewButton.toolTip = "Review changes (\(SessionFormat.diffText(d)))"
        } else {
            reviewButton.title = "Changes"
            reviewButton.toolTip = "Review changes"
        }
        reviewButton.isEnabled = true  // Files and Info remain available without pending changes.
        syncWorktreeButton()
        applyComposerState(rec)
        finishButton.isEnabled = !rec.worktreeRemoved && (rec.finish == .none || rec.status != .done)
        let active = rec.status.isActive
        cancelButton.isHidden = !active
        sendButton.toolTip = active ? "Queue message (Enter or ⌘↵)" : "Send (Enter or ⌘↵)"
        sendButton.setAccessibilityLabel(active ? "Queue message" : "Send")
        refreshAgentChip(rec)
        let items = manager.transcript(rec.id).items
        transcriptView.update(items, forceBottom: forceBottom, running: active)
        showStarting(rec.status == .starting && items.isEmpty)
        syncHeaderButtons()
    }

    /// The agent's display name (its profile's, else its id).
    func agentName(_ rec: AgentSessionRecord) -> String {
        (manager.profile(rec.profileID) ?? AgentProfile.builtIns.first { $0.id == rec.profileID })?.name ?? rec.profileID
    }

    private func showStarting(_ on: Bool) {
        startingLabel.stringValue = RoastWording.startingNote
        startingLabel.isHidden = !on
        if on { startingPot.startAnimation(nil) } else { startingPot.stopAnimation(nil) }
    }

    /// Whether the composer takes messages, and its placeholder: a removed worktree, the first message's title still
    /// being made, or the host's lock (a workflow run working in the session's worktree) stop it.
    private func applyComposerState(_ rec: AgentSessionRecord) {
        let preparing = rec.firstMessageTitle != nil && rec.status == .starting
        let lock = rec.worktreeRemoved ? nil : composerLock(rec.id)
        composer.isEditable = !rec.worktreeRemoved && !preparing && lock == nil
        sendButton.isEnabled = composer.isEditable
        if rec.worktreeRemoved {
            composer.placeholder = "The worktree was removed; start a new session to continue."
        } else {
            composer.placeholder = lock ?? (rec.status == .asking ? "Answer the question above; messages wait until then."
                                            : Self.composerPlaceholder)
        }
        attachButton.isEnabled = composer.isEditable
        refreshChips()
        composer.needsDisplay = true
        sendButton.needsDisplay = true
    }

    /// Re-reads the host's composer lock and Finish rule (their state changed, not the session's).
    func refreshComposerLock() {
        guard let rec = record else { return }
        applyComposerState(rec)
        syncHeaderButtons()
    }

    /// Finish and Delete belong to whoever owns the worktree: a workflow's run, not its sessions. A workflow session no
    /// run owns (its run was deleted) is the user's.
    static func allowsFinishAndDelete(_ rec: AgentSessionRecord, _ canFinish: (UUID) -> Bool,
                                      _ workflowSessionOwned: (UUID) -> Bool) -> Bool {
        (rec.origin != .workflow || !workflowSessionOwned(rec.id)) && canFinish(rec.id)
    }

    /// "Codex ⌄" (with the model when the agent reports one); its menu lists model, effort and mode choices.
    private func refreshAgentChip(_ rec: AgentSessionRecord) {
        let model = modelName(rec.id) ?? manager.currentModel(rec.id) ?? chipsOverride?.model
        let mode = currentModeName(rec.id) ?? chipsOverride?.mode
        agentChip.title = agentName(rec) + (model.map { " · \($0)" } ?? "")
        agentChip.hasMenu = !manager.configOptions(rec.id).isEmpty || !manager.modes(rec.id).isEmpty
        agentChip.isEnabled = agentChip.hasMenu && !rec.worktreeRemoved
        agentChip.toolTip = (["Agent: \(agentName(rec))"] + [model.map { "Model: \($0)" }, mode.map { "Mode: \($0)" }].compactMap { $0 })
            .joined(separator: "\n")
    }

    private func currentModeName(_ id: UUID) -> String? {
        guard let cur = manager.currentMode(id) else { return nil }
        return manager.modes(id).first { $0.id == cur }?.name ?? cur
    }

    // MARK: Actions

    @objc private func review() { if let id = sessionID { onReview?(id) } }
    @objc private func finish() { if let id = sessionID { onFinish?(id) } }
    @objc private func openWorktree() { if let r = record { onOpenWorktree?(r.worktreePath) } }
    @objc private func stop() { if let id = sessionID { manager.stop(id) } }
    @objc private func openWindow() { if let id = sessionID { onOpenInWindow?(id) } }
    @objc private func toggleInspector() { onToggleInspector?() }
    @objc private func toggleBeside() { onToggleBeside?() }
    @objc private func newSessionTapped() { onNewSession?() }

    /// "Claude · Opus · Current checkout · $0.42 · 3 files": agent, model, where it works (the branch for a worktree),
    /// cost and files changed in the last turn; parts without a value are left out.
    static func headerSubtitle(_ r: AgentSessionRecord, agent: String, inPlace: Bool, model: String?, cost: Double?,
                               changedFiles: Int) -> String {
        var parts = [agent]
        if let model, !model.isEmpty { parts.append(model) }
        if r.conversationOnly != true { parts.append(inPlace ? "Current checkout" : r.branch) }
        if let phase = SessionFormat.phaseText(r), let pr = r.pr { parts.append("\(phase) #\(pr.number)") }
        if let cost { parts.append(SessionFormat.cost(cost)) }
        if changedFiles > 0 { parts.append("\(changedFiles) file\(changedFiles == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }

    /// The model the agent reports as selected, by its display name.
    private func modelName(_ id: UUID) -> String? {
        guard let option = manager.configOptions(id).first(where: { $0.category.lowercased() == "model" }) else { return nil }
        return option.options.first { $0.value == option.currentValue }?.name ?? option.currentValue
    }

    /// Brings up the details sidebar (the kept Changes list of a session whose worktree is gone, for one).
    public func showDetails() { if !inspectorShown { onToggleInspector?() } }

    @objc private func showMoreMenu() {
        guard let rec = record else { return }
        let menu = NSMenu()
        func add(_ title: String, _ symbol: String, _ sel: Selector, enabled: Bool = true) {
            let it = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            it.target = self; it.isEnabled = enabled
            it.image = MokaCore.FolioIconButton.glyph(symbol, size: 15)
            menu.addItem(it)
        }
        menu.autoenablesItems = false
        add("Stop Agent", "stop.fill", #selector(stop), enabled: rec.status.isActive)
        if narrowHeader, rec.conversationOnly != true {
            add(reviewButton.title.replacingOccurrences(of: "  ", with: " "), "plus.forwardslash.minus", #selector(review))
        }
        if let undo = manager.turnUndo(rec.id) {
            add(undo.undone ? "Redo Last Turn" : "Undo Last Turn", undo.undone ? "arrow.uturn.forward" : "arrow.uturn.backward", #selector(undoTurn))
        }
        menu.addItem(.separator())
        let worktree = worktreeSwitch(rec)
        add(worktree.title, worktree.symbol, #selector(openWorktree), enabled: worktree.isEnabled && onOpenWorktree != nil)
        add("Reveal in Finder", "magnifyingglass", #selector(revealWorktree), enabled: !rec.worktreeRemoved)
        add("Copy Branch Name", "arrow.triangle.branch", #selector(copyBranch))
        if onOpenTerminal != nil { add("Open Terminal", "apple.terminal", #selector(openTerminal), enabled: !rec.worktreeRemoved) }
        if compactHeader, Self.allowsFinishAndDelete(rec, canFinish, workflowSessionOwned) {
            menu.addItem(.separator())
            add("Finish…", "checkmark.circle", #selector(finish), enabled: finishButton.isEnabled)
        }
        menu.addItem(.separator())
        if onRename != nil { add("Rename…", "pencil", #selector(renameTapped)) }
        if onDelete != nil, Self.allowsFinishAndDelete(rec, canFinish, workflowSessionOwned) { add("Delete…", "trash", #selector(deleteTapped)) }
        if onOpenInWindow != nil { menu.addItem(.separator()); add("Open in New Window", "macwindow.badge.plus", #selector(openWindow)) }
        lastMoreMenu = menu
        guard !suppressMenuPopUp else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: moreButton.bounds.height + 4), in: moreButton)
    }
    /// Undoes the last turn that changed files or, when that is done, redoes it.
    @objc private func undoTurn() {
        guard undoing == nil, let id = sessionID, let undo = manager.turnUndo(id), let rec = record else { return }
        undoing = Task { [weak self] in
            guard let self else { return }
            defer { self.undoing = nil }
            do {
                let plan = try await self.manager.planUndo(id)
                var overwriting: Set<String> = []
                if let question = UndoQuestion(undone: undo.undone, inPlace: self.manager.isInPlace(rec), files: plan.files.count,
                                               changedSince: plan.changedSince, left: plan.left, commits: plan.commits) {
                    guard let answer = await question.ask(on: self.window) else { return }
                    if answer == .all { overwriting = Set(plan.changedSince) }
                }
                try await self.manager.undoTurn(id, overwriting: overwriting)
            } catch {
                let a = NSAlert()
                a.messageText = undo.undone ? "The turn was not redone" : "The turn was not undone"
                a.informativeText = error.localizedDescription
                a.beginInStyle(for: self.window)
            }
        }
    }
    private var undoing: Task<Void, Never>?
    @objc private func openTerminal() { if let id = sessionID { onOpenTerminal?(id) } }
    @objc private func renameTapped() { if let id = sessionID { onRename?(id) } }
    @objc private func deleteTapped() { if let id = sessionID { onDelete?(id) } }
    private var lastMoreMenu: NSMenu?
    private var suppressMenuPopUp = false
    /// The ⋯ menu's item titles (built without popping it up).
    var moreMenuTitlesForTesting: [String] {
        suppressMenuPopUp = true
        defer { suppressMenuPopUp = false }
        showMoreMenu()
        return lastMoreMenu?.items.filter { !$0.isSeparatorItem }.map(\.title) ?? []
    }
    var subtitleText: String { subtitleLabel.stringValue }

    /// Below this width (a narrow window, a detached panel, beside the editor) Finish moves into the ⋯ menu and the
    /// subtitle goes; below `narrowHeaderWidth` Changes joins it (the turn's "Review changes" stays in the transcript).
    static let compactHeaderWidth: CGFloat = 600
    static let narrowHeaderWidth: CGFloat = 440
    private(set) var compactHeader = false
    private(set) var narrowHeader = false
    /// From this width the Switch to Worktree button has its title; below it, its icon alone. The default
    /// window with the details open leaves the conversation 760, which must show the title.
    static let worktreeTitleWidth: CGFloat = 740
    private(set) var worktreeTitleShown = false

    public override func layout() {
        let compact = bounds.width > 0 && bounds.width < Self.compactHeaderWidth
        let narrow = bounds.width > 0 && bounds.width < Self.narrowHeaderWidth
        let titled = bounds.width >= Self.worktreeTitleWidth
        if compact != compactHeader || narrow != narrowHeader || titled != worktreeTitleShown {
            compactHeader = compact; narrowHeader = narrow; worktreeTitleShown = titled
            syncHeaderButtons()
        }
        super.layout()
    }
    private weak var headerControls: NSStackView?
    /// The header's visible controls and the title, in header coordinates.
    var headerFramesForTesting: [(String, NSRect)] {
        let views: [NSView] = [titleLabel] + (headerControls?.arrangedSubviews.filter { !$0.isHidden } ?? [])
        return views.map { v in ((v as? NSButton)?.title ?? (v as? NSTextField)?.stringValue ?? String(describing: type(of: v)),
                                 v.convert(v.bounds, to: headerBox)) }
    }
    var headerBoundsForTesting: NSRect { headerBox.bounds }
    var detailsButtonForTesting: NSButton { inspectorButton }
    var besideButtonForTesting: NSButton { besideButton }
    var newButtonForTesting: NSButton { newButton }
    @objc private func revealWorktree() { if let r = record { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: r.worktreePath)]) } }
    @objc private func copyBranch() {
        guard let r = record else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(r.branch, forType: .string)
    }
    /// The key equivalent (⌘↵ under a roast) reaches the window before the composer's `keyDown`, so repeat its IME guard here.
    @objc private func sendTapped() { guard !composer.hasMarkedText() else { return }; send() }
    @objc private func cancelTapped() { cancelTurn() }
    /// The agent chip's menu: Model, Effort and Mode sections, each with what the agent offers and the current one ticked.
    @objc private func showAgentMenu() {
        guard let menu = agentMenu() else { return }
        lastAgentMenu = menu
        guard !suppressMenuPopUp else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: agentChip.bounds.height + 2), in: agentChip)
    }
    private var lastAgentMenu: NSMenu?
    /// The agent menu's item titles, section headings included (built without popping it up).
    var agentMenuTitlesForTesting: [String] {
        suppressMenuPopUp = true
        defer { suppressMenuPopUp = false }
        showAgentMenu()
        return lastAgentMenu?.items.filter { !$0.isSeparatorItem }.map(\.title) ?? []
    }

    private func agentMenu() -> NSMenu? {
        guard let id = sessionID else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        configMenuChoices = []
        func section(_ title: String) {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            let h = NSMenuItem(title: title, action: nil, keyEquivalent: ""); h.isEnabled = false
            menu.addItem(h)
        }
        let options = manager.configOptions(id)
        for (title, aliases) in [("Model", ["model"]), ("Effort", ["effort", "thought_level"])] {
            guard let option = options.first(where: { aliases.contains($0.category.lowercased()) }), !option.options.isEmpty else { continue }
            section(title)
            for choice in option.options {
                let item = NSMenuItem(title: choice.name, action: #selector(configOptionPicked(_:)), keyEquivalent: "")
                item.target = self
                item.tag = configMenuChoices.count
                item.state = choice.value == option.currentValue ? .on : .off
                item.indentationLevel = 1
                configMenuChoices.append((id: option.id, value: choice.value))
                menu.addItem(item)
            }
        }
        let modes = manager.modes(id)
        if !modes.isEmpty {
            section("Mode")
            let current = manager.currentMode(id)
            for (i, m) in modes.enumerated() {
                let item = NSMenuItem(title: m.name, action: #selector(modePicked(_:)), keyEquivalent: "")
                item.target = self; item.tag = i; item.indentationLevel = 1
                item.state = m.id == current ? .on : .off
                if !manager.isModeAllowed(id, modeID: m.id, name: m.name) {
                    item.action = nil
                    item.isEnabled = false
                    item.toolTip = "Not available in a read-only session"
                }
                menu.addItem(item)
            }
        }
        return menu.items.isEmpty ? nil : menu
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
        if let rec = record { refreshAgentChip(rec) }
    }

    @objc private func modePicked(_ item: NSMenuItem) {
        guard let id = sessionID else { return }
        let modes = manager.modes(id)
        guard modes.indices.contains(item.tag) else { return }
        let m = modes[item.tag].id
        Task { await manager.setMode(id, m); if let rec = self.record { self.refreshAgentChip(rec) } }
    }

    /// Test hook: called with the text of every message sent.
    var onSendForTesting: ((String) -> Void)?
    func send() {
        guard composer.isEditable, let id = sessionID else { return }
        let text = composer.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        composer.string = ""
        composer.needsDisplay = true
        composerHeight.constant = Self.composerMinHeight
        let blocks = attachments.map(\.block), names = attachments.map(\.name)
        attachments = []
        refreshChips()
        manager.setDraft(id, nil)
        onSendForTesting?(text)
        Task { await manager.send(id, prompt: text, attachments: blocks, names: names) }
        onSend?(id)
    }

    func cancelTurn() {
        guard let id = sessionID, record?.status.isActive == true else { return }
        manager.cancel(id)
    }

    /// Snapshot hook: model / mode chips as an agent would report them.
    var chipsOverride: (model: String?, mode: String?)?
    var composerView: NSTextView { composer }
    var composerPlaceholderText: String { composer.placeholder }
    var transcript: TranscriptView { transcriptView }
    /// Test hook.
    var composerText: String { get { composer.string } set { composer.string = newValue } }
    var composerEnabledForTesting: Bool { composer.isEditable && sendButton.isEnabled }
    var composerPlaceholderForTesting: String { composer.placeholder }
}
