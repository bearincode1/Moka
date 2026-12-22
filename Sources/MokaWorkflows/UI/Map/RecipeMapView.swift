import AppKit
import MokaCodeReview
import MokaCore

/// The recipe map: a read-only picture of a recipe, drawn from the model. Steps are small boxes (title over role) in a
/// left-to-right row joined by short lines; a loop is a dashed group with its name and limit in the corner; the
/// branches of a parallel are stacked between a fork and a join line; an approval gate is a dashed pill. In a run each
/// box is tinted by the state of its execution. The row wraps to the view's width and the picture scrolls up and down.
///
/// The view owns no selection: a click or an arrow key reports the block (`onSelect`), and its owner says which one
/// is selected (`selectedNodeID`), so the map and the outline always agree.
@MainActor final class RecipeMapView: NSView {
    /// A click or a key chose a block.
    var onSelect: ((String) -> Void)?
    /// Return on the map.
    var onReturn: (() -> Void)?
    /// False: a picture only. No clicks, not a stop in the tab order.
    var isInteractive = true { didSet { rebuildAccessibility() } }
    /// The block shown as selected. Setting it scrolls to it and never calls `onSelect`.
    var selectedNodeID: String? {
        didSet {
            guard selectedNodeID != oldValue else { return }
            canvas.needsDisplay = true
            rebuildAccessibility()
            if let id = selectedNodeID, let block = layoutResult.block(id) {
                canvas.scrollToVisible(block.frame.offsetBy(dx: inset, dy: inset).insetBy(dx: -8, dy: -8))
            }
        }
    }
    /// The view asks for the picture's height, up to this.
    var maxHeight: CGFloat? { didSet { invalidateIntrinsicContentSize() } }
    /// The picture's height changed (another recipe, another width).
    var onHeightChange: (() -> Void)?

    /// The room around the picture. A host that lines the map up with its own content (the launch sheet) sets less.
    var inset: CGFloat = 16 { didSet { relayout(force: true) } }
    static let boxHeight: CGFloat = 42

    private let scroll = NSScrollView()
    private let canvas = MapCanvas()
    private var recipe = WorkflowRecipe(version: 1, name: "", description: nil, inputs: [:], steps: [])
    private var nodes: [String: WorkflowNode] = [:]
    private var content: [String: RecipeMapNode] = [:]
    private var layoutResult = RecipeMapLayout.empty
    private var laidOutWidth: CGFloat = -1
    private var elements: [NSAccessibilityElement] = []
    private var pulse: Timer?

