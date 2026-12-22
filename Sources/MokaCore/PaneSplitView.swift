import AppKit

/// Two panes with a divider the user can drag, used wherever Moka divides an area.
///
/// The panes are placed by frame. With `NSSplitView` every tool added width constraints, holding priorities and
/// deferred `setPosition` calls of its own, and those moved the divider back after a drag. Here one value,
/// `position`, says where the divider belongs: only the user (or the owner, by setting it) changes it, and a window
/// too small for it narrows the panes for as long as it is small, without forgetting it.
@MainActor
public final class PaneSplitView: NSView {
    public enum Position: Equatable, Sendable {
        /// The first pane keeps this length and the second takes the rest.
        case first(CGFloat)
        /// The second pane keeps this length and the first takes the rest.
        case second(CGFloat)
        /// The first pane's share, kept as the area changes size.
        case fraction(CGFloat)

        /// As kept in the defaults: "first 240", "second 320", "fraction 0.4".
        var saved: String {
            switch self {
            case .first(let l): return "first \(Double(l))"
            case .second(let l): return "second \(Double(l))"
            case .fraction(let f): return "fraction \(Double(f))"
            }
        }
        init?(saved: String) {
            let parts = saved.split(separator: " ")
            guard parts.count == 2, let value = Double(parts[1]), value.isFinite, value >= 0 else { return nil }
            switch parts[0] {
            case "first": self = .first(value)
            case "second": self = .second(value)
            case "fraction" where value <= 1: self = .fraction(value)
            default: return nil
            }
        }
    }

    /// One way to divide the area: where the divider starts, the least length of each pane, and the name the user's
    /// own position is kept under (nil: only for as long as the view lives).
    public struct Arrangement {
        public var position: Position
        public var minimums: (first: CGFloat, second: CGFloat)
        public var name: String?
        public init(_ position: Position, minimums: (first: CGFloat, second: CGFloat), name: String? = nil) {
            self.position = position; self.minimums = minimums; self.name = name
        }
    }

    /// Side by side (a vertical divider); otherwise the first pane is above the second.
    public var sideBySide: Bool { didSet { if sideBySide != oldValue { divider.sideBySide = sideBySide; needsLayout = true } } }
    /// Where the divider belongs. The panes may be off it while the area is too small.
    public var position: Position { didSet { if position != oldValue { needsLayout = true } } }
    /// Where a double-click on the divider puts it back; the position it was created with unless changed.
    public var defaultPosition: Position
    /// The least length of each pane. When both do not fit, they share what there is in proportion.
    public var minimums: (first: CGFloat, second: CGFloat) = (120, 120) { didSet { needsLayout = true } }
    /// Islands: the divider is an empty gap of this width (nil: a 1 pt line).
    public var gap: CGFloat? { didSet { if gap != oldValue { divider.drawsLine = gap == nil; needsLayout = true } } }
    /// The user moved the divider (at the end of a drag, or by a double-click).
    public var onUserMove: ((Position) -> Void)?
    /// The divider is where the user put it, now or in an earlier launch: a new default does not move it.
    public private(set) var isUserPlaced = false
    /// Where the user's positions are kept.
    private let defaults: UserDefaults
    private var name: String?
    /// The two arrangements of a split that turns with its width, and where the user left the one not shown now.
    private var adaptive: (width: CGFloat, beside: Arrangement, stacked: Arrangement, other: Position?)?

    public private(set) var first: NSView?
    public private(set) var second: NSView?
    private let divider = PaneDivider()
    public static let grabWidth: CGFloat = 9

