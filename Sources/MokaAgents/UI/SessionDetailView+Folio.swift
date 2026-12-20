import AppKit
import MokaCore

/// The Folio look of the session detail view: fonts that follow the theme's type, and which header controls show
/// for the session, the width and the host.
extension SessionDetailView {
    /// The theme or appearance changed: restyle, and re-derive what depends on it.
    func themeChanged() {
        applyLook()
        if record != nil { refresh() }
        syncHeaderButtons()
    }

    /// Fonts and colours of the header and composer (the type tokens can change with the theme).
    func applyLook() {
        let c = ChromeTheme.current(for: self)
        brewsLabel.font = UI.Font.heading(15)
        brewsLabel.textColor = c.text
        titleLabel.font = UI.Font.ui(13, .medium)
        titleLabel.textColor = c.secondaryText
        subtitleLabel.font = UI.Font.monoUI(12)
        subtitleLabel.textColor = c.mutedText
        composer.font = UI.Font.ui(14)
        composer.textColor = c.text
        composerFrame.refresh()
        agentChip.needsDisplay = true
    }

    /// Which header controls show: Changes and Finish for a session the user owns (Finish moves to ⋯ in a compact
    /// header, Changes in a narrow one), the details toggle in the centre, ⇄ and + when the host offers them.
    func syncHeaderButtons() {
        let rec = record
        let external = externalSession != nil
        // A chat-only session (the SQL assistant) has no worktree: nothing to review, finish or manage.
        let chatOnly = rec?.conversationOnly == true
        let session = rec != nil && !external && !chatOnly
        let finishes = session && !compactHeader && (rec.map { Self.allowsFinishAndDelete($0, canFinish, workflowSessionOwned) } ?? false)
        reviewButton.isHidden = !session || narrowHeader
        finishButton.isHidden = !finishes
        moreButton.isHidden = external || chatOnly || rec == nil
        detailsButtonForTesting.isHidden = onToggleInspector == nil || external || besideShown || rec == nil
        besideButtonForTesting.isHidden = onToggleBeside == nil || external || rec == nil
        newButtonForTesting.isHidden = onNewSession == nil || !besideShown
        subtitleLabel.isHidden = compactHeader
        // Beside the editor the column is "My brews" and its controls, as in the reference; the title is in the prompt.
        titleLabel.isHidden = narrowHeader
        syncWorktreeButton()
    }

    func worktreeSwitch(_ rec: AgentSessionRecord) -> WorktreeSwitch {
        WorktreeSwitch(path: rec.worktreePath, branch: rec.branch, current: currentWorktree, removed: rec.worktreeRemoved)
    }

    /// The header's Switch to Worktree button: what it says, and which of its two forms shows.
    func syncWorktreeButton() {
        let buttons: [NSButton] = [worktreeButton, worktreeTextButton]
        guard let rec = record, externalSession == nil, rec.conversationOnly != true, onOpenWorktree != nil, !narrowHeader else {
            for b in buttons { b.isHidden = true }
            return
        }
        let s = worktreeSwitch(rec)
        let title = (s.state == .current ? "✓ " : "") + s.title
        for b in buttons {
            b.isEnabled = s.isEnabled
            b.toolTip = s.toolTip
            b.needsDisplay = true
        }
        if worktreeTextButton.title != title { worktreeTextButton.title = title }
        worktreeButton.setAccessibilityLabel(s.title)   // the titled one reads its title
        worktreeButton.image = FolioAgent.icon(s.symbol, size: 16)
        worktreeButton.isHidden = worktreeTitleShown
        worktreeTextButton.isHidden = !worktreeTitleShown
    }

    /// The form of the Switch to Worktree button that shows, if any (tests).
    var shownWorktreeButton: NSButton? {
        ([worktreeButton, worktreeTextButton] as [NSButton]).first { !$0.isHidden }
    }
    /// What it says: its title, or the icon's label (tests).
    var shownWorktreeText: String? {
        shownWorktreeButton.map { $0 === worktreeButton ? $0.accessibilityLabel() ?? "" : $0.title.replacingOccurrences(of: "✓ ", with: "") }
    }

    // MARK: Test hooks

    var headerTitleFont: NSFont { brewsLabel.font ?? UI.Font.ui(13) }
    var headerSubtitleFont: NSFont { subtitleLabel.font ?? UI.Font.ui(11) }
    var sendKeyBinding: (key: String, modifiers: NSEvent.ModifierFlags) { (sendButton.keyEquivalent, sendButton.keyEquivalentModifierMask) }
    var finishKeyBinding: (key: String, modifiers: NSEvent.ModifierFlags) { (finishButton.keyEquivalent, finishButton.keyEquivalentModifierMask) }
    var changesTitle: String { reviewButton.title }
    var composerRadius: CGFloat { composerFrame.layer?.cornerRadius ?? 0 }
    var composerFillColour: NSColor? { composerFrame.layer?.backgroundColor.flatMap { NSColor(cgColor: $0) } }
    var agentChipTitle: String { agentChip.title }
}

/// "Codex ⌄" in the composer: the agent's name (and model), a down chevron when it has a menu, a hover wash.
@MainActor final class AgentChipButton: NSButton {
    var hasMenu = false { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    private var hovering = false { didSet { needsDisplay = true } }
    init() {
        super.init(frame: .zero)
        isBordered = false
        title = ""
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.init(250), for: .horizontal)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override var title: String { didSet { invalidateIntrinsicContentSize(); needsDisplay = true; setAccessibilityLabel("Agent: \(title)") } }
    override var isEnabled: Bool { didSet { needsDisplay = true } }
    private var font_: NSFont { UI.Font.ui(13, .medium) }
    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil((title as NSString).size(withAttributes: [.font: font_]).width) + (hasMenu ? 16 : 0) + 12, height: 26)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        if (hovering || isHighlighted) && isEnabled {
            t.hoverWash.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: FolioAgent.controlRadius, yRadius: FolioAgent.controlRadius).fill()
        }
        let attrs: [NSAttributedString.Key: Any] = [.font: font_, .foregroundColor: t.text]
        let size = (title as NSString).size(withAttributes: attrs)
        let avail = bounds.width - 12 - (hasMenu ? 16 : 0)
        let para = NSMutableParagraphStyle(); para.lineBreakMode = .byTruncatingTail
        (title as NSString).draw(in: NSRect(x: 6, y: (bounds.height - size.height) / 2, width: max(0, avail), height: size.height),
                                 withAttributes: attrs.merging([.paragraphStyle: para]) { $1 })
        if hasMenu, let c = FolioAgent.tintedIcon("down", size: 12, colour: t.secondaryText) {
            c.draw(in: NSRect(x: 6 + min(size.width, avail) + 4, y: (bounds.height - 12) / 2, width: 12, height: 12))
        }
    }
}