    override init(frame: NSRect) {
        super.init(frame: frame.isEmpty ? NSRect(x: 0, y: 0, width: 600, height: 200) : frame)
        canvas.owner = self
        scroll.contentView = FlippedClip()
        scroll.documentView = canvas
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.frame = bounds
        scroll.autoresizingMask = [.width, .height]
        addSubview(scroll)
        // The blocks' places for assistive clients are in this view's space: they move as the picture scrolls.
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification,
                                               object: scroll.contentView)
        // Reduce Motion switched on or off: the ring stops or starts at once, not at the run's next change.
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(motionSettingChanged),
                                                          name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        // The height the picture wants is a hint for its host (a divider, a height constraint): it never pushes or
        // pulls the layout around it.
        setContentHuggingPriority(.init(1), for: .vertical)
        setContentCompressionResistancePriority(.init(1), for: .vertical)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Recipe map")
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Shows `recipe`; with `run`, the state of each node's execution for the passes the outline shows.
    func update(recipe: WorkflowRecipe, run: WorkflowRun? = nil, selectedPass: [String: Int] = [:],
                issues: [String: [ValidationIssue]] = [:]) {
        self.recipe = recipe
        nodes = Dictionary(recipe.allNodes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        content = RecipeMapContent.make(recipe, run: run, selectedPass: selectedPass, issues: issues)
        if let id = selectedNodeID, nodes[id] == nil { selectedNodeID = nil }
        relayout(force: true)
        refreshPulse()
    }

    // MARK: Test hooks

    var layoutForTesting: RecipeMapLayout { layoutResult }
    /// Every block's node id, in reading order.
    var nodeIDs: [String] { layoutResult.blocks.map(\.id) }
    /// A click on the block, as the user's.
    func click(_ id: String) { if isInteractive, layoutResult.block(id) != nil { onSelect?(id) } }
    func sendKey(_ event: NSEvent) { keyDown(with: event) }
    /// The middle of a block, in window coordinates: where a real click on it lands.
    func windowPoint(of id: String) -> NSPoint? {
        guard let block = layoutResult.block(id) else { return nil }
        return canvas.convert(NSPoint(x: block.frame.midX + inset, y: block.frame.midY + inset), to: nil)
    }
    var emptyText: String { recipe.steps.isEmpty ? "No steps yet." : "" }
    func content(of id: String) -> RecipeMapNode? { content[id] }
    /// Scrolls the picture down by `dy`, as the wheel does.
    func scrollForTesting(by dy: CGFloat) {
        scroll.contentView.scroll(to: NSPoint(x: 0, y: scroll.contentView.bounds.minY + dy))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    /// A box fits its text, between 96 and 160 pt wide.
    static func boxSize(title: String, detail: String, gate: Bool = false) -> CGSize {
        let t = (title as NSString).size(withAttributes: [.font: titleFont]).width
        let d = (detail as NSString).size(withAttributes: [.font: detailFont]).width
        return CGSize(width: min(160, max(96, ceil(max(t, d)) + (gate ? 32 : 24))), height: boxHeight)
    }

    private static var titleFont: NSFont { WF.text(12.5, .medium) }
    private static var detailFont: NSFont { WF.text(11) }

    // MARK: Layout

    override var intrinsicContentSize: NSSize {
        let height = canvas.frame.height
        return NSSize(width: NSView.noIntrinsicMetric, height: maxHeight.map { min($0, height) } ?? height)
    }

    override func layout() {
        super.layout()
        relayout(force: false)
    }

    private func relayout(force: Bool) {
        let width = max(scroll.contentSize.width, bounds.width > 0 ? 0 : 600)
        guard force || abs(width - laidOutWidth) > 0.5 else { return }
        laidOutWidth = width
        let header: (WorkflowNode) -> CGFloat = { [content] node in
            let c = content[node.id]
            let title = ((c?.title ?? node.displayTitle) as NSString).size(withAttributes: [.font: WF.mono(11, .medium)]).width
            let detail = ((c?.detail ?? "") as NSString).size(withAttributes: [.font: WF.text(11)]).width
            return ceil(title + detail) + 12
        }
        layoutResult = RecipeMapLayout.make(recipe.steps, width: max(width - 2 * inset, 1), header: header) { [content] node in
            let c = content[node.id]
            var gate = false
            if case .approval = node { gate = true }
            return Self.boxSize(title: c?.title ?? node.displayTitle, detail: c?.detail ?? "", gate: gate)
        }
        let height = recipe.steps.isEmpty ? 56 : layoutResult.size.height + 2 * inset
        let size = NSSize(width: max(width, layoutResult.size.width + 2 * inset), height: ceil(height))
        if canvas.frame.size != size {
            canvas.setFrameSize(size)
            invalidateIntrinsicContentSize()
            onHeightChange?()
        }
        canvas.needsDisplay = true
        canvas.removeAllToolTips()
        for block in layoutResult.blocks where block.kind == .leaf || block.kind == .gate {
            canvas.addToolTip(block.frame.offsetBy(dx: inset, dy: inset), owner: self, userData: nil)
        }
        rebuildAccessibility()
    }

    // MARK: Mouse and keys

    override var acceptsFirstResponder: Bool { isInteractive }
    override func becomeFirstResponder() -> Bool { canvas.needsDisplay = true; return super.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool { canvas.needsDisplay = true; return super.resignFirstResponder() }

    fileprivate func clicked(at point: NSPoint) {
        guard isInteractive else { return }
        window?.makeFirstResponder(self)
        let p = CGPoint(x: point.x - inset, y: point.y - inset)
        if let block = layoutResult.block(at: p) { onSelect?(block.id) }
    }

    override func keyDown(with event: NSEvent) {
        guard isInteractive else { super.keyDown(with: event); return }
        let ids = nodeIDs
        let current = selectedNodeID.flatMap { ids.firstIndex(of: $0) }
        func go(_ index: Int) { if ids.indices.contains(index) { onSelect?(ids[index]) } }
        switch event.keyCode {
        case 123, 126: go(current.map { $0 - 1 } ?? 0)              // ← ↑
        case 124, 125: go(current.map { $0 + 1 } ?? 0)              // → ↓
        case 115: go(0)                                             // Home
        case 119: go(ids.count - 1)                                 // End
        case 36, 76: if let onReturn { onReturn() } else { super.keyDown(with: event) }
        default: super.keyDown(with: event)
        }
    }

    // MARK: Accessibility and tooltips

    override func accessibilityChildren() -> [Any]? { elements }

    /// The block under a point on the screen: without this, assistive clients only ever find the map as a whole.
    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        guard let window else { return self }
        let p = canvas.convert(window.convertPoint(fromScreen: point), from: nil)
        guard let block = layoutResult.block(at: CGPoint(x: p.x - inset, y: p.y - inset)),
              let i = layoutResult.blocks.firstIndex(where: { $0.id == block.id }), elements.indices.contains(i) else { return self }
        return elements[i]
    }

    @objc private func scrolled() { rebuildAccessibility() }

    private func rebuildAccessibility() {
        elements = layoutResult.blocks.map { block in
            let e = MapElement()
            e.setAccessibilityParent(self)
            e.setAccessibilityRole(isInteractive ? .button : .staticText)
            e.setAccessibilityLabel(content[block.id]?.accessibilityLabel ?? block.id)
            let inCanvas = block.frame.offsetBy(dx: inset, dy: inset)
            e.setAccessibilityFrameInParentSpace(convert(inCanvas, from: canvas))
            e.setAccessibilitySelected(block.id == selectedNodeID)
            let id = block.id
            e.press = { [weak self] in self?.click(id) }
            return e
        }
    }

    // MARK: Motion

    /// The ring of a running box breathes, unless Reduce Motion is on or the map is not on screen.
    private func refreshPulse() {
        let wanted = window != nil && !isHiddenOrHasHiddenAncestor && content.values.contains { $0.tone == .running }
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if wanted, pulse == nil {
            pulse = Timer.scheduledTimer(withTimeInterval: 1.0 / 12, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.pulseRunningBoxes() }
            }
        } else if !wanted {
            pulse?.invalidate()
            pulse = nil
        }
    }

    @objc private func motionSettingChanged() {
        refreshPulse()
        canvas.needsDisplay = true
    }

    /// Only the running boxes and the halo round them are drawn again.
    private func pulseRunningBoxes() {
        for block in layoutResult.blocks where content[block.id]?.tone == .running {
            canvas.setNeedsDisplay(block.frame.offsetBy(dx: inset, dy: inset).insetBy(dx: -10, dy: -10))
        }
    }

    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); refreshPulse() }
    override func viewDidHide() { super.viewDidHide(); refreshPulse() }
    override func viewDidUnhide() { super.viewDidUnhide(); refreshPulse() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); canvas.needsDisplay = true }

    /// 0…1, slowly up and down; fixed when nothing animates.
    private var breath: CGFloat {
        guard pulse != nil else { return 0.6 }
        return CGFloat(0.5 + 0.5 * sin(CACurrentMediaTime() * 2 * .pi / 1.6))
    }

    // MARK: Drawing

    fileprivate func drawPicture() {
        let t = ChromeTheme.current(for: self)
        let rail = WF.resolve(WF.rail, for: self).withAlphaComponent(min(1, WF.resolve(WF.rail, for: self).alphaComponent * 1.9))
        let o = inset
        guard !recipe.steps.isEmpty else {
            ("No steps yet." as NSString).draw(at: NSPoint(x: o, y: 18),
                                               withAttributes: [.font: WF.text(13), .foregroundColor: t.secondaryText])
            return
        }
        // Connectors and the fork and join lines.
        rail.setStroke()
        let lines = NSBezierPath()
        lines.lineWidth = 1.5
        lines.lineCapStyle = .round
        for line in layoutResult.lines {
            lines.move(to: NSPoint(x: line.from.x + o, y: line.from.y + o))
            lines.line(to: NSPoint(x: line.to.x + o, y: line.to.y + o))
        }
        lines.stroke()

        for block in layoutResult.blocks {
            let frame = block.frame.offsetBy(dx: o, dy: o)
            let c = content[block.id] ?? RecipeMapNode()
            let selected = block.id == selectedNodeID
            switch block.kind {
            case .loop: drawGroup(frame, c, selected: selected, theme: t)
            case .parallel, .sequence:
                if selected { drawSelection(NSBezierPath(roundedRect: frame.insetBy(dx: -3, dy: -3), xRadius: 8, yRadius: 8), theme: t) }
            case .leaf, .gate: drawBox(frame, c, gate: block.kind == .gate, selected: selected, theme: t)
            }
        }
    }

    private func drawGroup(_ frame: NSRect, _ c: RecipeMapNode, selected: Bool, theme t: ChromeTheme) {
        let path = NSBezierPath(roundedRect: frame.insetBy(dx: 0.5, dy: 0.5), xRadius: WF.cardRadius - 2, yRadius: WF.cardRadius - 2)
        if selected {
            drawSelection(path, theme: t)
        } else {
            path.lineWidth = 1
            path.setLineDash([4, 3], count: 2, phase: 0)
            t.text.withAlphaComponent(0.28).setStroke()
            path.stroke()
        }
        let title = NSAttributedString(string: c.title, attributes: [.font: WF.mono(11, .medium), .foregroundColor: t.secondaryText])
        let detailColor = c.tone == .plain || c.tone == .done ? WF.resolve(RV.yellow, for: self)
            : WF.resolve(RecipeMapContent.color(c.tone), for: self)
        let detail = NSAttributedString(string: c.detail, attributes: [.font: WF.text(11), .foregroundColor: detailColor])
        let text = NSMutableAttributedString(attributedString: title)
        if !c.detail.isEmpty {
            text.append(NSAttributedString(string: "  "))
            text.append(detail)
        }
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        text.addAttribute(.paragraphStyle, value: p, range: NSRange(location: 0, length: text.length))
        text.draw(in: NSRect(x: frame.minX + 11, y: frame.minY + 5, width: frame.width - 20, height: 16))
    }

    private func drawBox(_ frame: NSRect, _ c: RecipeMapNode, gate: Bool, selected: Bool, theme t: ChromeTheme) {
        let radius = gate ? frame.height / 2 : WF.controlRadius
        let box = frame.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: box, xRadius: radius, yRadius: radius)
        let tint = WF.resolve(RecipeMapContent.color(c.tone), for: self)
        let base = WF.resolve(WF.fill, for: self)
        let dim: CGFloat = c.tone == .dimmed ? 0.55 : 1

        if c.tone == .running || c.tone == .needsYou {
            let ring = NSBezierPath(roundedRect: box.insetBy(dx: -2.5, dy: -2.5), xRadius: radius + 2.5, yRadius: radius + 2.5)
            ring.lineWidth = 3
            tint.withAlphaComponent(c.tone == .running ? 0.10 + 0.14 * breath : 0.2).setStroke()
            ring.stroke()
        }
        t.panel.setFill()
        path.fill()
        base.withAlphaComponent(base.alphaComponent * dim).setFill()
        path.fill()
        if [.done, .bad, .needsYou].contains(c.tone) {
            tint.withAlphaComponent(0.14).setFill()
            path.fill()
        }
        switch c.tone {
        case .plain, .dimmed: t.text.withAlphaComponent(gate ? 0.34 : 0.16).setStroke()
        case .done: tint.withAlphaComponent(0.6).setStroke()
        case .running, .bad, .needsYou: tint.setStroke()
        }
        path.lineWidth = 1
        if gate { path.setLineDash([4, 3], count: 2, phase: 0) }
        path.stroke()
        if selected { drawSelection(NSBezierPath(roundedRect: box, xRadius: radius, yRadius: radius), theme: t) }

        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        if gate { p.alignment = .center }
        let inner = frame.insetBy(dx: gate ? 14 : 11, dy: 0)
        (c.title as NSString).draw(in: NSRect(x: inner.minX, y: frame.minY + 5, width: inner.width, height: 17),
                                   withAttributes: [.font: Self.titleFont, .foregroundColor: t.text.withAlphaComponent(dim),
                                                    .paragraphStyle: p])
        let detailColor = [.running, .bad, .needsYou].contains(c.tone) ? tint : t.secondaryText.withAlphaComponent(dim)
        (c.detail as NSString).draw(in: NSRect(x: inner.minX, y: frame.minY + 22, width: inner.width, height: 15),
                                    withAttributes: [.font: Self.detailFont, .foregroundColor: detailColor, .paragraphStyle: p])
        if let issue = c.issue {
            WF.resolve(issue == .error ? RV.red : RV.orange, for: self).setFill()
            NSBezierPath(ovalIn: NSRect(x: frame.maxX - 11, y: frame.minY + 5, width: 6, height: 6)).fill()
        }
    }

    /// The selected block: a solid border in the text colour, and the accent ring around it while the map has the keys.
    private func drawSelection(_ path: NSBezierPath, theme t: ChromeTheme) {
        if window?.firstResponder === self, let ring = path.copy() as? NSBezierPath {
            ring.lineWidth = 5
            ring.setLineDash([], count: 0, phase: 0)
            t.accent.withAlphaComponent(0.35).setStroke()
            ring.stroke()
        }
        path.lineWidth = 1.5
        path.setLineDash([], count: 0, phase: 0)
        t.text.setStroke()
        path.stroke()
    }
}

