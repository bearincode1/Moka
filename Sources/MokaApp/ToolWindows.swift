import AppKit
import MokaCore

// MARK: - Tool window identity

enum ToolAnchor { case left, bottom, right }

extension StatusBar.Tool {
    var anchor: ToolAnchor {
        switch self {
        case .agents, .project, .git, .review, .taskManager, .workflows: return .left
        case .database, .containers: return .right
        default: return .bottom
        }
    }

    var symbol: String {
        switch self {
        case .project: return "folder"
        case .git: return "checkmark.circle"
        case .review: return "arrow.triangle.pull"
        case .terminal: return "apple.terminal"
        case .find: return "magnifyingglass"
        case .problems: return "exclamationmark.circle"
        case .tests: return "play.circle"
        case .debug: return "ladybug"
        case .database: return "cylinder"
        case .agents: return "sparkles"
        case .taskManager: return "checklist"
        case .workflows: return "point.3.connected.trianglepath.dotted"
        case .containers: return "shippingbox"
        }
    }

    var icon: ToolIcon {
        switch self {
        case .agents: return .agents
        case .project: return .project
        case .git: return .git
        case .review: return .review
        case .terminal: return .terminal
        case .find: return .find
        case .problems: return .problems
        case .tests: return .tests
        case .debug: return .debug
        case .database: return .database
        case .taskManager: return .tasks
        case .workflows: return .workflows
        case .containers: return .containers
        }
    }

    /// Its shortcut, by the keymap in use.
    @MainActor var shortcutHint: String {
        let command: Selector? = switch self {
        case .project: #selector(ProjectActions.toggleSidebar(_:))
        case .git: #selector(ProjectActions.showGitTool(_:))
        case .terminal: #selector(ProjectActions.toggleTerminal(_:))
        case .problems: #selector(ProjectActions.showProblemsTool(_:))
        case .debug: #selector(ProjectActions.showDebugTool(_:))
        default: nil
        }
        if let command, let keys = MainMenu.shortcut(command) { return keys }
        switch self {
        case .project: return "⌘1"
        case .git: return "⌘0"
        case .review: return "⌃⌘P"
        case .terminal: return "⌥F12"
        case .find: return "⌘3"
        case .problems: return "⌘6"
        case .tests: return "⌘4"
        case .debug: return "⌘5"
        case .database: return "⌘8"
        case .agents: return "⌘9"
        case .taskManager: return "⌃⌥M"
        case .workflows: return "⌃⌥W"
        case .containers: return "⌃⌥K"
        }
    }
}

// MARK: - Stripe (vertical icon bar on the window edge)

final class StripeButton: NSButton {
    let tool: StatusBar.Tool
    var isActiveTool = false { didSet { needsDisplay = true } }
    /// Count shown as a small red badge (e.g. agent sessions waiting for the user); 0 hides it.
    var badge = 0 { didSet { needsDisplay = true } }
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?
    private var themeObserver: NSObjectProtocol?

    /// Folio II tool target: 35 x 35 pt around a 20 pt line icon.
    static let side: CGFloat = 35

