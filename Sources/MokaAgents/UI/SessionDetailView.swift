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

/// The composer's single rounded box; the border turns accent-coloured while the text has focus.
@MainActor final class ComposerFrame: NSView {
    var focused = false { didSet { refresh() } }
    /// Draws as a form field (raised fill, field radius, input rim) instead of the chat composer's own surface.
    var isField = false { didSet { refresh() } }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = UI.Radius.large
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { fatalError() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); refresh() }
    func refresh() {
        let t = ChromeTheme.current(for: self)
        if isField {
            layer?.cornerRadius = FieldStyle.radius
            layer?.cornerCurve = .continuous
            layer?.backgroundColor = t.inputFill.cgColor
            layer?.borderWidth = focused ? 1.5 : 1
            layer?.borderColor = (focused ? t.accent : t.inputRim).cgColor
            return
        }
        if IconCatalog.isRoast(for: self) {
            // Roast: radius 16 on the composer colour, a hairline rim that turns plum (the accent) with focus.
            layer?.cornerRadius = 16
            layer?.cornerCurve = .continuous
            layer?.backgroundColor = t.composer.cgColor
            layer?.borderWidth = 1
            layer?.borderColor = (focused ? t.accent : t.rim).cgColor
            return
        }
        layer?.cornerRadius = UI.Radius.large
        layer?.backgroundColor = t.editor.cgColor
        layer?.borderWidth = focused ? 1.5 : 1
        layer?.borderColor = (focused ? t.accent : t.selected).cgColor
    }
}

/// Round accent send button.
@MainActor final class SendButton: NSButton {
    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        imagePosition = .imageOnly
        image = NSImage(systemSymbolName: "arrow.up", accessibilityDescription: "Send")?.withSymbolConfiguration(.init(pointSize: 12, weight: .bold))
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 28).isActive = true
        heightAnchor.constraint(equalToConstant: UI.Control.regular).isActive = true
        toolTip = "Send (Enter)"
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        (isEnabled ? t.accent : t.selected).setFill()
        NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1)).fill()
        contentTintColor = .white
        super.draw(dirtyRect)
    }
}

