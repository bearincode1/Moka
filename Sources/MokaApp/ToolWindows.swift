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

    var shortcutHint: String {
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
        case .taskManager: return "⌃⌥T"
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
    /// Whether the icon currently shown is the enamel one (drawing then skips the tint).
    private var showsEnamel = false

    /// The hit area is 34x34 when the button is created while a Roast theme is active (and stays so until rebuilt),
    /// otherwise 30 wide as before.
    init(tool: StatusBar.Tool) {
        self.tool = tool
        let roast = IconCatalog.isRoast(for: NSView())
        super.init(frame: NSRect(x: 0, y: 0, width: roast ? 34 : 30, height: roast ? 34 : 30))
        isBordered = false
        title = ""
        imagePosition = .imageOnly
        toolTip = "\(tool.rawValue)  \(tool.shortcutHint)"
        setAccessibilityLabel(tool.rawValue)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: roast ? 34 : 30).isActive = true
        heightAnchor.constraint(equalToConstant: roast ? 34 : UI.Control.regular).isActive = true
        refreshImage()
        themeObserver = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshImage() }
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) } }

    /// Sets the enamel icon under a Roast theme, else today's SF Symbol (15 pt, regular).
    func refreshImage() {
        let enamel = IconCatalog.isRoast(for: self)
        showsEnamel = enamel
        let img = IconCatalog.image(tool.icon, fallbackSymbol: tool.symbol, for: self, pointSize: 15)
        if enamel { img?.isTemplate = false }
        image = img
        if enamel { contentTintColor = nil }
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

    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        let enamel = IconCatalog.isRoast(for: self)
        if enamel != showsEnamel { refreshImage() }
        if enamel {
            if isActiveTool || hovering {
                let r = bounds.insetBy(dx: 0.5, dy: 0.5)
                let path = NSBezierPath(roundedRect: r, xRadius: 12, yRadius: 12)
                (isActiveTool ? t.selected : t.fill).setFill()
                path.fill()
                if isActiveTool { t.rim.setStroke(); path.lineWidth = 1; path.stroke() }
            }
            contentTintColor = nil
        } else {
            if isActiveTool || hovering {
                (isActiveTool ? t.selected : t.hover).setFill()
                NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: UI.Radius.medium, yRadius: UI.Radius.medium).fill()
            }
            contentTintColor = isActiveTool ? t.text : t.secondaryText
        }
        super.draw(dirtyRect)
        if badge > 0 {
            let text = badge > 9 ? "9+" : "\(badge)"
            let attrs: [NSAttributedString.Key: Any] = [.font: UI.Font.ui(UI.Font.caption, .bold), .foregroundColor: NSColor.white]
            let size = (text as NSString).size(withAttributes: attrs)
            let w = max(13, size.width + 7)
            let r = NSRect(x: bounds.maxX - w - 1, y: bounds.maxY - 14, width: w, height: 13)
            (enamel ? t.enamel(.poppy) : UI.Status.danger).setFill()
            NSBezierPath(roundedRect: r, xRadius: UI.Radius.medium, yRadius: UI.Radius.medium).fill()
            (text as NSString).draw(at: NSPoint(x: r.midX - size.width / 2, y: r.midY - size.height / 2), withAttributes: attrs)
        }
    }
}

/// Vertical bar of tool-window buttons: top group (main tools) and bottom group (bottom-docked tools).
final class ToolStripe: ThemedView {
    var onToggle: ((StatusBar.Tool) -> Void)?
    private var buttons: [StatusBar.Tool: StripeButton] = [:]
    /// The tools of the top group, in order.
    let topTools: [StatusBar.Tool]