    init(tool: StatusBar.Tool) {
        self.tool = tool
        super.init(frame: NSRect(x: 0, y: 0, width: Self.side, height: Self.side))
        isBordered = false
        title = ""
        imagePosition = .imageOnly
        imageScaling = .scaleNone
        toolTip = "\(tool.rawValue)  \(tool.shortcutHint)"
        setAccessibilityLabel(tool.rawValue)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: Self.side).isActive = true
        heightAnchor.constraint(equalToConstant: Self.side).isActive = true
        refreshImage()
        themeObserver = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshImage() }
        }
        settingsObserver = NotificationCenter.default.addObserver(forName: .mokaSettingsChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { self.toolTip = "\(self.tool.rawValue)  \(self.tool.shortcutHint)" } }
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { for o in [themeObserver, settingsObserver] { if let o { NotificationCenter.default.removeObserver(o) } } }
    private var settingsObserver: NSObjectProtocol?

    /// SF Symbol fallbacks carry alignment insets that would grow the frame past the 35 pt square.
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    /// The tool's Folio line icon, a template tinted in `draw`.
    func refreshImage() {
        image = IconCatalog.image(tool.icon, size: 20)
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshImage()
    }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(tracking!)
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    /// Active: solid action fill with the glyph inverted. Hover: the 4 % ink wash. Rest: the quiet ink.
    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let path = NSBezierPath(roundedRect: bounds, xRadius: UI.Radius.medium + 1, yRadius: UI.Radius.medium + 1)
        if isActiveTool {
            t.action.setFill(); path.fill()
            contentTintColor = t.actionText
        } else {
            if hovering { t.hoverWash.setFill(); path.fill() }
            contentTintColor = hovering ? t.text : t.secondaryText
        }
        super.draw(dirtyRect)
        if badge > 0 {
            let text = badge > 9 ? "9+" : "\(badge)"
            let attrs: [NSAttributedString.Key: Any] = [.font: UI.Font.ui(UI.Font.caption - 1, .semibold), .foregroundColor: t.actionText]
            let size = (text as NSString).size(withAttributes: attrs)
            let w = max(14, size.width + 7)
            let r = NSRect(x: bounds.maxX - w + 2, y: isFlipped ? -2 : bounds.maxY - 12, width: w, height: 14)
            t.action.setFill()
            NSBezierPath(roundedRect: r, xRadius: 7, yRadius: 7).fill()
            (isActiveTool ? t.editor : t.panel).setStroke()
            let ring = NSBezierPath(roundedRect: r.insetBy(dx: -0.5, dy: -0.5), xRadius: 7.5, yRadius: 7.5); ring.lineWidth = 1.5; ring.stroke()
            (text as NSString).draw(at: NSPoint(x: r.midX - size.width / 2, y: r.midY - size.height / 2), withAttributes: attrs)
        }
    }
}

/// Vertical bar of tool-window buttons: top group (main tools) and bottom group (bottom-docked tools).
final class ToolStripe: ThemedView {
    /// Folio II tool column width.
    static let width: CGFloat = 36
    var onToggle: ((StatusBar.Tool) -> Void)?
    private var buttons: [StatusBar.Tool: StripeButton] = [:]
    /// The tools of the top group, in order.
    let topTools: [StatusBar.Tool]
    /// The tools of the bottom group, in order.
    let bottomTools: [StatusBar.Tool]

    init(top: [StatusBar.Tool], bottom: [StatusBar.Tool], edge: NSRectEdge) {
        topTools = top
        bottomTools = bottom
        super.init(frame: .zero)
        if edge == .minX { usesWindowBackdrop = true } else { leftBorder = true }
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: Self.width).isActive = true
        let topStack = NSStackView(), bottomStack = NSStackView()
        for (stack, tools) in [(topStack, top), (bottomStack, bottom)] {
            stack.orientation = .vertical
            stack.spacing = 9
            stack.translatesAutoresizingMaskIntoConstraints = false
            for t in tools {
                let b = StripeButton(tool: t)
                b.target = self
                b.action = #selector(tapped(_:))
                buttons[t] = b
                stack.addArrangedSubview(b)
            }
            addSubview(stack)
        }
        NSLayoutConstraint.activate([
            topStack.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            topStack.centerXAnchor.constraint(equalTo: centerXAnchor),
            bottomStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            bottomStack.centerXAnchor.constraint(equalTo: centerXAnchor),
        ])
        needsUpdateConstraints = true
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func tapped(_ sender: StripeButton) { onToggle?(sender.tool) }

    /// The groups' gap: 9 pt when there is room, closing to 2 pt so the two groups never overlap in a short window.
    override func layout() {
        let stacks = subviews.compactMap { $0 as? NSStackView }
        let count = stacks.reduce(0) { $0 + $1.arrangedSubviews.filter { !$0.isHidden }.count }
        let gaps = CGFloat(max(count - stacks.count, 1))
        let spare = bounds.height - 6 - 9 - CGFloat(count) * StripeButton.side
        let spacing = min(9, max(2, (spare / gaps).rounded(.down)))
        for stack in stacks where stack.spacing != spacing { stack.spacing = spacing }
        super.layout()
    }

    /// The least height that shows every visible button with the tightest gap.
    var minimumHeight: CGFloat {
        let stacks = subviews.compactMap { $0 as? NSStackView }
        let count = stacks.reduce(0) { $0 + $1.arrangedSubviews.filter { !$0.isHidden }.count }
        return CGFloat(count) * StripeButton.side + CGFloat(max(count - stacks.count, 0)) * 2 + 6 + 9
    }

    private var bottomStack: NSStackView? { subviews.compactMap { $0 as? NSStackView }.last }

