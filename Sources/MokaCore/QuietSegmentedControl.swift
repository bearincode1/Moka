import AppKit

/// The Folio II segmented control: a `fill` track (radius 10) with the selected segment on raised `document` paper
/// plus a 1-px `hairline`. Wired like `FolioTabStrip` (`onSelect`, `select(_:notify:)`) and also sends its
/// target/action. A radio group for accessibility; Left/Right arrows move the selection when it has keyboard focus.
/// Built from `symbols`, the segments show an SF Symbol each; their labels become tooltips and accessibility names.
@MainActor public final class QuietSegmentedControl: NSControl, NSViewToolTipOwner {
    static let symbolSegmentWidth: CGFloat = 32
    public static let trackRadius: CGFloat = 10
    static let segmentRadius: CGFloat = 8
    static let inset: CGFloat = 3
    public static let height: CGFloat = 30

    public let titles: [String]
    /// SF Symbol names, one per segment, when the control shows icons instead of its titles.
    public let symbols: [String]?
    public private(set) var selectedSegment = 0
    public var onSelect: ((Int) -> Void)?
    // A cell-less NSControl keeps no target/action of its own.
    private weak var storedTarget: AnyObject?
    private var storedAction: Selector?
    public override var target: AnyObject? { get { storedTarget } set { storedTarget = newValue } }
    public override var action: Selector? { get { storedAction } set { storedAction = newValue } }
    public var segmentCount: Int { titles.count }
    private var hoverSegment: Int? { didSet { if hoverSegment != oldValue { needsDisplay = true } } }
    private var observer: NSObjectProtocol?

    public convenience init(titles: [String]) { self.init(titles: titles, symbols: nil) }

    /// Icon segments: each shows `symbol`; `label` is its tooltip and accessibility name.
    public convenience init(symbols: [(symbol: String, label: String)]) {
        self.init(titles: symbols.map(\.label), symbols: symbols.map(\.symbol))
    }

