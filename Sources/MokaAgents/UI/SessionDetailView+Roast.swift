import AppKit
import CoreImage
import MokaCore

/// The Roast look of the session detail view: a 32-pt badge and heading title in the header, Roast buttons, the
/// composer on its own colour and the rainbow glow under it. Every other theme keeps today's views, which stay in
/// place and are only hidden while a Roast is in effect.
extension SessionDetailView {
    // MARK: Glow

    /// The six arc colours of the painted backdrop, blurred 10 and drawn at 35 % under the composer.
    static let glowHex = RoastBackdrop.bands
    static let glowOpacity: CGFloat = 0.35
    static let glowBlur: CGFloat = 10
    static let glowInset: CGFloat = 0.18
    static let glowThickness: CGFloat = 24

    /// The glow's band for a composer frame `rect`: inset 18 % of the width on each side, `glowThickness` high and
    /// centred on the composer's bottom edge.
    static func glowRect(in rect: NSRect) -> NSRect {
        let inset = rect.width * glowInset
        return NSRect(x: rect.minX + inset, y: rect.minY - glowThickness / 2, width: rect.width - 2 * inset, height: glowThickness)
    }

    // MARK: Theme

    /// The theme or appearance changed: restyle, and re-derive what depends on it (the sub-line differs per look).
    func themeChanged() {
        applyRoast()
        if record != nil { refresh() }
        syncRoastControls()
    }

    /// Switches header, composer and glow between the Roast look and today's. Safe to call often.
    func applyRoast() {
        let style = TranscriptStyle.resolve(for: self)
        let roast = style.roast != nil
        isRoastLayout = roast
        if appliedRoastKey != style.renderKey {
            appliedRoastKey = style.renderKey
            let c = style.chrome
            titleLabel.font = roast ? UI.Font.heading(19) : UI.Font.ui(UI.Font.base, .semibold)
            titleLabel.textColor = roast ? c.text : .labelColor
            subtitleLabel.font = roast ? UI.Font.monoUI(11) : UI.Font.ui(UI.Font.caption)
            headerBadge.isHidden = roast
            roastBadge?.isHidden = !roast
            pillHeight.constant = roast ? 46 : 38
            headerPill.needsDisplay = true
            composer.font = roast ? UI.Font.ui(14) : UI.Font.base()
            composerFrame.refresh()
            chipsBottom.constant = roast ? -22 : -10
            glow.isHidden = !roast
            glow.needsDisplay = true
        }
        if roast, let spec = roastBadgeSpec {
            if roastBadge == nil || roastBadge?.provider != spec.provider || roastBadge?.symbol != spec.symbol {
                roastBadge?.removeFromSuperview()
                let badge = SessionBadgeView(provider: spec.provider, status: spec.status, diameter: 32, symbol: spec.symbol)
                pillContent.insertArrangedSubview(badge, at: 0)
                roastBadge = badge
            }
            roastBadge?.status = spec.status
            roastBadge?.isHidden = false
        }
    }

    /// Shows the Roast buttons in place of today's and mirrors title, tooltip and enabled state onto them.
    func syncRoastControls() {
        let roast = isRoastLayout
        // A chat-only session (the SQL assistant) has no worktree: nothing to review, finish or manage.
        let chatOnly = record?.conversationOnly == true
        let session = externalSession == nil && !chatOnly
        if chatOnly { divider.isHidden = true; moreButton.isHidden = true }
        // Finish belongs to whoever owns the worktree: a workflow step session's run has its own Finish.
        let finishes = session && !compactHeader && (record.map { Self.allowsFinishAndDelete($0, canFinish, workflowSessionOwned) } ?? true)
        reviewButton.isHidden = roast || !session
        finishButton.isHidden = roast || !finishes
        roastChangesButton.isHidden = !roast || !session
        roastFinishButton.isHidden = !roast || !finishes
        sendButton.isHidden = roast
        roastSendButton.isHidden = !roast
        roastChangesButton.title = reviewButton.title
        roastChangesButton.toolTip = reviewButton.toolTip
        roastChangesButton.isEnabled = reviewButton.isEnabled
        roastFinishButton.toolTip = finishButton.toolTip
        roastFinishButton.isEnabled = finishButton.isEnabled
        roastSendButton.isEnabled = sendButton.isEnabled
        let queueing = record?.status.isActive == true
        roastSendButton.title = queueing ? "Queue" : "Send"
        roastSendButton.toolTip = queueing ? "Queue message (⌘↵ or Enter)" : "Send (⌘↵ or Enter)"
        // ⌘↵ sends only while the Roast button is the one in use, so a hidden button never claims the key.
        roastSendButton.keyEquivalent = roast ? "\r" : ""
        roastSendButton.keyEquivalentModifierMask = roast ? .command : []
        roastFinishButton.keyEquivalent = ""
        syncWorktreeButton()
    }

    func worktreeSwitch(_ rec: AgentSessionRecord) -> WorktreeSwitch {
        WorktreeSwitch(path: rec.worktreePath, branch: rec.branch, current: currentWorktree, removed: rec.worktreeRemoved)
    }