    /// Adds the Settings target at the foot of the column, styled like the tool buttons.
    func addSettingsButton(target: AnyObject?, action: Selector) {
        let b = StripeActionButton(icon: .settings, tip: "Settings (⌘,)")
        b.target = target
        b.action = action
        bottomStack?.addArrangedSubview(b)
        needsUpdateConstraints = true
    }

    func setActive(_ active: Set<StatusBar.Tool>) {
        for (t, b) in buttons { b.isActiveTool = active.contains(t) }
    }

    func setHidden(_ tool: StatusBar.Tool, _ hidden: Bool) {
        buttons[tool]?.isHidden = hidden
        needsUpdateConstraints = true
    }

    /// Keeps the window tall enough for every visible button: the window's minimum height follows the column.
    private lazy var minimumHeightConstraint: NSLayoutConstraint = {
        let c = heightAnchor.constraint(greaterThanOrEqualToConstant: 0)
        c.isActive = true
        return c
    }()
    override func updateConstraints() {
        minimumHeightConstraint.constant = minimumHeight
        super.updateConstraints()
    }
    func isToolHidden(_ tool: StatusBar.Tool) -> Bool { buttons[tool]?.isHidden ?? true }
    func setBadge(_ tool: StatusBar.Tool, _ n: Int) { buttons[tool]?.badge = n }
    func badge(_ tool: StatusBar.Tool) -> Int { buttons[tool]?.badge ?? 0 }
}

/// A column button that runs an action instead of toggling a tool (Settings).
final class StripeActionButton: NSButton {
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?
    init(icon: ToolIcon, tip: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: StripeButton.side, height: StripeButton.side))
        isBordered = false; title = ""; imagePosition = .imageOnly; imageScaling = .scaleNone
        image = IconCatalog.image(icon, size: 20)
        toolTip = tip
        setAccessibilityLabel(tip)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: StripeButton.side).isActive = true
        heightAnchor.constraint(equalToConstant: StripeButton.side).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }
    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(tracking!)
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        if hovering { t.hoverWash.setFill(); NSBezierPath(roundedRect: bounds, xRadius: UI.Radius.medium + 1, yRadius: UI.Radius.medium + 1).fill() }
        contentTintColor = hovering ? t.text : t.secondaryText
        super.draw(dirtyRect)
    }
}

// MARK: - Dock (tool window frame with header)

final class ToolDock: ThemedView {
    var onHide: (() -> Void)?
    private let titleLabel = NSTextField(labelWithString: "")
    private let content = NSView()
    private(set) var tool: StatusBar.Tool?
    private let header = ThemedView()
    /// Folio II navigation panel: the project header above the tool title and the branch footer below the content.
    /// Empty (zero height) on the right and bottom docks.
    private let accessoryTop = NSView(), accessoryBottom = NSView()
    private var themeToken: NSObjectProtocol?
    var titleFontForTesting: NSFont { titleLabel.font ?? UI.Font.ui(UI.Font.base) }
    private let anchor: ToolAnchor
    private lazy var headerHeight = header.heightAnchor.constraint(equalToConstant: anchor == .left ? 36 : UI.Control.header)
    /// Tools that draw their own Folio header (the terminal's Terminal / Tests / Problems tabs): the dock's title steps aside.
    static let ownHeaderTools: Set<StatusBar.Tool> = [.terminal]
    /// The tools that share the terminal's tabs at the bottom, in the tabs' order: going from one to another keeps the
    /// tabs where they are, instead of leaving a title with no way back.
    static let tabbedTools: [StatusBar.Tool] = [.terminal, .tests, .problems]
    /// A tab of `tabbedTools` was picked.
    var onSelectTool: ((StatusBar.Tool) -> Void)?
    private lazy var tabs: FolioTabStrip = {
        let strip = FolioTabStrip(titles: Self.tabbedTools.map(\.rawValue), trailing: [hideButton()])
        strip.fill = { $0.editor }
        strip.hairlineEdge = .top
        strip.onSelect = { [weak self] i in
            guard let self else { return }
            if let shown = self.tool.flatMap(Self.tabbedTools.firstIndex) { strip.select(shown, notify: false) }
            self.onSelectTool?(Self.tabbedTools[i])
        }
        strip.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(strip)
        NSLayoutConstraint.activate([
            strip.leadingAnchor.constraint(equalTo: header.leadingAnchor), strip.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            strip.topAnchor.constraint(equalTo: header.topAnchor),
        ])
        return strip
    }()
    private var showsTabs = false
    var headerHiddenForTesting: Bool { header.isHidden }
    var tabsForTesting: FolioTabStrip? { showsTabs ? tabs : nil }