    private init(titles: [String], symbols: [String]?) {
        self.titles = titles
        self.symbols = symbols
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        focusRingType = .exterior
        // The intrinsic width is a preference, not a floor: narrow sidebars squeeze the segments (titles truncate).
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setAccessibilityElement(true)
        observer = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.needsDisplay = true }
        }
    }
    @available(*, unavailable) public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    // MARK: Selection

    /// Selects segment `i` (ignored when out of range). `notify` runs `onSelect` and the target/action.
    public func select(_ i: Int, notify: Bool = true) {
        guard titles.indices.contains(i) else { return }
        selectedSegment = i
        needsDisplay = true
        NSAccessibility.post(element: self, notification: .valueChanged)
        if notify {
            onSelect?(i)
            if let a = action { NSApplication.shared.sendAction(a, to: target, from: self) }
        }
    }

    /// Moves the selection by `delta`, clamped to the segments.
    public func moveSelection(by delta: Int) {
        let n = max(0, min(titles.count - 1, selectedSegment + delta))
        if n != selectedSegment { select(n) }
    }

    /// The segment under `p` (in this view's coordinates), nil outside the track.
    public func segment(at p: NSPoint) -> Int? {
        guard !titles.isEmpty, bounds.contains(p) else { return nil }
        var end: CGFloat = 0
        for (i, w) in segmentWidths.enumerated() {
            end += w
            if p.x < end { return i }
        }
        return titles.count - 1
    }

    /// Equal segments while every title fits in one. In less room, what is left after the titles is shared equally, so a
    /// long title is not cut while a short one has room to spare.
    private var segmentWidths: [CGFloat] {
        let n = CGFloat(titles.count)
        guard symbols == nil, bounds.width < intrinsicContentSize.width else { return titles.map { _ in bounds.width / n } }
        let texts = titles.map(titleWidth)
        let spare = bounds.width - texts.reduce(0, +)
        return spare >= 0 ? texts.map { $0 + spare / n } : texts.map { $0 / texts.reduce(0, +) * bounds.width }
    }

    func segmentRect(_ i: Int) -> NSRect {
        let widths = segmentWidths
        return NSRect(x: widths[..<i].reduce(0, +), y: 0, width: widths[i], height: bounds.height).insetBy(dx: Self.inset, dy: Self.inset)
    }

    // MARK: Size

    private var segmentFont: NSFont { UI.Font.ui(13, .medium) }
    private func titleWidth(_ title: String) -> CGFloat { (title as NSString).size(withAttributes: [.font: segmentFont]).width }
    public override var intrinsicContentSize: NSSize {
        if symbols != nil { return NSSize(width: Self.symbolSegmentWidth * CGFloat(titles.count) + Self.inset * 2, height: Self.height) }
        let widest = titles.map(titleWidth).max() ?? 0
        return NSSize(width: (ceil(widest) + 20) * CGFloat(titles.count) + Self.inset * 2, height: Self.height)
    }
    public override var isFlipped: Bool { true }

    // MARK: Events

    public override var acceptsFirstResponder: Bool { true }
    public override func mouseDown(with event: NSEvent) {
        if let i = segment(at: convert(event.locationInWindow, from: nil)) { select(i) }
    }
    public override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123: moveSelection(by: -1)
        case 124: moveSelection(by: 1)
        default: super.keyDown(with: event)
        }
    }
    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for a in trackingAreas where a.owner === self { removeTrackingArea(a) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil))
    }
    public override func layout() {
        super.layout()
        guard symbols != nil else { return }
        removeAllToolTips()
        addToolTip(bounds, owner: self, userData: nil)
    }
    /// The tooltip for the point `p`: the label of the icon segment under it.
    public func toolTip(at p: NSPoint) -> String? {
        guard symbols != nil, let i = segment(at: p) else { return nil }
        return titles[i]
    }
    public func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        toolTip(at: point) ?? ""
    }
    public override func mouseMoved(with event: NSEvent) { hoverSegment = segment(at: convert(event.locationInWindow, from: nil)) }
    public override func mouseExited(with event: NSEvent) { hoverSegment = nil }

    // MARK: Drawing

    public override func draw(_ dirtyRect: NSRect) {
        guard !titles.isEmpty else { return }
        let c = ChromeTheme.current(for: self)
        c.fill.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: Self.trackRadius, yRadius: Self.trackRadius).fill()
        for i in titles.indices {
            let r = segmentRect(i)
            let selected = i == selectedSegment
            if selected {
                let path = NSBezierPath(roundedRect: r, xRadius: Self.segmentRadius, yRadius: Self.segmentRadius)
                c.document.setFill(); path.fill()
                c.hairline.setStroke(); path.lineWidth = 1
                NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: Self.segmentRadius, yRadius: Self.segmentRadius).stroke()
            }
            let color = selected ? c.text : (hoverSegment == i ? c.text : c.secondaryText)
            if let symbols {
                let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium).applying(.init(paletteColors: [color]))
                if let image = NSImage(systemSymbolName: symbols[i], accessibilityDescription: titles[i])?.withSymbolConfiguration(config) {
                    let s = image.size
                    image.draw(in: NSRect(x: r.midX - s.width / 2, y: r.midY - s.height / 2, width: s.width, height: s.height),
                               from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                }
                continue
            }
            let attrs: [NSAttributedString.Key: Any] = [.font: segmentFont, .foregroundColor: color]
            let para = NSMutableParagraphStyle(); para.lineBreakMode = .byTruncatingTail; para.alignment = .center
            var drawAttrs = attrs; drawAttrs[.paragraphStyle] = para
            let h = (titles[i] as NSString).size(withAttributes: attrs).height
            let textRect = NSRect(x: r.minX + 2, y: r.midY - h / 2, width: max(0, r.width - 4), height: h)
            (titles[i] as NSString).draw(with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: drawAttrs)
        }
    }

    // MARK: Accessibility

    public override func accessibilityRole() -> NSAccessibility.Role? { .radioGroup }
    public override func accessibilityChildren() -> [Any]? {
        titles.indices.map { i in
            let e = SegmentElement(control: self, index: i)
            e.setAccessibilityRole(.radioButton)
            e.setAccessibilityLabel(titles[i])
            e.setAccessibilityValue(i == selectedSegment ? 1 : 0)
            e.setAccessibilityParent(self)
            e.setAccessibilityFrameInParentSpace(segmentRect(i))
            e.setAccessibilityEnabled(isEnabled)
            return e
        }
    }
    public override func accessibilityPerformPress() -> Bool {
        // Pressing the group itself confirms the current selection (notifying), as a segmented control does.
        select(selectedSegment)
        return true
    }

    // MARK: Focus ring

    public override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: Self.trackRadius, yRadius: Self.trackRadius).fill()
    }
    public override var focusRingMaskBounds: NSRect { bounds }
}

/// One radio button of the control, pressable through VoiceOver.
@MainActor final class SegmentElement: NSAccessibilityElement {
    private weak var control: QuietSegmentedControl?
    private let index: Int
    init(control: QuietSegmentedControl, index: Int) {
        self.control = control; self.index = index
        super.init()
    }
    override func accessibilityPerformPress() -> Bool {
        guard let control else { return false }
        control.select(index)
        return true
    }
}
