import AppKit
import MokaCore
import MokaAgents

/// What a tab of the Database tool holds: a console, a table's data, a definition.
@MainActor
protocol DatabaseTabContent: NSView {
    var title: String { get }
    /// The glyph in front of the title.
    var tabSymbol: String { get }
    var connectionID: UUID? { get }
    var onTitleChange: ((String) -> Void)? { get set }
    var onSelectionChange: (() -> Void)? { get set }
    /// Whether this tab may act on the run and format shortcuts now.
    var handlesKeyboardShortcuts: (() -> Bool)? { get set }
    var selectionAttachment: Attachment? { get }
    func focusContent()
    /// The tab came to the front: the first time, it loads what it needs.
    func shown()
    func applySettings(_ s: AppSettings)
    /// The list of data sources changed.
    func reloadConnections()
    /// The names of the data source were loaded again.
    func refreshSchema()
    func saveNow()
    /// What closing would lose, in a few words. A value still being typed counts.
    func unfinishedWork() -> [String]
    /// Whether closing the server session would lose something.
    var losesWorkOnDisconnect: Bool { get }
    /// Asks what to do with unfinished work; false keeps the tab open.
    func confirmClose() async -> Bool
    /// Stops what runs and closes the server session; the view is not used afterwards.
    func endSession() async
}

/// Menu item that runs a closure.
final class ActionMenuItem: NSMenuItem {
    private let run: () -> Void
    init(_ title: String, enabled: Bool = true, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: enabled ? #selector(fire) : nil, keyEquivalent: "")
        target = self
        isEnabled = enabled
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { run() }
}

/// A tab on its way to another place: the tab and the pane it comes from.
struct DraggedConsoleTab: Equatable {
    static let type = NSPasteboard.PasteboardType("dev.moka.database-tab")
    var id: String
    var pane: Int
    /// The window it belongs to: a tab does not move between windows.
    var window: Int

    var pasteboardItem: NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString("\(window)\n\(pane)\n\(id)", forType: Self.type)
        return item
    }
    init(id: String, pane: Int, window: Int) { self.id = id; self.pane = pane; self.window = window }
    init?(_ pasteboard: NSPasteboard) {
        let parts = pasteboard.string(forType: Self.type)?.split(separator: "\n", maxSplits: 2).map(String.init) ?? []
        guard parts.count == 3, let window = Int(parts[0]), let pane = Int(parts[1]) else { return nil }
        self.init(id: parts[2], pane: pane, window: window)
    }
}

/// Where in a pane a dragged tab would land.
enum TabDropTarget: Equatable {
    /// Between two tabs of the strip.
    case strip(Int)
    case center
    case edge(PaneTree.Edge)

    /// The outer quarter of each side opens a pane there; the nearest side wins in the corners. `p.y` grows downwards.
    static func inContent(_ p: NSPoint, size: NSSize) -> TabDropTarget {
        guard size.width > 0, size.height > 0 else { return .center }
        let x = p.x / size.width, y = p.y / size.height
        let near = [(x, PaneTree.Edge.left), (1 - x, .right), (y, .top), (1 - y, .bottom)].min { $0.0 < $1.0 }!
        return near.0 < 0.25 ? .edge(near.1) : .center
    }
}

/// The part of a pane a dragged tab would take, washed in the accent.
private final class DropHintView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let accent = ChromeTheme.current(for: self).accent
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 4), xRadius: UI.Radius.medium, yRadius: UI.Radius.medium)
        accent.withAlphaComponent(0.14).setFill(); path.fill()
        accent.withAlphaComponent(0.55).setStroke(); path.stroke()
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: - Tab strip

/// The tabs of one pane, like the editor's: the selected tab a pill in the navigation colour with ink text, the others quiet. Tabs that do not fit are reached by scrolling, or from the menu at the end of the strip.
final class ConsoleTabBar: ThemedView {
    struct Tab: Equatable { var id: String; var title: String; var symbol = "terminal" }
    private(set) var tabs: [Tab] = []
    private(set) var selectedID: String?
    var onSelect: ((String) -> Void)?
    var onClose: ((String) -> Void)?
    /// The context menu of a tab.
    var menuForTab: ((String) -> NSMenu?)?
    var dragged: ((String) -> DraggedConsoleTab?)?
    /// The pane the user works in shows its selected tab in full; the others are quieter.
    var isPaneFocused = true { didSet { items.forEach { $0.isPaneFocused = isPaneFocused } } }

    /// A pane without tabs has no strip.
    var isCollapsed = false {
        didSet {
            isHidden = isCollapsed
            height.constant = isCollapsed ? 0 : FolioTool.tabHeaderHeight
        }
    }
    private var height: NSLayoutConstraint!