    init(top: [StatusBar.Tool], bottom: [StatusBar.Tool], edge: NSRectEdge) {
        topTools = top
        super.init(frame: .zero)
        if edge == .minX { usesWindowBackdrop = true } else { leftBorder = true }
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 40).isActive = true
        let topStack = NSStackView(), bottomStack = NSStackView()
        for (stack, tools) in [(topStack, top), (bottomStack, bottom)] {
            stack.orientation = .vertical
            stack.spacing = 4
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
            topStack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            topStack.centerXAnchor.constraint(equalTo: centerXAnchor),
            bottomStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            bottomStack.centerXAnchor.constraint(equalTo: centerXAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func tapped(_ sender: StripeButton) { onToggle?(sender.tool) }

    func setActive(_ active: Set<StatusBar.Tool>) {
        for (t, b) in buttons { b.isActiveTool = active.contains(t) }
    }

    func setHidden(_ tool: StatusBar.Tool, _ hidden: Bool) { buttons[tool]?.isHidden = hidden }
    func isToolHidden(_ tool: StatusBar.Tool) -> Bool { buttons[tool]?.isHidden ?? true }
    func setBadge(_ tool: StatusBar.Tool, _ n: Int) { buttons[tool]?.badge = n }
    func badge(_ tool: StatusBar.Tool) -> Int { buttons[tool]?.badge ?? 0 }
}

// MARK: - Dock (tool window frame with header)

final class ToolDock: ThemedView {
    var onHide: (() -> Void)?
    private let titleLabel = NSTextField(labelWithString: "")
    private let content = NSView()
    private(set) var tool: StatusBar.Tool?
    private let header = ThemedView()
    private var themeToken: NSObjectProtocol?
    var titleFontForTesting: NSFont { titleLabel.font ?? UI.Font.ui(UI.Font.base) }

    init(anchor: ToolAnchor) {
        super.init(frame: .zero)
        switch anchor {
        case .left: usesWindowBackdrop = true
        case .right: leftBorder = false
        case .bottom: topBorder = false
        }
        refreshRoastHeader()
        themeToken = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshRoastHeader() }
        }
        for v in [header, content] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(titleLabel)
        if anchor != .left {
            let image = NSImage(systemSymbolName: "minus", accessibilityDescription: "Hide")!
                .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))!
            let hide = NSButton(image: image, target: self, action: #selector(hideTapped))
            hide.isBordered = false
            hide.toolTip = "Hide (⇧⎋)"
            hide.contentTintColor = .secondaryLabelColor
            hide.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(hide)
            NSLayoutConstraint.activate([
                hide.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -10),
                hide.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            ])
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: UI.Control.header),
            titleLabel.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 12),
            titleLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            content.topAnchor.constraint(equalTo: header.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let themeToken { NotificationCenter.default.removeObserver(themeToken) } }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refreshRoastHeader() }

    /// The tool window's title: the heading face under a Roast theme (like the Project tree's), semibold UI font otherwise.
    private func refreshRoastHeader() {
        let roast = IconCatalog.isRoast(for: self)
        titleLabel.font = roast ? UI.Font.heading(17) : UI.Font.ui(UI.Font.base, .semibold)
        titleLabel.textColor = roast ? ChromeTheme.current(for: self).text : .labelColor
    }

    @objc private func hideTapped() { onHide?() }

    func show(_ tool: StatusBar.Tool, view: NSView) {
        self.tool = tool
        titleLabel.stringValue = tool.rawValue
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
        let (letter, color): (String, NSColor) = {
            switch n.sym.kind {
            case .class: return ("C", ChromeTheme.hex(0x3574F0))
            case .interface: return ("I", ChromeTheme.hex(0x5FB865))
            case .trait: return ("T", ChromeTheme.hex(0xE5A04C))
            case .enum: return ("E", ChromeTheme.hex(0x9B73E0))
            case .method, .function: return ("m", ChromeTheme.hex(0xE5534B))
            case .property: return ("f", ChromeTheme.hex(0xE5A04C))
            case .constant: return ("c", ChromeTheme.hex(0x9B73E0))
            default: return ("•", .secondaryLabelColor)
            }
        }()
        let badge = NSTextField(labelWithString: letter)
        badge.font = UI.Font.ui(UI.Font.caption, .bold)
        badge.alignment = .center
        badge.textColor = .white
        badge.wantsLayer = true
        badge.layer?.backgroundColor = color.cgColor
        badge.layer?.cornerRadius = UI.Radius.medium
        let name = NSTextField(labelWithString: n.sym.name.trimmingCharacters(in: .whitespaces))
        name.font = UI.Font.ui(UI.Font.base)
        name.lineBreakMode = .byTruncatingTail
        let v = NSTableCellView()
        for x in [badge, name] as [NSView] { x.translatesAutoresizingMaskIntoConstraints = false; v.addSubview(x) }
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 2), badge.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            badge.widthAnchor.constraint(equalToConstant: 14), badge.heightAnchor.constraint(equalToConstant: 14),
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