extension RecipeMapView: NSViewToolTipOwner {
    nonisolated func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        MainActor.assumeIsolated {
            let p = CGPoint(x: point.x - inset, y: point.y - inset)
            guard let block = layoutResult.block(at: p) else { return "" }
            return content[block.id]?.tooltip ?? ""
        }
    }
}

/// The picture: flipped, as tall as the layout, inside the map's scroll view.
@MainActor private final class MapCanvas: NSView {
    weak var owner: RecipeMapView?
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) { owner?.drawPicture() }
    /// A click selects even when the window is not the active one, as a click on an outline row does.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { owner?.isInteractive == true }
    override func mouseDown(with event: NSEvent) {
        guard let owner, owner.isInteractive else { super.mouseDown(with: event); return }
        owner.clicked(at: convert(event.locationInWindow, from: nil))
    }
    /// The window asks the deepest view under the point: that is this one, and the blocks are the map's.
    override func accessibilityHitTest(_ point: NSPoint) -> Any? { owner?.accessibilityHitTest(point) }
    override func resetCursorRects() {
        if owner?.isInteractive == true { addCursorRect(bounds, cursor: .arrow) }
    }
}

/// A block, for VoiceOver: pressing it selects it.
private final class MapElement: NSAccessibilityElement {
    var press: (() -> Void)?
    override func accessibilityPerformPress() -> Bool {
        guard let press else { return false }
        press()
        return true
    }
}

/// A picture shorter than the pane sits at its top, not its bottom.
private final class FlippedClip: NSClipView {
    override var isFlipped: Bool { true }
}
