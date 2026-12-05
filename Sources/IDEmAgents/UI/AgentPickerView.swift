import AppKit
import IDEmCore

/// One agent to pick from: its provider tile, its name, and a highlighted frame while it is the chosen one.
/// Agents whose executable is not on the PATH are dimmed, and say so in their tooltip.
@MainActor final class AgentTileView: NSView {
    var onTap: (() -> Void)?
    let profile: AgentProfile
    private let badge = ProviderBadge(size: 26)
    private let name = oneLineLabel(size: UI.Font.body)
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    var isSelected = false { didSet { needsDisplay = true; refresh() } }
    var isInstalled = true { didSet { badge.muted = !isInstalled; refresh() } }

    static let inset: CGFloat = 8
    static let height: CGFloat = 42

    init(profile: AgentProfile) {
        self.profile = profile
        super.init(frame: .zero)
        name.stringValue = profile.name
        for v in [badge, name] as [NSView] { addSubview(v) }
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inset), badge.centerYAnchor.constraint(equalTo: centerYAnchor),
            name.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: Self.inset), name.centerYAnchor.constraint(equalTo: centerYAnchor),
            name.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Self.inset - 2),
        ])
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        let w = (profile.name as NSString).size(withAttributes: [.font: UI.Font.body()]).width
        return NSSize(width: ceil(w) + 26 + Self.inset * 3 + 2, height: Self.height)
    }

    private func refresh() {
        let t = ChromeTheme.current(for: self)
        name.textColor = isInstalled ? (isSelected ? t.text : t.secondaryText) : t.secondaryText.withAlphaComponent(0.6)
        toolTip = isInstalled ? profile.command : (profile.installHint.isEmpty ? "“\(profile.command)” is not on your PATH" : profile.installHint)
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh(); needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: UI.Radius.medium, yRadius: UI.Radius.medium)
        if isSelected {
            t.accent.withAlphaComponent(0.16).setFill(); path.fill()
            t.accent.setStroke(); path.lineWidth = 1.5; path.stroke()
        } else {
            if hovering { t.hover.setFill(); path.fill() }
            t.selected.setStroke(); path.lineWidth = 1; path.stroke()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(tracking!)
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) { onTap?() }
}

/// Every agent a new session can run, side by side as tiles with their own icons, wrapping onto as many rows as the
/// width needs. Replaces a pop-up so the choice is visible at a glance instead of hidden behind one title.
@MainActor final class AgentPickerView: NSView {
    /// Called with the index of the tile that was clicked.
    var onSelect: ((Int) -> Void)?
    private(set) var selectedIndex: Int?
    private let tiles: [AgentTileView]
    private let spacing = UI.Space.s
    private var heightConstraint: NSLayoutConstraint!

    init(profiles: [AgentProfile]) {
        tiles = profiles.map { AgentTileView(profile: $0) }
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        for (i, tile) in tiles.enumerated() {
            tile.onTap = { [weak self] in self?.select(i, notify: true) }
            addSubview(tile)
        }
        heightConstraint = heightAnchor.constraint(equalToConstant: 0)
        heightConstraint.isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    var tileNames: [String] { tiles.map(\.profile.name) }
    var installedStates: [Bool] { tiles.map(\.isInstalled) }

    func select(_ index: Int?, notify: Bool) {
        selectedIndex = index
        for (i, tile) in tiles.enumerated() { tile.isSelected = i == index }
        if notify, let index { onSelect?(index) }
    }

    /// Dims the agents whose executable is missing and refreshes the tooltips.
    func setInstalled(_ installed: (AgentProfile) -> Bool) {
        for tile in tiles { tile.isInstalled = installed(tile.profile) }
    }

    /// Tiles left to right, top to bottom, wrapping at `width`.
    private func metrics(for width: CGFloat) -> (frames: [NSRect], height: CGFloat) {
        var frames: [NSRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for tile in tiles {
            let size = tile.intrinsicContentSize
            if x > 0, x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            frames.append(NSRect(x: x, y: y, width: size.width, height: size.height))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return (frames, tiles.isEmpty ? 0 : y + rowHeight)
    }

    override func layout() {
        super.layout()
        let (frames, height) = metrics(for: bounds.width)
        for (tile, frame) in zip(tiles, frames) where tile.frame != frame { tile.frame = frame }
        if abs(heightConstraint.constant - height) > 0.5 { heightConstraint.constant = height }
    }
}
