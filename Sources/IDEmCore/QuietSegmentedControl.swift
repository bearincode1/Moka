import AppKit

/// The quiet segmented control of the Roast themes: a `fill` track (radius 10) with the selected segment drawn on the
/// selected fill plus a 1-px `rim`. Wired like `FlatTabBar` (`onSelect`, `select(_:notify:)`) and also sends its
/// target/action. A radio group for accessibility; Left/Right arrows move the selection when it has keyboard focus.
@MainActor public final class QuietSegmentedControl: NSControl {
    public static let trackRadius: CGFloat = 10
    static let segmentRadius: CGFloat = 8
    static let inset: CGFloat = 3
    public static let height: CGFloat = 30

    public let titles: [String]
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

    public init(titles: [String]) {
        self.titles = titles
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        focusRingType = .exterior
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
        let w = bounds.width / CGFloat(titles.count)
        return min(titles.count - 1, Int(p.x / w))
    }

    private func segmentRect(_ i: Int) -> NSRect {
        let w = bounds.width / CGFloat(titles.count)
        return NSRect(x: CGFloat(i) * w, y: 0, width: w, height: bounds.height).insetBy(dx: Self.inset, dy: Self.inset)
    }

    // MARK: Size

    private var segmentFont: NSFont { UI.Font.ui(13, .medium) }
    public override var intrinsicContentSize: NSSize {
        let widest = titles.map { ($0 as NSString).size(withAttributes: [.font: segmentFont]).width }.max() ?? 0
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
                c.selected.setFill(); path.fill()
                c.rim.setStroke(); path.lineWidth = 1
                NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: Self.segmentRadius, yRadius: Self.segmentRadius).stroke()
            }
            let color = selected ? c.text : (hoverSegment == i ? c.text : c.secondaryText)
            let attrs: [NSAttributedString.Key: Any] = [.font: segmentFont, .foregroundColor: color]
            let s = (titles[i] as NSString).size(withAttributes: attrs)
            (titles[i] as NSString).draw(at: NSPoint(x: r.midX - s.width / 2, y: r.midY - s.height / 2), withAttributes: attrs)
        }
    }

    // MARK: Accessibility

    public override func accessibilityRole() -> NSAccessibility.Role? { .radioGroup }
    public override func accessibilityChildren() -> [Any]? {
        titles.indices.map { i in
            let e = NSAccessibilityElement()
            e.setAccessibilityRole(.radioButton)
            e.setAccessibilityLabel(titles[i])
            e.setAccessibilityValue(i == selectedSegment ? 1 : 0)
            e.setAccessibilityParent(self)
            e.setAccessibilityFrameInParentSpace(segmentRect(i))
            e.setAccessibilityEnabled(isEnabled)
            return e
        }
    }
    public override func accessibilityPerformPress() -> Bool { true }
}