    private func hideButton() -> FolioIconButton {
        FolioIconButton(symbol: "minus", tip: "Hide (⇧⎋)", target: self, action: #selector(hideTapped))
    }

    init(anchor: ToolAnchor) {
        self.anchor = anchor
        super.init(frame: .zero)
        switch anchor {
        case .left: usesWindowBackdrop = false   // Folio II: the navigation panel is its own island
        case .right: leftBorder = false
        case .bottom: topBorder = false
        }
        refreshRoastHeader()
        themeToken = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshRoastHeader() }
        }
        for v in [accessoryTop, header, content, accessoryBottom] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(titleLabel)
        if anchor != .left {
            let hide = hideButton()
            header.addSubview(hide)
            NSLayoutConstraint.activate([
                hide.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -10),
                hide.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            ])
        }
        NSLayoutConstraint.activate([
            accessoryTop.topAnchor.constraint(equalTo: topAnchor),
            accessoryTop.leadingAnchor.constraint(equalTo: leadingAnchor),
            accessoryTop.trailingAnchor.constraint(equalTo: trailingAnchor),
            header.topAnchor.constraint(equalTo: accessoryTop.bottomAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerHeight,
            titleLabel.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: anchor == .left ? 23 : 12),
            titleLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            content.topAnchor.constraint(equalTo: header.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.bottomAnchor.constraint(equalTo: accessoryBottom.topAnchor),
            accessoryBottom.leadingAnchor.constraint(equalTo: leadingAnchor),
            accessoryBottom.trailingAnchor.constraint(equalTo: trailingAnchor),
            accessoryBottom.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        for v in [accessoryTop, accessoryBottom] {
            let empty = v.heightAnchor.constraint(equalToConstant: 0)
            empty.priority = .defaultLow
            empty.isActive = true
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let themeToken { NotificationCenter.default.removeObserver(themeToken) } }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refreshRoastHeader() }

    /// The tool window's title: the heading face under a Roast theme (like the Project tree's), semibold UI font otherwise.
    private func refreshRoastHeader() {
        titleLabel.font = UI.Font.heading(anchor == .left ? 19 : 17)
        titleLabel.textColor = UI.text
        // At the bottom the title takes the place of the Terminal, Tests and Problems tabs: the same ground.
        if anchor == .bottom { header.fill = { $0.editor } }
    }

    /// Installs the project header above the title and the footer below the content (Folio II navigation panel).
    func setAccessories(top: NSView?, bottom: NSView?) {
        for (holder, view, insets) in [(accessoryTop, top, NSEdgeInsets(top: 12, left: 12, bottom: 6, right: 12)),
                                       (accessoryBottom, bottom, NSEdgeInsets(top: 6, left: 12, bottom: 10, right: 12))] {
            holder.subviews.forEach { $0.removeFromSuperview() }
            guard let view else { continue }
            view.translatesAutoresizingMaskIntoConstraints = false
            holder.addSubview(view)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: holder.topAnchor, constant: insets.top),
                view.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: insets.left),
                view.trailingAnchor.constraint(equalTo: holder.trailingAnchor, constant: -insets.right),
                view.bottomAnchor.constraint(equalTo: holder.bottomAnchor, constant: -insets.bottom),
            ])
        }
    }

    @objc private func hideTapped() { onHide?() }

    func show(_ tool: StatusBar.Tool, view: NSView) {
        self.tool = tool
        titleLabel.stringValue = tool.rawValue
        let own = Self.ownHeaderTools.contains(tool)
        header.isHidden = own
        showsTabs = anchor == .bottom && !own && Self.tabbedTools.contains(tool)
        if showsTabs, let i = Self.tabbedTools.firstIndex(of: tool) { tabs.select(i, notify: false) }
        for v in header.subviews { v.isHidden = (v is FolioTabStrip) != showsTabs }
        headerHeight.constant = own ? 0 : showsTabs ? FolioTool.tabHeaderHeight : (anchor == .left ? 36 : UI.Control.header)
        if view.superview !== content {
            content.subviews.forEach { $0.removeFromSuperview() }
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: content.topAnchor),
                view.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                view.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            ])
        }
    }

    func clear() {
        tool = nil
        content.subviews.forEach { $0.removeFromSuperview() }
    }
}

// MARK: - Structure tool window