    private var items: [TabItemView] = []
    private let scroll = TabStripScrollView()
    private let doc = FlippedTabView()
    private lazy var moreButton = FolioIconButton(symbol: "chevron.down", tip: "Show All Tabs", target: self, action: #selector(showAll(_:)))

    override init(frame: NSRect) {
        super.init(frame: frame)
        fill = { $0.editor }
        translatesAutoresizingMaskIntoConstraints = false
        height = heightAnchor.constraint(equalToConstant: FolioTool.tabHeaderHeight)
        height.isActive = true
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = false
        scroll.verticalScrollElasticity = .none
        scroll.documentView = doc
        addSubview(scroll)
        moreButton.translatesAutoresizingMaskIntoConstraints = true
        moreButton.isHidden = true
        addSubview(moreButton)
        setAccessibilityElement(true)
        setAccessibilityRole(.tabGroup)
        setAccessibilityLabel("Consoles")
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        ChromeTheme.current(for: self).hairline.setFill()
        NSRect(x: 0, y: isFlipped ? bounds.maxY - 1 : 0, width: bounds.width, height: 1).fill(using: .sourceOver)
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        items.forEach { $0.needsDisplay = true }
    }

    var tabFontForTesting: NSFont { TabItemView.font }
    var tabRadiusForTesting: CGFloat { TabItemView.radius }
    var overflowShownForTesting: Bool { !moreButton.isHidden }
    func itemForTesting(_ id: String) -> NSView? { items.first { $0.id == id } }
    var visibleRectForTesting: NSRect { scroll.documentVisibleRect }

    /// Shows these tabs. The views of tabs that stay are kept, so a drag or a hover is not cut short.
    func show(_ new: [Tab], selected: String?) {
        if new != tabs {
            let old = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            items = new.map { tab in
                let v = old[tab.id] ?? makeItem(tab.id)
                v.title = tab.title
                v.symbol = tab.symbol
                return v
            }
            for v in old.values where !items.contains(where: { $0 === v }) { v.removeFromSuperview() }
            for v in items where v.superview !== doc { doc.addSubview(v) }
            tabs = new
        }
        selectedID = selected
        items.forEach { $0.isSelectedTab = $0.id == selected; $0.isPaneFocused = isPaneFocused }
        layoutTabs()
        revealed = false
        revealSelected()
        needsDisplay = true
    }

    /// The selected tab was scrolled into view since it was chosen; after that the user scrolls the strip freely.
    private var revealed = false
    private func revealSelected() {
        guard !revealed, scroll.bounds.width > 0, let v = items.first(where: { $0.isSelectedTab }) else { return }
        revealed = true
        let clip = scroll.contentView
        var x = clip.bounds.minX
        if v.frame.maxX > x + scroll.bounds.width { x = v.frame.maxX - scroll.bounds.width }
        if v.frame.minX < x { x = v.frame.minX }
        clip.scroll(to: NSPoint(x: max(0, x), y: 0))
        scroll.reflectScrolledClipView(clip)
    }

    private func makeItem(_ id: String) -> TabItemView {
        let v = TabItemView(id: id)
        v.onSelect = { [weak self] in self?.onSelect?(id) }
        v.onClose = { [weak self] in self?.onClose?(id) }
        v.makeMenu = { [weak self] in self?.menuForTab?(id) }
        v.dragged = { [weak self] in self?.dragged?(id) }
        return v
    }

    override func layout() { super.layout(); layoutTabs(); revealSelected() }

    private func layoutTabs() {
        var x: CGFloat = 4
        for v in items {
            let w = min(max(v.preferredWidth, 90), 240)
            v.frame = NSRect(x: x, y: 0, width: w, height: max(0, bounds.height - 1))
            x += w
        }
        let overflows = x > bounds.width
        moreButton.isHidden = !overflows
        let room = overflows ? max(0, bounds.width - 30) : bounds.width
        scroll.frame = NSRect(x: 0, y: 1, width: room, height: max(0, bounds.height - 1))
        doc.frame = NSRect(x: 0, y: 0, width: max(x, room), height: scroll.bounds.height)
        moreButton.frame = NSRect(x: bounds.width - 28, y: (bounds.height - UI.Control.small) / 2, width: UI.Control.small, height: UI.Control.small)
    }

    @objc private func showAll(_ sender: NSButton) {
        let menu = NSMenu()
        for t in tabs {
            let item = ActionMenuItem(t.title) { [weak self] in self?.onSelect?(t.id) }
            item.state = t.id == selectedID ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 2), in: sender)
    }

    // MARK: Dropping

    /// The place in the strip under `windowPoint`, or nil when it is outside.
    func insertionIndex(at windowPoint: NSPoint) -> Int? {
        guard bounds.contains(convert(windowPoint, from: nil)) else { return nil }
        let x = doc.convert(windowPoint, from: nil).x
        return items.firstIndex { x < $0.frame.midX } ?? items.count
    }
    /// The gap a tab dropped at `index` would open, in `view`'s coordinates.
    func gapFrame(at index: Int, in view: NSView) -> NSRect {
        let x = index < items.count ? items[index].frame.minX : items.last?.frame.maxX ?? 0
        return view.convert(NSRect(x: x - 6, y: 0, width: 12, height: doc.bounds.height), from: doc)
    }
}