/// Header + transcript + composer for one session. Used in the panel and in detached windows.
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
    private let resumeButton = FlatButton(title: "Resume in Terminal", style: .secondary, size: .small, target: nil, action: nil)
    private let continueButton = FlatButton(title: "Continue in Moka", style: .primary, size: .small, target: nil, action: nil)

    private let manager: SessionManager
    private let settings: AppSettings
    let titleLabel = oneLineLabel(size: UI.Font.base, weight: .semibold)
    static let titleCompression = NSLayoutConstraint.Priority(300)
    let subtitleLabel = oneLineLabel(size: UI.Font.caption, color: TX.secondary)
    let headerBadge = ProviderBadge(size: 26)
    private let headerSpinner = MokaLoadingView()
    let headerPill = SessionPill()
    // Roast look (see SessionDetailView+Roast.swift): the controls below replace today's under a Roast theme.
    let pillContent = NSStackView()
    var pillHeight: NSLayoutConstraint!
    var roastBadge: SessionBadgeView?
    var roastBadgeSpec: (provider: String, status: SessionStatus, symbol: String)?
    var isRoastLayout = false
    var appliedRoastKey: String?
    /// Gap under the chips; a Roast leaves more so the glow under the composer is not cut off.
    lazy var chipsBottom = chips.bottomAnchor.constraint(equalTo: composerBox.bottomAnchor, constant: -10)
    var roastObserver: NSObjectProtocol?
    let roastChangesButton = RoastButton(kind: .text(quiet: false), title: "Changes", target: nil, action: nil)
    /// Finish has no key binding, so it shows no shortcut either.
    let roastFinishButton = RoastButton(kind: .primary(shortcut: nil), title: "Finish…", target: nil, action: nil)
    /// Send answers to ⌘↵ (a bare Return sends too, from the text view), so ⌘↵ is the shortcut it shows.
    let roastSendButton = RoastButton(kind: .primary(shortcut: "⌘↵"), title: "Send", target: nil, action: nil)
    let glow = ComposerGlowView()
    let moreButton: ToolbarIconButton
    private let inspectorButton: ToolbarIconButton
    /// Shows or hides the details sidebar beside the conversation (the host owns it); nil (detached windows) hides
    /// the button.
    public var onToggleInspector: (() -> Void)? { didSet { inspectorButton.isHidden = onToggleInspector == nil || externalSession != nil } }
    /// Whether the host shows the details sidebar now: the button is tinted while it does.
    public var inspectorShown = false { didSet { inspectorButton.contentTintColor = inspectorShown ? TX.accent : nil; inspectorButton.needsDisplay = true } }
    /// Opens a terminal in the session's worktree (the ⋯ menu); nil leaves the item out.
    public var onOpenTerminal: ((UUID) -> Void)?
    /// Rename / delete from the ⋯ menu (the panel owns the dialogs).
    var onRename: ((UUID) -> Void)?
    var onDelete: ((UUID) -> Void)?
    let reviewButton = FlatButton(title: "All Changes", style: .secondary, size: .small, target: nil, action: nil)
    let finishButton = FlatButton(title: "Finish…", style: .primary, size: .small, target: nil, action: nil)
    /// Switch to Worktree: a titled button (one per look) where there is room, the icon alone in a narrower header.
    let worktreeButton: ToolbarIconButton
    let worktreeTextButton = FlatButton(title: "Switch to Worktree", style: .secondary, size: .small, target: nil, action: nil)
    let roastWorktreeButton = RoastButton(kind: .text(quiet: false), title: "Switch to Worktree", target: nil, action: nil)
    /// The worktree Moka is on (the host keeps it up to date).
    public var currentWorktree: String? { didSet { if currentWorktree != oldValue { syncWorktreeButton() } } }
    private let stopButton: ToolbarIconButton
    private let windowButton: ToolbarIconButton
    var divider: ThemedView!
    private let placeholder = oneLineLabel(size: 13, color: .secondaryLabelColor)
    private let headerBox = ThemedView()
    private let content: ThemedView = { let v = ThemedView(); v.fill = { $0.editor }; return v }()
    let composerBox = ThemedView()
    let composerFrame = ComposerFrame()
    private let composerScroll = NSScrollView()
    let composer = ComposerTextView()
    private var composerHeight: NSLayoutConstraint!
    private let attachButton = ToolbarIconButton(symbol: "plus", tip: "Attach files", target: nil, action: nil)
    private let attachmentChips = ContextChipsView()
    private var attachments: [(name: String, block: ContentBlock)] = []
    /// The editor's selection and open file, offered as dashed chips; one goes with the message once clicked.
    public var suggestions: [Attachment] = [] { didSet { if suggestions != oldValue { refreshChips() } } }
    private var shownSuggestions: [Attachment] = []
    private let chips = NSStackView()
    private let modelChip = FlatChipButton()
    private let modeButton = FlatChipButton(title: "Mode")
    private let modelButton = FlatChipButton()
    private let effortButton = FlatChipButton()
    private var modeNames: [String] = []
    private var modeIndex = 0
    let sendButton = SendButton()
    private let cancelButton = ToolbarIconButton(symbol: "stop.circle", tip: "Cancel the running turn (⎋)", target: nil, action: nil)
    private var transcriptView: TranscriptView!
    /// Shown in the middle of the conversation while the session starts and its transcript is still empty.
    let startingPot = MokaLoadingView()
    private let startingLabel = oneLineLabel(size: 13, color: .secondaryLabelColor)
    static let startingPotSide: CGFloat = 40
    /// The text under the starting pot, or nil when it is not shown (tests).
    var startingNote: String? { startingLabel.isHidden ? nil : startingLabel.stringValue }
    private var modeIDs: [String] = []
    private var shownModes: [String] = []
    private var configMenuChoices: [(id: String, value: String)] = []

    public init(manager: SessionManager, settings: AppSettings) {
        self.manager = manager
        self.settings = settings
        worktreeButton = ToolbarIconButton(symbol: "folder", tip: "Switch to Worktree", target: nil, action: nil)
        stopButton = ToolbarIconButton(symbol: "stop.fill", tip: "Stop", target: nil, action: nil)
        windowButton = ToolbarIconButton(symbol: "macwindow.badge.plus", tip: "Open in Window", target: nil, action: nil)
        moreButton = ToolbarIconButton(symbol: "ellipsis", tip: "More", target: nil, action: nil)
        inspectorButton = ToolbarIconButton(symbol: "sidebar.right", tip: "Show / Hide Session Details (⌥⌘I)", target: nil, action: nil)
        super.init(frame: .zero)
        build()
        roastObserver = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.themeChanged() }
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let o = roastObserver { NotificationCenter.default.removeObserver(o) } }
    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); themeChanged() }

    private var editorFont: NSFont {
        NSFont(name: settings.fontName, size: max(10, settings.fontSize - 1)) ?? UI.Font.monoUI(max(10, settings.fontSize - 1))
    }

    private func build() {
        headerBox.fill = { $0.editor }
        headerBox.bottomBorder = false
        composerBox.fill = { $0.editor }
        for v in [headerBox, content, composerBox, placeholder] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        placeholder.stringValue = "Select a session"
        placeholder.alignment = .center

        reviewButton.target = self; reviewButton.action = #selector(review)
        reviewButton.toolTip = "Review changes"
        finishButton.target = self; finishButton.action = #selector(finish)
        for b in [worktreeButton, stopButton, windowButton] { b.target = self }
        for b in [worktreeTextButton, roastWorktreeButton] as [NSButton] { b.target = self; b.action = #selector(openWorktree) }
        worktreeButton.action = #selector(openWorktree); stopButton.action = #selector(stop); windowButton.action = #selector(openWindow)
        // Header: [tile | title / agent · branch | spinner] pill on the left, actions on the right.
        headerSpinner.isDisplayedWhenStopped = false
        headerSpinner.translatesAutoresizingMaskIntoConstraints = false
        let titles = NSStackView(views: [titleLabel, subtitleLabel])
        titles.orientation = .vertical; titles.alignment = .leading; titles.spacing = 0
        titles.translatesAutoresizingMaskIntoConstraints = false
        titles.setContentHuggingPriority(.init(100), for: .horizontal)
        // Above the stack's own hugging (250), so free space goes to the spacer and not into cutting the title;
        // below the controls (900), so a narrow header still cuts the title first.
        titles.setContentCompressionResistancePriority(Self.titleCompression, for: .horizontal)
        for v in [headerBadge, titles, headerSpinner] as [NSView] { pillContent.addArrangedSubview(v) }
        pillContent.orientation = .horizontal; pillContent.spacing = UI.Space.s; pillContent.alignment = .centerY
        pillContent.translatesAutoresizingMaskIntoConstraints = false
        headerPill.addSubview(pillContent)
        NSLayoutConstraint.activate([
            pillContent.leadingAnchor.constraint(equalTo: headerPill.leadingAnchor, constant: 6), pillContent.trailingAnchor.constraint(equalTo: headerPill.trailingAnchor, constant: -14),
            pillContent.centerYAnchor.constraint(equalTo: headerPill.centerYAnchor),
            headerSpinner.widthAnchor.constraint(equalToConstant: 14), headerSpinner.heightAnchor.constraint(equalToConstant: 14),
        ])
        pillHeight = headerPill.heightAnchor.constraint(equalToConstant: 38); pillHeight.isActive = true
        headerPill.setContentCompressionResistancePriority(Self.titleCompression, for: .horizontal)
        let pillMin = headerPill.widthAnchor.constraint(greaterThanOrEqualToConstant: 200)
        self.pillMin = pillMin
        pillMin.priority = .init(800); pillMin.isActive = true
        let divider = ThemedView(); self.divider = divider; divider.fill = { $0.selected }; divider.translatesAutoresizingMaskIntoConstraints = false
        divider.widthAnchor.constraint(equalToConstant: 1).isActive = true
        divider.heightAnchor.constraint(equalToConstant: UI.Icon.regular).isActive = true
        resumeButton.target = self; resumeButton.action = #selector(resumeTapped); resumeButton.isHidden = true
        continueButton.target = self; continueButton.action = #selector(continueTapped); continueButton.isHidden = true
        moreButton.target = self; moreButton.action = #selector(showMoreMenu)
        inspectorButton.target = self; inspectorButton.action = #selector(toggleInspector)
        inspectorButton.isHidden = true
        // Stop / window live in the "…" menu; the buttons stay as state for the menu items.
        for b in [worktreeButton, worktreeTextButton, roastWorktreeButton, stopButton, windowButton] as [NSButton] { b.isHidden = true }
        let controls = NSStackView(views: [continueButton, resumeButton, worktreeButton, worktreeTextButton, roastWorktreeButton, reviewButton, roastChangesButton, finishButton, roastFinishButton, divider, moreButton, inspectorButton])
        headerControls = controls
        controls.orientation = .horizontal; controls.spacing = UI.Space.xs; controls.alignment = .centerY
        controls.setCustomSpacing(UI.Space.s, after: finishButton); controls.setCustomSpacing(UI.Space.s, after: roastFinishButton)
        controls.setCustomSpacing(UI.Space.s, after: divider)
        for b in [roastChangesButton, roastFinishButton, roastSendButton] { b.isHidden = true }
        roastChangesButton.target = self; roastChangesButton.action = #selector(review)
        roastFinishButton.target = self; roastFinishButton.action = #selector(finish)
        roastSendButton.target = self; roastSendButton.action = #selector(sendTapped)
        controls.translatesAutoresizingMaskIntoConstraints = false
        controls.setContentHuggingPriority(.required, for: .horizontal)
        controls.setContentCompressionResistancePriority(.init(900), for: .horizontal)
        let spacer = NSView(); spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let strip = NSStackView(views: [headerPill, spacer, controls])
        strip.orientation = .horizontal; strip.spacing = UI.Space.m; strip.alignment = .centerY
        strip.translatesAutoresizingMaskIntoConstraints = false
        headerBox.addSubview(strip)
        titleLabel.setContentCompressionResistancePriority(Self.titleCompression, for: .horizontal)
        NSLayoutConstraint.activate([
            strip.leadingAnchor.constraint(equalTo: headerBox.leadingAnchor, constant: UI.Space.s), strip.trailingAnchor.constraint(equalTo: headerBox.trailingAnchor, constant: -UI.Space.s),
            strip.topAnchor.constraint(equalTo: headerBox.topAnchor, constant: UI.Space.s), strip.bottomAnchor.constraint(equalTo: headerBox.bottomAnchor, constant: -UI.Space.xs),
        ])

        transcriptView = TranscriptView(context: { [weak self] in self?.makeContext() ?? TranscriptContext(font: UI.Font.ui(UI.Font.base), codeFont: UI.Font.monoUI(UI.Font.body), worktree: "", queuedUserIDs: [], onOpenFile: { _, _ in }, onAnswer: { _, _ in }) })
        transcriptView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(transcriptView)
        for v in [startingPot, startingLabel] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(v) }
        startingLabel.alignment = .center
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
        composer.font = UI.Font.base()
        composer.textColor = TX.text
        composer.drawsBackground = false
        composer.isAutomaticQuoteSubstitutionEnabled = false
        composer.isAutomaticDashSubstitutionEnabled = false
        composer.allowsUndo = true
        composer.isVerticallyResizable = true
        composer.isHorizontallyResizable = false
        composer.autoresizingMask = [.width]
        composer.textContainer?.widthTracksTextView = true
        composer.textContainerInset = NSSize(width: 4, height: 4)
        composer.placeholder = Self.composerPlaceholder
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
        cancelButton.target = self; cancelButton.action = #selector(cancelTapped)
        attachButton.target = self; attachButton.action = #selector(attachTapped)
        modeButton.target = self; modeButton.action = #selector(showModeMenu)
        modeButton.toolTip = "Agent mode"
        modelButton.target = self; modelButton.action = #selector(showModelMenu)
        modelButton.toolTip = "Model used by this agent session"
        effortButton.target = self; effortButton.action = #selector(showEffortMenu)
        effortButton.toolTip = "Thinking effort used by this agent session"
        for b in [modelChip, modeButton] {
            b.isBordered = false
            b.translatesAutoresizingMaskIntoConstraints = false
        }
        modelChip.isEnabled = false
        modelChip.toolTip = "Model reported by the agent"
        attachmentChips.isHidden = true
        attachmentChips.onRemove = { [weak self] i in self?.removeAttachment(at: i) }
        attachmentChips.onAddSuggestion = { [weak self] i in
            guard let self, self.shownSuggestions.indices.contains(i) else { return }
            self.addContext([self.shownSuggestions[i]])
        }
        let barSpacer = NSView(); barSpacer.translatesAutoresizingMaskIntoConstraints = false
        barSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let bar = NSStackView(views: [attachButton, attachmentChips, barSpacer, cancelButton, sendButton, roastSendButton])
        bar.orientation = .horizontal; bar.spacing = 6; bar.alignment = .centerY
        bar.translatesAutoresizingMaskIntoConstraints = false
        chips.orientation = .horizontal; chips.spacing = 14; chips.alignment = .centerY
        chips.translatesAutoresizingMaskIntoConstraints = false
        for button in [modelChip, modelButton, effortButton, modeButton] { chips.addArrangedSubview(button) }
        composerFrame.addSubview(composerScroll); composerFrame.addSubview(bar)
        composerBox.addSubview(glow); composerBox.addSubview(composerFrame); composerBox.addSubview(chips)
        glow.anchor = composerFrame
        glow.isHidden = true
        NSLayoutConstraint.activate([
            glow.leadingAnchor.constraint(equalTo: composerBox.leadingAnchor), glow.trailingAnchor.constraint(equalTo: composerBox.trailingAnchor),
            glow.topAnchor.constraint(equalTo: composerBox.topAnchor), glow.bottomAnchor.constraint(equalTo: composerBox.bottomAnchor),
        ])
        composerHeight = composerScroll.heightAnchor.constraint(equalToConstant: Self.composerMinHeight)

        NSLayoutConstraint.activate([
            headerBox.leadingAnchor.constraint(equalTo: leadingAnchor), headerBox.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerBox.topAnchor.constraint(equalTo: topAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor), content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: headerBox.bottomAnchor), content.bottomAnchor.constraint(equalTo: composerBox.topAnchor),
            transcriptView.leadingAnchor.constraint(equalTo: content.leadingAnchor), transcriptView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            transcriptView.topAnchor.constraint(equalTo: content.topAnchor), transcriptView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            composerBox.leadingAnchor.constraint(equalTo: leadingAnchor), composerBox.trailingAnchor.constraint(equalTo: trailingAnchor),
            composerFrame.centerXAnchor.constraint(equalTo: composerBox.centerXAnchor),
            composerFrame.widthAnchor.constraint(lessThanOrEqualToConstant: TX.column),
            composerFrame.leadingAnchor.constraint(greaterThanOrEqualTo: composerBox.leadingAnchor, constant: 28),
            composerFrame.topAnchor.constraint(equalTo: composerBox.topAnchor, constant: 8),
            composerScroll.leadingAnchor.constraint(equalTo: composerFrame.leadingAnchor, constant: 14), composerScroll.trailingAnchor.constraint(equalTo: composerFrame.trailingAnchor, constant: -14),
            composerScroll.topAnchor.constraint(equalTo: composerFrame.topAnchor, constant: 12), composerHeight,
            bar.leadingAnchor.constraint(equalTo: composerFrame.leadingAnchor, constant: 10), bar.trailingAnchor.constraint(equalTo: composerFrame.trailingAnchor, constant: -10),
            bar.topAnchor.constraint(equalTo: composerScroll.bottomAnchor, constant: 6), bar.bottomAnchor.constraint(equalTo: composerFrame.bottomAnchor, constant: -10),
            chips.leadingAnchor.constraint(equalTo: composerFrame.leadingAnchor, constant: 8),
            chips.topAnchor.constraint(equalTo: composerFrame.bottomAnchor, constant: 8), chipsBottom,
            placeholder.centerXAnchor.constraint(equalTo: centerXAnchor), placeholder.centerYAnchor.constraint(equalTo: centerYAnchor),
            placeholder.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 12),
        ])
        let wide = composerFrame.leadingAnchor.constraint(equalTo: composerBox.leadingAnchor, constant: 28)
        wide.priority = .init(740); wide.isActive = true
        let fill = composerFrame.trailingAnchor.constraint(equalTo: composerBox.trailingAnchor, constant: -28)
        fill.priority = .init(740); fill.isActive = true
        // The split hands the pane a zero-height frame before its first layout; let the edge pin give way then.
        let bottomPin = composerBox.bottomAnchor.constraint(equalTo: bottomAnchor)
        bottomPin.priority = .init(750)
        bottomPin.isActive = true
        applyRoast()
        show(nil)
    }

    static let composerPlaceholder = "Message the agent…   ⏎ send  ·  ⇧⏎ new line  ·  ⎋ interrupt"
    static let composerMinHeight: CGFloat = 52
    static let composerMaxHeight: CGFloat = 200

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
            c.onQuestionDraft = { [weak self] q, answers in self?.manager.setQuestionDraft(id, question: q, answers) }
        }
        c.worktreeRemoved = removed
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
            for v in [reviewButton, finishButton, divider, moreButton] as [NSView] { v.isHidden = false }
            inspectorButton.isHidden = onToggleInspector == nil
        }
        let has = record != nil
        for v in [headerBox, content, composerBox] as [NSView] { v.isHidden = !has }
        placeholder.isHidden = has
        if changed { transcriptView.reset(); restoreDraft() }
        refresh(forceBottom: changed)
        syncRoastControls()
    }

    /// Shows a Claude Code CLI session read-only, with a Resume in Terminal button instead of the composer.
    func showExternal(_ session: ExternalSession, items: [TranscriptItem]) {
        saveDraft()
        sessionID = nil
        externalSession = session
        for v in [headerBox, content] as [NSView] { v.isHidden = false }
        composerBox.isHidden = true
        placeholder.isHidden = true
        for v in [reviewButton, finishButton, divider, moreButton, inspectorButton] as [NSView] { v.isHidden = true }
        resumeButton.isHidden = false; continueButton.isHidden = false
        titleLabel.stringValue = session.title
        titleLabel.toolTip = session.title
        subtitleLabel.stringValue = "Ran in Claude Code CLI · read-only" + (session.branch.map { " · \($0)" } ?? "")
        headerBadge.profileID = "claude"; headerBadge.symbol = "terminal"; headerBadge.muted = false
        roastBadgeSpec = ("claude", .idle, "terminal")
        applyRoast()
        headerSpinner.stopAnimation(nil)
        showStarting(false)
        transcriptView.reset()
        transcriptView.update(items, forceBottom: true)
        syncRoastControls()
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
        let profile = manager.profile(rec.profileID) ?? AgentProfile.builtIns.first { $0.id == rec.profileID }
        let agent = profile?.name ?? rec.profileID
        let task = rec.taskOrigin.map { " · \($0.source == .jira ? "Jira" : "Task") \($0.key)" } ?? ""
        roastBadgeSpec = (rec.profileID, rec.status, profile?.icon ?? "sparkles")
        applyRoast()
        let changed = manager.pendingFiles(rec.id).filter(\.isLastTurn).count
        subtitleLabel.stringValue = Self.headerSubtitle(rec, agent: agent, inPlace: manager.isInPlace(rec), model: modelName(rec.id),
                                                        cost: rec.costUSD, changedFiles: changed) + task
        headerBadge.profileID = rec.profileID; headerBadge.symbol = profile?.icon ?? "sparkles"; headerBadge.muted = rec.status == .done
        if rec.status == .working || rec.status == .starting { headerSpinner.startAnimation(nil) } else { headerSpinner.stopAnimation(nil) }
        headerPill.toolTip = "\(rec.title)\n\(rec.worktreePath)"
        if let d = rec.diffStat, d.added + d.removed > 0 {
            reviewButton.title = "Changes  " + SessionFormat.diffText(d)
            reviewButton.toolTip = "Review changes (\(SessionFormat.diffText(d)))"
        } else {
            reviewButton.title = "Changes"
            reviewButton.toolTip = "Review changes"
        }
        reviewButton.invalidateIntrinsicContentSize()
        reviewButton.needsDisplay = true
        reviewButton.isEnabled = true  // Files and Info remain available without pending changes.
        syncWorktreeButton()
        stopButton.isEnabled = rec.status.isActive
        modeButton.isEnabled = !rec.worktreeRemoved
        applyComposerState(rec)
        finishButton.isEnabled = !rec.worktreeRemoved && (rec.finish == .none || rec.status != .done)
        let active = rec.status.isActive
        cancelButton.isHidden = !active
        sendButton.toolTip = active ? "Queue message (Enter)" : "Send (Enter)"
        sendButton.needsDisplay = true
        refreshModes()
        refreshConfigControls()
        if !modelButton.isHidden { modelChip.isHidden = true }
        chips.isHidden = [modelChip, modelButton, effortButton, modeButton].allSatisfy(\.isHidden)
        let items = manager.transcript(rec.id).items
        transcriptView.update(items, forceBottom: forceBottom, running: active)
        showStarting(rec.status == .starting && items.isEmpty)
        syncRoastControls()
    }

    private func showStarting(_ on: Bool) {
        startingLabel.stringValue = RoastWording.startingNote(roast: IconCatalog.isRoast(for: self))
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
        syncRoastControls()
    }

    /// Finish and Delete belong to whoever owns the worktree: a workflow's run, not its sessions. A workflow session no
    /// run owns (its run was deleted) is the user's.
    static func allowsFinishAndDelete(_ rec: AgentSessionRecord, _ canFinish: (UUID) -> Bool,
                                      _ workflowSessionOwned: (UUID) -> Bool) -> Bool {
        (rec.origin != .workflow || !workflowSessionOwned(rec.id)) && canFinish(rec.id)
    }

    private func refreshModes() {
        guard let id = sessionID else { return }
        let modes = manager.modes(id)
        let ids = modes.map(\.id)
        modeButton.isHidden = modes.isEmpty
        let model = manager.currentModel(id) ?? chipsOverride?.model
        modelChip.isHidden = model == nil
        if let model { styleChip(modelChip, model, symbol: "cpu") }
        if modes.isEmpty, let m = chipsOverride?.mode { modeButton.isHidden = false; styleChip(modeButton, m, symbol: "shield.lefthalf.filled", chevron: true) }
        if let cur = manager.currentMode(id), let i = ids.firstIndex(of: cur) { modeIndex = i }
        chips.isHidden = modeButton.isHidden && model == nil
        guard ids != shownModes else { updateModeTitle(); return }
        shownModes = ids
        modeIDs = ids
        modeNames = modes.map(\.name)
        modeIndex = min(modeIndex, max(0, ids.count - 1))
        updateModeTitle()
    }

    private func updateModeTitle() {
        styleChip(modeButton, modeNames.indices.contains(modeIndex) ? modeNames[modeIndex] : "Mode", symbol: "shield.lefthalf.filled", chevron: true)
    }

    /// A small "icon label" chip under the composer.
    private func styleChip(_ b: NSButton, _ text: String, symbol: String, chevron: Bool = false) {
        let s = NSMutableAttributedString()
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 11, weight: .regular)) {
            let att = NSTextAttachment(); att.image = img.tinted(TX.secondary)
            s.append(NSAttributedString(attachment: att)); s.append(NSAttributedString(string: " "))
        }
        s.append(NSAttributedString(string: text + (chevron ? " ⌄" : ""), attributes: [.font: UI.Font.ui(UI.Font.body), .foregroundColor: TX.secondary]))
        b.attributedTitle = s
        b.invalidateIntrinsicContentSize()
        b.needsDisplay = true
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
    @objc private func toggleInspector() { onToggleInspector?() }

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
            it.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            menu.addItem(it)
        }
        menu.autoenablesItems = false
        add("Stop Agent", "stop.fill", #selector(stop), enabled: rec.status.isActive)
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

    /// Below this width (a narrow window or detached panel) the header keeps Changes, ⋯ and the details toggle; Finish
    /// moves into the ⋯ menu. It must stay above the full header's own minimum width (about 540 in the app's
    /// monospaced face), or the view could never get narrow enough to switch.
    static let compactHeaderWidth: CGFloat = 600
    private(set) var compactHeader = false
    /// From this width the Switch to Worktree button has its title; below it, its icon alone. The default
    /// window with the details open leaves the conversation 760, which must show the title.
    static let worktreeTitleWidth: CGFloat = 740
    private(set) var worktreeTitleShown = false
    private weak var pillMin: NSLayoutConstraint?

    public override func layout() {
        let compact = bounds.width > 0 && bounds.width < Self.compactHeaderWidth
        if compact != compactHeader {
            compactHeader = compact
            pillMin?.constant = compact ? 120 : 200
            syncRoastControls()
        }
        let titled = bounds.width >= Self.worktreeTitleWidth
        if titled != worktreeTitleShown {
            worktreeTitleShown = titled
            syncWorktreeButton()
        }
        super.layout()
    }
    private weak var headerControls: NSStackView?
    /// The header's visible controls and the title pill, in header coordinates.
    var headerFramesForTesting: [(String, NSRect)] {
        let views: [NSView] = [headerPill] + (headerControls?.arrangedSubviews.filter { !$0.isHidden } ?? [])
        return views.map { v in ((v as? NSButton)?.title ?? String(describing: type(of: v)), v.convert(v.bounds, to: headerBox)) }
    }
    var headerBoundsForTesting: NSRect { headerBox.bounds }
    var detailsButtonForTesting: NSButton { inspectorButton }
    @objc private func revealWorktree() { if let r = record { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: r.worktreePath)]) } }
    @objc private func copyBranch() {
        guard let r = record else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(r.branch, forType: .string)
    }
    /// The key equivalent (⌘↵ under a roast) reaches the window before the composer's `keyDown`, so repeat its IME guard here.
    @objc private func sendTapped() { guard !composer.hasMarkedText() else { return }; send() }
    @objc private func cancelTapped() { cancelTurn() }
    @objc private func showModeMenu() {
        let menu = NSMenu()
        for (i, n) in modeNames.enumerated() {
            let item = NSMenuItem(title: n, action: #selector(modePicked(_:)), keyEquivalent: "")
            item.target = self; item.tag = i; item.state = i == modeIndex ? .on : .off
            if let id = sessionID, modeIDs.indices.contains(i), !manager.isModeAllowed(id, modeID: modeIDs[i], name: n) {
                item.action = nil
                item.isEnabled = false
                item.toolTip = "Not available in a read-only session"
            }
            menu.addItem(item)
        }
        menu.autoenablesItems = false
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

/// The rounded capsule behind the session title in the conversation header.
@MainActor final class SessionPill: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { fatalError() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        let t = ChromeTheme.current(for: self)
        layer?.cornerRadius = 19
        layer?.cornerCurve = .continuous
        if IconCatalog.isRoast(for: self) {  // Roast: no capsule, the header sits straight on the surface
            layer?.backgroundColor = NSColor.clear.cgColor
            layer?.borderWidth = 0
            return
        }
        layer?.backgroundColor = (t.isDark ? t.hover.withAlphaComponent(0.55) : t.hover.withAlphaComponent(0.7)).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = t.selected.withAlphaComponent(0.6).cgColor
    }
}