/// Outline of the active file, displayed below the Project file list.
final class StructurePanel: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate {
    var onOpen: ((SymbolInfo) -> Void)?
    private let outline = NSOutlineView()
    private var roots: [Node] = []
    final class Node: NSObject { let sym: SymbolInfo; var children: [Node] = []; init(_ s: SymbolInfo) { sym = s } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        let col = NSTableColumn(identifier: .init("s"))
        outline.addTableColumn(col)
        outline.outlineTableColumn = col
        outline.headerView = nil
        outline.rowHeight = 24
        outline.style = .plain
        outline.backgroundColor = .clear
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(clicked)
        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
                                     scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor)])
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(symbols: [SymbolInfo]) {
        // Members are nested under the type whose range contains them (types first in source order).
        let sorted = symbols.sorted { $0.location.range.start < $1.location.range.start }
        var result: [Node] = []
        var currentType: Node?
        for s in sorted {
            let isType = [.class, .interface, .trait, .enum].contains(s.kind)
            let node = Node(s)
            if isType { result.append(node); currentType = node }
            else if let t = currentType, s.qualifiedName.hasPrefix(t.sym.qualifiedName) { t.children.append(node) }
            else { result.append(node) }
        }
        roots = result
        outline.reloadData()
        outline.expandItem(nil, expandChildren: true)
    }

    @objc private func clicked() {
        guard let n = outline.item(atRow: outline.clickedRow) as? Node else { return }
        onOpen?(n.sym)
    }

    func outlineView(_ o: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { (item as? Node)?.children.count ?? roots.count }
    func outlineView(_ o: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { (item as? Node)?.children[index] ?? roots[index] }
    func outlineView(_ o: NSOutlineView, isItemExpandable item: Any) -> Bool { !((item as? Node)?.children.isEmpty ?? true) }

    func outlineView(_ o: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let n = item as? Node else { return nil }
        // Folio II: an italic mono kind mark in the theme's inks, no filled badge.
        let t = ChromeTheme.current(for: o)
        let (letter, color): (String, NSColor) = {
            switch n.sym.kind {
            case .class: return ("C", t.accent)
            case .interface: return ("I", t.lagoon)
            case .trait: return ("T", t.tangerine)
            case .enum: return ("E", t.plum)
            case .method, .function: return ("fn", t.lagoon)
            case .property: return ("$", t.secondaryText)
            case .constant: return ("K", t.marigold)
            default: return ("•", t.mutedText)
            }
        }()
        let badge = NSTextField(labelWithString: letter)
        badge.font = NSFontManager.shared.convert(UI.Font.monoUI(11, .semibold), toHaveTrait: .italicFontMask)
        badge.alignment = .center
        badge.textColor = color
        let name = NSTextField(labelWithString: n.sym.name.trimmingCharacters(in: .whitespaces))
        name.font = UI.Font.ui(14)
        name.textColor = t.text
        name.lineBreakMode = .byTruncatingTail
        let v = NSTableCellView()
        for x in [badge, name] as [NSView] { x.translatesAutoresizingMaskIntoConstraints = false; v.addSubview(x) }
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 2), badge.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            badge.widthAnchor.constraint(equalToConstant: 18),
            name.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 6), name.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            name.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor, constant: -4),
        ])
        return v
    }

    func outlineView(_ o: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { FlatRowView() }
}


extension ProjectWindowController {
    @objc func showStructureTool(_ sender: Any?) {
        let expanded = visibleTool(at: .left) != .project || !fileTree.structureExpanded
        fileTree.setStructureExpanded(expanded)
        state.structureExpanded = expanded
        scheduleStateSave()
        if visibleTool(at: .left) == .project {
            refreshStructure()
        } else {
            showTool(.project)
        }
    }
    @objc func showFindTool(_ sender: Any?) { toggleTool(.find) }
    /// ⇧⌘F12: hide every tool window (maximise the editor), again to restore — like PhpStorm.
    @objc func hideActiveToolWindows(_ sender: Any?) {
        if leftTool == nil && rightTool == nil && activeTool == nil, let saved = savedToolLayout {
            saved.forEach { showTool($0) }
            savedToolLayout = nil
            return
        }
        savedToolLayout = [leftTool, rightTool, activeTool].compactMap { $0 }
        if leftTool != nil || visibleTool(at: .left) != nil { hideDock(.left) }
        for a in [ToolAnchor.right, .bottom] where visibleTool(at: a) != nil { hideDock(a) }
    }
}