private final class FlippedTabView: NSView { override var isFlipped: Bool { true } }

/// A mouse wheel scrolls the strip too, not only a trackpad's sideways swipe.
private final class TabStripScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        guard abs(event.scrollingDeltaX) < abs(event.scrollingDeltaY), let doc = documentView else { return super.scrollWheel(with: event) }
        let step = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 10)
        let x = min(max(contentView.bounds.minX - step, 0), max(0, doc.frame.width - contentView.bounds.width))
        contentView.scroll(to: NSPoint(x: x, y: 0))
        reflectScrolledClipView(contentView)
    }
}

private final class TabItemView: NSView, NSDraggingSource {
    let id: String
    var title = "" { didSet { if title != oldValue { needsDisplay = true; toolTip = title; setAccessibilityLabel(title) } } }
    var symbol = "terminal" { didSet { if symbol != oldValue { needsDisplay = true } } }
    /// The editor's tab, in the lower strip of a tool window.
    static let radius: CGFloat = 9
    static let pillHeight: CGFloat = 29
    static var font: NSFont { UI.Font.ui(14, .medium) }
    var isSelectedTab = false { didSet { if isSelectedTab != oldValue { needsDisplay = true; setAccessibilityValue(isSelectedTab) } } }
    var isPaneFocused = true { didSet { if isPaneFocused != oldValue { needsDisplay = true } } }
    var onSelect: (() -> Void)?
    var onClose: (() -> Void)?
    var makeMenu: (() -> NSMenu?)?
    var dragged: (() -> DraggedConsoleTab?)?
    private var hovering = false { didSet { needsDisplay = true } }
    private var overClose = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?
    private var pressedAt: NSPoint?

    init(id: String) {
        self.id = id
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
    }
    required init?(coder: NSCoder) { fatalError() }

    var preferredWidth: CGFloat { ceil((title as NSString).size(withAttributes: [.font: Self.font]).width) + 70 }
    private var closeRect: NSRect { NSRect(x: bounds.width - 24, y: (bounds.height - 18) / 2, width: 18, height: 18) }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow], owner: self)
        addTrackingArea(tracking!)
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false; overClose = false }
    override func mouseMoved(with event: NSEvent) { overClose = closeRect.contains(convert(event.locationInWindow, from: nil)) }
    override func mouseDown(with event: NSEvent) {
        if closeRect.contains(convert(event.locationInWindow, from: nil)) { onClose?(); return }
        pressedAt = event.locationInWindow
        onSelect?()
    }
    override func mouseUp(with event: NSEvent) { pressedAt = nil }
    override func otherMouseDown(with event: NSEvent) { onClose?() }
    override func mouseDragged(with event: NSEvent) {
        guard let from = pressedAt, hypot(event.locationInWindow.x - from.x, event.locationInWindow.y - from.y) > 5,
              let tab = dragged?(), let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return }
        pressedAt = nil
        cacheDisplay(in: bounds, to: rep)
        let image = NSImage(size: bounds.size)
        image.addRepresentation(rep)
        let item = NSDraggingItem(pasteboardWriter: tab.pasteboardItem)
        item.setDraggingFrame(bounds, contents: image)
        beginDraggingSession(with: [item], event: event, source: self)
    }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? [.move, .copy] : []
    }
    override func menu(for event: NSEvent) -> NSMenu? { makeMenu?() }
    override func accessibilityPerformPress() -> Bool { onSelect?(); return true }

    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let pill = NSBezierPath(roundedRect: bounds.insetBy(dx: 2.5, dy: (bounds.height - Self.pillHeight) / 2), xRadius: Self.radius, yRadius: Self.radius)
        if isSelectedTab { (isPaneFocused ? t.panel : t.hoverWash).setFill(); pill.fill() }
        else if hovering { t.hoverWash.setFill(); pill.fill() }
        let ink = isSelectedTab && isPaneFocused ? t.text : t.secondaryText
        if let icon = FolioIconButton.glyph(symbol, size: 13)?.tinted(t.secondaryText) {
            icon.draw(in: NSRect(x: 12, y: (bounds.height - icon.size.height) / 2, width: icon.size.width, height: icon.size.height))
        }
        let p = NSMutableParagraphStyle(); p.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: ink, .paragraphStyle: p]
        let height = ceil(Self.font.ascender - Self.font.descender)
        (title as NSString).draw(in: NSRect(x: 31, y: (bounds.height - height) / 2, width: max(0, bounds.width - 58), height: height), withAttributes: attrs)
        if isSelectedTab || hovering {
            if overClose { t.hoverWash.setFill(); NSBezierPath(roundedRect: closeRect, xRadius: UI.Radius.small, yRadius: UI.Radius.small).fill() }
            if let x = FolioIcons.image("close", size: 13)?.tinted(t.secondaryText) {
                x.draw(in: NSRect(x: closeRect.midX - x.size.width / 2, y: closeRect.midY - x.size.height / 2, width: x.size.width, height: x.size.height))
            }
        }
    }
}

