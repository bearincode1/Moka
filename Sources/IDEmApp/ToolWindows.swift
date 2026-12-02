import AppKit
import IDEmCore

// MARK: - Chrome theme (PhpStorm New UI colours)

/// Colours for the IDE chrome (panels, stripes, borders), matching PhpStorm's New UI "Dark" and "Light" themes.
struct ChromeTheme {
    let panel: NSColor        // tool windows, stripes, toolbar, status bar
    let editor: NSColor       // editor + tab strip
    let border: NSColor       // 1px separators
    let hover: NSColor
    let selected: NSColor     // selected stripe button / tab hover
    let treeSelection: NSColor
    let accent: NSColor
    let text: NSColor
    let secondaryText: NSColor

    static func hex(_ v: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
    }

    static let dark = ChromeTheme(panel: hex(0x2B2D30), editor: hex(0x1E1F22), border: hex(0x1E1F22), hover: hex(0x393B40),
                                  selected: hex(0x43454A), treeSelection: hex(0x2E436E), accent: hex(0x3574F0),
                                  text: hex(0xDFE1E5), secondaryText: hex(0x868A91))
    static let light = ChromeTheme(panel: hex(0xF7F8FA), editor: hex(0xFFFFFF), border: hex(0xEBECF0), hover: hex(0xEBECF0),
                                   selected: hex(0xDFE1E5), treeSelection: hex(0xD5E1FF), accent: hex(0x3574F0),
                                   text: hex(0x000000), secondaryText: hex(0x6C707E))

    static func current(for view: NSView? = nil) -> ChromeTheme {
        let app = view?.effectiveAppearance ?? NSApp.effectiveAppearance
        return app.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
    }

    /// Applies the user's theme choice (system / light / dark) to the whole app.
    @MainActor static func applyAppearanceSetting(_ setting: String) {
        switch setting {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: NSApp.appearance = nil
        }
    }
}

/// A plain view filled with a theme colour that follows light/dark changes.
class ThemedView: NSView {
    var fill: (ChromeTheme) -> NSColor = { $0.panel } { didSet { needsDisplay = true } }
    var bottomBorder = false, topBorder = false, rightBorder = false, leftBorder = false
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        fill(t).setFill(); bounds.fill()
        t.border.setFill()
        if bottomBorder { NSRect(x: 0, y: isFlipped ? bounds.maxY - 1 : 0, width: bounds.width, height: 1).fill() }
        if topBorder { NSRect(x: 0, y: isFlipped ? 0 : bounds.maxY - 1, width: bounds.width, height: 1).fill() }
        if rightBorder { NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height).fill() }
        if leftBorder { NSRect(x: 0, y: 0, width: 1, height: bounds.height).fill() }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

/// Split view with New UI 1px dividers.
final class ThemedSplitView: NSSplitView {
    override var dividerColor: NSColor { ChromeTheme.current(for: self).border }
    override var dividerThickness: CGFloat { 1 }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

// MARK: - Tool window identity

enum ToolAnchor { case left, bottom, right }

extension StatusBar.Tool {
    var anchor: ToolAnchor {
        switch self {
        case .project, .git, .review, .structure: return .left
        case .database: return .right
        default: return .bottom
        }
    }

    var symbol: String {
        switch self {
        case .project: return "folder"
        case .git: return "checkmark.circle"
        case .review: return "arrow.triangle.pull"
        case .structure: return "list.bullet.indent"
        case .terminal: return "apple.terminal"
        case .find: return "magnifyingglass"
        case .problems: return "exclamationmark.circle"
        case .tests: return "play.circle"
        case .debug: return "ladybug"
        case .database: return "cylinder"
        }
    }