    /// The header's Switch to Worktree button: what it says, and which of its three forms shows.
    func syncWorktreeButton() {
        let buttons: [NSButton] = [worktreeButton, worktreeTextButton, roastWorktreeButton]
        guard let rec = record, externalSession == nil, rec.conversationOnly != true, onOpenWorktree != nil else {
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
        for b in [worktreeTextButton, roastWorktreeButton] as [NSButton] where b.title != title {
            b.title = title
            b.invalidateIntrinsicContentSize()
        }
        worktreeButton.setAccessibilityLabel(s.title)   // the titled ones read their title
        worktreeButton.image = NSImage(systemSymbolName: s.symbol, accessibilityDescription: s.title)?
            .withSymbolConfiguration(.init(pointSize: UI.Icon.small, weight: .regular))
        worktreeButton.isHidden = worktreeTitleShown
        worktreeTextButton.isHidden = !worktreeTitleShown || isRoastLayout
        roastWorktreeButton.isHidden = !worktreeTitleShown || !isRoastLayout
    }

    /// The form of the Switch to Worktree button that shows, if any (tests).
    var shownWorktreeButton: NSButton? {
        ([worktreeButton, worktreeTextButton, roastWorktreeButton] as [NSButton]).first { !$0.isHidden }
    }
    /// What it says: its title, or the icon's label (tests).
    var shownWorktreeText: String? {
        shownWorktreeButton.map { $0 === worktreeButton ? $0.accessibilityLabel() ?? "" : $0.title.replacingOccurrences(of: "✓ ", with: "") }
    }

    // MARK: Test hooks

    var headerTitleFont: NSFont { titleLabel.font ?? UI.Font.ui(13) }
    var headerSubtitleFont: NSFont { subtitleLabel.font ?? UI.Font.ui(11) }
    var roastBadgeDiameter: CGFloat { roastBadge?.diameter ?? 32 }
    var roastBadgeShown: Bool { roastBadge.map { !$0.isHidden } ?? false }
    var glowHidden: Bool { glow.isHidden }
    var glowIgnoresClicks: Bool { glow.hitTest(NSPoint(x: glow.frame.midX, y: glow.frame.midY)) == nil }
    var roastButtonsShown: Bool { !roastSendButton.isHidden && !roastChangesButton.isHidden && !roastFinishButton.isHidden }
    var sendKeyBinding: (key: String, modifiers: NSEvent.ModifierFlags) { (roastSendButton.keyEquivalent, roastSendButton.keyEquivalentModifierMask) }
    var finishKeyBinding: (key: String, modifiers: NSEvent.ModifierFlags) { (roastFinishButton.keyEquivalent, roastFinishButton.keyEquivalentModifierMask) }
    var sendShortcutLabel: String? { if case .primary(let s) = roastSendButton.kind { return s }; return nil }
    var finishShortcutLabel: String? { if case .primary(let s) = roastFinishButton.kind { return s }; return nil }
    var changesTitle: String { roastChangesButton.title }
    var composerRadius: CGFloat { composerFrame.layer?.cornerRadius ?? 0 }
    var composerFillColour: NSColor? { composerFrame.layer?.backgroundColor.flatMap { NSColor(cgColor: $0) } }
}

/// The rainbow glow behind the composer. It takes no clicks and draws only under a Roast theme (the detail view hides
/// it otherwise).
@MainActor final class ComposerGlowView: NSView {
    /// The composer box the glow sits behind.
    weak var anchor: NSView?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var isOpaque: Bool { false }
    override func layout() { super.layout(); needsDisplay = true }

    /// The blurred band, cached by size, scale and arc colours so typing (composer height changes) does not rebuild it.
    private var cached: (key: String, image: CGImage, size: NSSize, pad: CGFloat)?
    private static let ciContextShared = CIContext()

    private func blurredBand(width: CGFloat, height: CGFloat, scale: CGFloat) -> (image: CGImage, size: NSSize, pad: CGFloat)? {
        let key = "\(width)x\(height)@\(scale)|\(SessionDetailView.glowHex.joined())"
        if let c = cached, c.key == key { return (c.image, c.size, c.pad) }
        let colours = SessionDetailView.glowHex.compactMap(ThemeColor.parse)
        guard let gradient = NSGradient(colors: colours) else { return nil }
        let pad = SessionDetailView.glowBlur * 3
        let size = NSSize(width: width + 2 * pad, height: height + 2 * pad)
        let pixels = NSSize(width: size.width * scale, height: size.height * scale)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(pixels.width), pixelsHigh: Int(pixels.height), bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let gctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = gctx
        gctx.cgContext.scaleBy(x: scale, y: scale)
        gradient.draw(in: NSRect(x: pad, y: pad, width: width, height: height), angle: 0)
        NSGraphicsContext.restoreGraphicsState()
        guard let source = rep.cgImage else { return nil }
        let image = CIImage(cgImage: source).applyingGaussianBlur(sigma: Double(SessionDetailView.glowBlur * scale))
            .cropped(to: CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height))
        guard let out = Self.ciContextShared.createCGImage(image, from: image.extent) else { return nil }
        cached = (key, out, size, pad)
        return (out, size, pad)
    }
    var glowCacheKeyForTesting: String? { cached?.key }

    override func draw(_ dirtyRect: NSRect) {
        guard let anchor, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let band = SessionDetailView.glowRect(in: convert(anchor.bounds, from: anchor))
        guard band.width > 1, let b = blurredBand(width: band.width, height: band.height, scale: window?.backingScaleFactor ?? 2) else { return }
        ctx.saveGState()
        ctx.setAlpha(SessionDetailView.glowOpacity)
        ctx.draw(b.image, in: CGRect(x: band.minX - b.pad, y: band.minY - b.pad, width: b.size.width, height: b.size.height))
        ctx.restoreGState()
    }
}