// MARK: - Pane

/// One pane of the console area: its tab strip and the selected tab's view. Takes tabs dragged from this or another pane.
@MainActor
final class ConsolePane: ThemedView {
    let tabs = ConsoleTabBar()
    let pane: Int
    private let host = ThemedView()
    private let empty = EmptyState(symbol: "terminal", title: "No console open", hint: "Double-click a table or choose New Query Console.")
    private var content: NSView?
    private var dropHint: DropHintView?
    /// A tab was dropped here; false when nothing changed.
    var onDrop: ((DraggedConsoleTab, TabDropTarget) -> Bool)?

    init(pane: Int) {
        self.pane = pane
        super.init(frame: .zero)
        fill = { $0.editor }
        host.fill = { $0.editor }
        host.translatesAutoresizingMaskIntoConstraints = false
        empty.center(in: host, of: host)
        addSubview(tabs)
        addSubview(host)
        NSLayoutConstraint.activate([
            tabs.topAnchor.constraint(equalTo: topAnchor), tabs.leadingAnchor.constraint(equalTo: leadingAnchor),
            tabs.trailingAnchor.constraint(equalTo: trailingAnchor),
            host.topAnchor.constraint(equalTo: tabs.bottomAnchor), host.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.trailingAnchor.constraint(equalTo: trailingAnchor), host.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        registerForDraggedTypes([DraggedConsoleTab.type])
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ list: [ConsoleTabBar.Tab], selected: String?, content next: NSView?) {
        tabs.show(list, selected: selected)
        tabs.isCollapsed = list.isEmpty
        empty.isHidden = next != nil
        if next === content, next?.superview === host { return }
        // Another pane may have taken it already: then it is that pane's to show.
        if let content, content !== next, content.superview === host { content.removeFromSuperview() }
        content = next
        guard let next else { return }
        // The view is placed by frame: what is in it never decides the size of the pane.
        next.translatesAutoresizingMaskIntoConstraints = true
        next.autoresizingMask = [.width, .height]
        next.frame = host.bounds
        host.addSubview(next)
    }

    // MARK: Dropping tabs

    /// Where the drag is over this pane, or nil when the tab is not one this pane can take.
    private func dropTarget(_ info: NSDraggingInfo) -> (DraggedConsoleTab, TabDropTarget)? {
        guard let tab = DraggedConsoleTab(info.draggingPasteboard), tab.window == window?.windowNumber else { return nil }
        if let i = tabs.insertionIndex(at: info.draggingLocation) { return (tab, .strip(i)) }
        let p = host.convert(info.draggingLocation, from: nil)
        return (tab, .inContent(NSPoint(x: p.x, y: host.isFlipped ? p.y : host.bounds.height - p.y), size: host.bounds.size))
    }

    /// The area `target` would fill, in this view's coordinates.
    private func hintFrame(for target: TabDropTarget) -> NSRect {
        let r = host.frame
        let top = isFlipped ? r.minY : r.midY, bottom = isFlipped ? r.midY : r.minY
        switch target {
        case .strip(let i): return tabs.gapFrame(at: i, in: self)
        case .center: return r
        case .edge(.left): return NSRect(x: r.minX, y: r.minY, width: r.width / 2, height: r.height)
        case .edge(.right): return NSRect(x: r.midX, y: r.minY, width: r.width / 2, height: r.height)
        case .edge(.top): return NSRect(x: r.minX, y: top, width: r.width, height: r.height / 2)
        case .edge(.bottom): return NSRect(x: r.minX, y: bottom, width: r.width, height: r.height / 2)
        }
    }

    private func showHint(_ target: TabDropTarget?) {
        guard let target else { dropHint?.removeFromSuperview(); dropHint = nil; return }
        let hint = dropHint ?? DropHintView()
        if hint.superview == nil { addSubview(hint) }
        dropHint = hint
        hint.frame = hintFrame(for: target)
        hint.needsDisplay = true
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let (_, target) = dropTarget(sender) else { showHint(nil); return [] }
        showHint(target)
        return .move
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { showHint(nil) }
    override func draggingEnded(_ sender: NSDraggingInfo) { showHint(nil) }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        showHint(nil)
        guard let (tab, target) = dropTarget(sender) else { return false }
        return onDrop?(tab, target) ?? false
    }
}