    var shortcutHint: String {
        switch self {
        case .project: return "⌘1"
        case .git: return "⌘0"
        case .review: return "⌃⌘P"
        case .structure: return "⌘7"
        case .terminal: return "⌥F12"
        case .find: return "⌘3"
        case .problems: return "⌘6"
        case .tests: return "⌘4"
        case .debug: return "⌘5"
        case .database: return "⌘8"
        }
    }
}

// MARK: - Stripe (vertical icon bar on the window edge)

final class StripeButton: NSButton {
    let tool: StatusBar.Tool
    var isActiveTool = false { didSet { needsDisplay = true } }
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(tool: StatusBar.Tool) {
        self.tool = tool
        super.init(frame: NSRect(x: 0, y: 0, width: 30, height: 30))
        isBordered = false
        title = ""
        image = NSImage(systemSymbolName: tool.symbol, accessibilityDescription: tool.rawValue)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
        imagePosition = .imageOnly
        toolTip = "\(tool.rawValue)  \(tool.shortcutHint)"
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 30).isActive = true
        heightAnchor.constraint(equalToConstant: 30).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(tracking!)
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func draw(_ dirtyRect: NSRect) {
        let t = ChromeTheme.current(for: self)
        if isActiveTool || hovering {
            (isActiveTool ? t.selected : t.hover).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6).fill()
        }
        contentTintColor = isActiveTool ? t.text : t.secondaryText
        super.draw(dirtyRect)
    }
}

/// Vertical bar of tool-window buttons: top group (main tools) and bottom group (bottom-docked tools).
final class ToolStripe: ThemedView {
    var onToggle: ((StatusBar.Tool) -> Void)?
    private var buttons: [StatusBar.Tool: StripeButton] = [:]

    init(top: [StatusBar.Tool], bottom: [StatusBar.Tool], edge: NSRectEdge) {
        super.init(frame: .zero)
        if edge == .minX { rightBorder = true } else { leftBorder = true }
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
}

// MARK: - Dock (tool window frame with header)

final class ToolDock: ThemedView {
    var onHide: (() -> Void)?
    private let titleLabel = NSTextField(labelWithString: "")
    private let content = NSView()
    private(set) var tool: StatusBar.Tool?
    private let header = ThemedView()

    init(anchor: ToolAnchor) {
        super.init(frame: .zero)
        switch anchor {
        case .left: rightBorder = false
        case .right: leftBorder = false
        case .bottom: topBorder = false
        }
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        let hide = NSButton(image: NSImage(systemSymbolName: "minus", accessibilityDescription: "Hide")!.withSymbolConfiguration(.init(pointSize: 12, weight: .medium))!,
                            target: self, action: #selector(hideTapped))
        hide.isBordered = false
        hide.toolTip = "Hide (⇧⎋)"
        hide.contentTintColor = .secondaryLabelColor
        for v in [header, content] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        for v in [titleLabel, hide] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; header.addSubview(v) }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 34),
            titleLabel.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 12),
            titleLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            hide.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -10),
            hide.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            content.topAnchor.constraint(equalTo: header.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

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

/// Outline of the symbols in the active file (PhpStorm's Structure tool window, ⌘7).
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
        badge.font = .systemFont(ofSize: 10, weight: .bold)
        badge.alignment = .center
        badge.textColor = .white
        badge.wantsLayer = true
        badge.layer?.backgroundColor = color.cgColor
        badge.layer?.cornerRadius = 7
        let name = NSTextField(labelWithString: n.sym.name.trimmingCharacters(in: .whitespaces))
        name.font = .systemFont(ofSize: 13)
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

/// Row view with New UI selection colours (instead of the system accent highlight).
final class FlatRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let t = ChromeTheme.current(for: self)
        let focused = (window?.firstResponder as? NSView)?.isDescendant(of: superview ?? self) ?? false
        (focused ? t.treeSelection : t.selected).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 1), xRadius: 4, yRadius: 4).fill()
    }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

extension ProjectWindowController {
    @objc func showStructureTool(_ sender: Any?) { toggleTool(.structure) }
    @objc func showFindTool(_ sender: Any?) { toggleTool(.find) }
    /// ⇧⌘F12: hide every tool window (maximise the editor), again to restore — like PhpStorm.
    @objc func hideActiveToolWindows(_ sender: Any?) {
        if leftTool == nil && rightTool == nil && activeTool == nil, let saved = savedToolLayout {
            saved.forEach { showTool($0) }
            savedToolLayout = nil
            return
        }
        savedToolLayout = [leftTool, rightTool, activeTool].compactMap { $0 }
        for a in [ToolAnchor.left, .right, .bottom] where visibleTool(at: a) != nil { hideDock(a) }
    }
}