    public init(sideBySide: Bool, position: Position, defaults: UserDefaults = .standard) {
        self.sideBySide = sideBySide
        self.position = position
        self.defaults = defaults
        defaultPosition = position
        super.init(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        divider.sideBySide = sideBySide
        divider.owner = self
        addSubview(divider)
    }
    required init?(coder: NSCoder) { fatalError() }

    public override var isFlipped: Bool { true }

    public func setPanes(_ first: NSView?, _ second: NSView?) {
        for old in [self.first, self.second] where old != nil && old !== first && old !== second && old?.superview === self {
            old?.removeFromSuperview()
        }
        self.first = first
        self.second = second
        for pane in [first, second] {
            guard let pane, pane.superview !== self else { continue }
            pane.translatesAutoresizingMaskIntoConstraints = true
            pane.autoresizingMask = []
            addSubview(pane, positioned: .below, relativeTo: divider)
        }
        needsLayout = true
    }

    // MARK: Arrangements

    private static func key(_ name: String) -> String { "MokaDivider.\(name)" }

    /// Keeps the user's position under `name` across launches, and goes to the one kept there, if any.
    public func remember(as name: String) {
        self.name = name
        let saved = defaults.string(forKey: Self.key(name)).flatMap(Position.init(saved:))
        isUserPlaced = saved != nil
        position = saved ?? defaultPosition
    }

    /// Divides the area this way whatever its width.
    public func arrange(sideBySide: Bool, _ arrangement: Arrangement) {
        adaptive = nil
        apply(arrangement, sideBySide: sideBySide)
    }

    /// Side by side from `width`, one above the other in less. Each has its own position, so going from one to the
    /// other and back leaves both where the user had them.
    public func arrange(from width: CGFloat, beside: Arrangement, stacked: Arrangement) {
        adaptive = (width, beside, stacked, nil)
        let wide = bounds.width >= width
        apply(wide ? beside : stacked, sideBySide: wide)
    }

    private func apply(_ arrangement: Arrangement, sideBySide: Bool) {
        self.sideBySide = sideBySide
        minimums = arrangement.minimums
        defaultPosition = arrangement.position
        name = nil
        isUserPlaced = false
        if let name = arrangement.name { remember(as: name) } else { position = arrangement.position }
    }

    /// Keeps the divider where it is, out of the user's reach (one of the panes is folded).
    public var isLocked = false { didSet { if isLocked != oldValue { needsLayout = true } } }

    /// Moves the starting position (the contents changed what suits them); the divider follows unless the user has
    /// placed it.
    public func setDefaultPosition(_ new: Position) {
        defaultPosition = new
        if !isUserPlaced { position = new }
    }

    /// The width crossed the one that decides between side by side and stacked.
    private func adapt() {
        guard let a = adaptive, bounds.width > 0, (bounds.width >= a.width) != sideBySide else { return }
        let wide = !sideBySide
        let leaving = isUserPlaced ? position : nil
        apply(wide ? a.beside : a.stacked, sideBySide: wide)
        if let back = a.other, name == nil { position = back; isUserPlaced = true }
        adaptive?.other = leaving
    }

    private func userMoved(back: Bool) {
        isUserPlaced = !back
        if let name { back ? defaults.removeObject(forKey: Self.key(name)) : defaults.set(position.saved, forKey: Self.key(name)) }
        onUserMove?(position)
    }

    /// A pane hidden with `isHidden` leaves its room to the other. Call after hiding or showing one.
    public func panesChanged() { needsLayout = true }

    /// Both panes are on screen, so there is something to divide.
    public var isDivided: Bool { shows(first) && shows(second) }
    private func shows(_ pane: NSView?) -> Bool { pane.map { !$0.isHidden && $0.superview === self } ?? false }

    /// A pane taken away by its owner leaves its room to the other.
    public override func willRemoveSubview(_ subview: NSView) {
        super.willRemoveSubview(subview)
        needsLayout = true
    }

    private var length: CGFloat { sideBySide ? bounds.width : bounds.height }
    private var thickness: CGFloat { gap ?? 1 }
    /// What the two panes share.
    private var room: CGFloat { max(0, length - thickness) }

    /// The first pane's length on screen for a wanted one: both minimums hold while they fit.
    static func clamped(_ wanted: CGFloat, room: CGFloat, minimums: (first: CGFloat, second: CGFloat)) -> CGFloat {
        let least = minimums.first + minimums.second
        guard room > 0 else { return 0 }
        guard room >= least else { return least > 0 ? (room * minimums.first / least).rounded() : (room / 2).rounded() }
        return min(max(wanted, minimums.first), room - minimums.second).rounded()
    }

    private func firstLength(for position: Position) -> CGFloat {
        let wanted: CGFloat
        switch position {
        case .first(let l): wanted = l
        case .second(let l): wanted = room - l
        case .fraction(let f): wanted = room * f
        }
        return Self.clamped(wanted, room: room, minimums: minimums)
    }

    /// The first pane's length as laid out.
    public var firstLength: CGFloat { firstLength(for: position) }

    public override func layout() {
        super.layout()
        place()
    }

    /// AppKit resizes subviews before the layout pass; placing the panes here too keeps them in step in a live resize.
    public override func resizeSubviews(withOldSize oldSize: NSSize) { place() }

    private func place() {
        // Not on screen yet: panes of no size would break their contents' own constraints.
        guard bounds.width > 0, bounds.height > 0 else { return }
        adapt()
        guard isDivided, let first, let second else {
            divider.isHidden = true
            for pane in [first, second] where shows(pane) { set(pane!, bounds) }
            return
        }
        divider.isHidden = isLocked
        let a = firstLength
        let b = max(0, room - a)
        if sideBySide {
            set(first, NSRect(x: 0, y: 0, width: a, height: bounds.height))
            set(second, NSRect(x: a + thickness, y: 0, width: b, height: bounds.height))
        } else {
            set(first, NSRect(x: 0, y: 0, width: bounds.width, height: a))
            set(second, NSRect(x: 0, y: a + thickness, width: bounds.width, height: b))
        }
        let grab = max(Self.grabWidth, thickness), start = a + thickness / 2 - grab / 2
        divider.frame = sideBySide ? NSRect(x: start, y: 0, width: grab, height: bounds.height)
                                   : NSRect(x: 0, y: start, width: bounds.width, height: grab)
    }

    private func set(_ view: NSView, _ frame: NSRect) { if view.frame != frame { view.frame = frame } }

    // MARK: Moving the divider

    /// Puts the first pane at `length`, as a drag does: the position keeps its kind (a share stays a share).
    public func moveDivider(toFirstLength wanted: CGFloat) {
        let a = Self.clamped(wanted, room: room, minimums: minimums)
        switch position {
        case .first: position = .first(a)
        case .second: position = .second(room - a)
        case .fraction: position = .fraction(room > 0 ? a / room : 0.5)
        }
        layoutSubtreeIfNeeded()
    }

    fileprivate func dragged(to point: NSPoint, grabOffset: CGFloat) {
        moveDivider(toFirstLength: (sideBySide ? point.x : point.y) - grabOffset)
    }
    fileprivate func dragEnded() { userMoved(back: false) }
    fileprivate func reset() {
        position = defaultPosition
        layoutSubtreeIfNeeded()
        userMoved(back: true)
    }

    public var dividerForTesting: NSView { divider }
    /// A drag of the divider by `delta` points, from the press to the release.
    public func dragForTesting(by delta: CGFloat) {
        moveDivider(toFirstLength: firstLength + delta)
        dragEnded()
    }
}

/// The strip over the divider: wider than what is drawn, so it is easy to catch.
@MainActor
private final class PaneDivider: NSView {
    weak var owner: PaneSplitView?
    var sideBySide = true { didSet { window?.invalidateCursorRects(for: self); needsDisplay = true } }
    var drawsLine = true { didSet { needsDisplay = true } }
    private var grabOffset: CGFloat = 0
    private var moved = false
    private var themeObserver: NSObjectProtocol?

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.splitter)
        setAccessibilityLabel("Divider")
        themeObserver = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.needsDisplay = true }
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let o = themeObserver { NotificationCenter.default.removeObserver(o) } }

    override var isOpaque: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: sideBySide ? .resizeLeftRight : .resizeUpDown) }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        window?.invalidateCursorRects(for: self)
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        guard drawsLine else { return }
        let theme = ChromeTheme.current(for: self)
        let line = sideBySide ? NSRect(x: ((bounds.width - 1) / 2).rounded(), y: 0, width: 1, height: bounds.height)
            : NSRect(x: 0, y: ((bounds.height - 1) / 2).rounded(), width: bounds.width, height: 1)
        // The hairline is translucent and no pane is under it: over the panes' own ground it is the same line anywhere.
        for color in [theme.editor, theme.hairline] { color.setFill(); line.fill(using: .sourceOver) }
    }

    override func mouseDown(with event: NSEvent) {
        guard let owner else { return }
        if event.clickCount == 2 { moved = false; owner.reset(); return }
        let p = owner.convert(event.locationInWindow, from: nil)
        grabOffset = (sideBySide ? p.x : p.y) - owner.firstLength
        moved = false
    }
    override func mouseDragged(with event: NSEvent) {
        guard let owner else { return }
        moved = true
        owner.dragged(to: owner.convert(event.locationInWindow, from: nil), grabOffset: grabOffset)
    }
    override func mouseUp(with event: NSEvent) {
        if moved { owner?.dragEnded() }
        moved = false
    }
}
