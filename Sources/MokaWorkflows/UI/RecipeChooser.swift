import AppKit
import MokaCodeReview
import MokaCore

/// "Start Workflow…" from a task: a popover listing the effective recipes (one per name, in the sidebar's order) with
/// their description and where they come from. An invalid recipe is listed disabled, with its error. Choosing a recipe
/// closes the popover and calls `onChoose`.
@MainActor public final class RecipeChooser: NSObject {
    struct Row: Equatable {
        let id: String
        let name: String
        /// The recipe's description, or the error of an invalid recipe.
        let detail: String
        /// "Project", "User" or "Built-in".
        let source: String
        let enabled: Bool
    }

    public var onChoose: ((RecipeEntry) -> Void)?
    private let entries: [RecipeEntry]
    private let popover = NSPopover()

    public init(recipes: [RecipeEntry]) {
        entries = recipes.filter { !$0.isShadowed }
        super.init()
        let controller = NSViewController()
        controller.view = makeContent()
        popover.contentViewController = controller
        popover.behavior = .transient
    }

    var rows: [Row] { entries.map(Self.row) }

    static func row(_ entry: RecipeEntry) -> Row {
        let detail = entry.recipe == nil ? (entry.error ?? "The recipe could not be loaded")
            : (entry.recipe?.description ?? "")
        return Row(id: entry.id, name: entry.name, detail: detail, source: WorkflowStyle.scopeTitle(entry.scope),
                   enabled: entry.recipe != nil)
    }

    /// Chooses the recipe with entry id `id`; ignored for an invalid recipe.
    func choose(_ id: String) {
        guard let entry = entries.first(where: { $0.id == id }), entry.recipe != nil else { return }
        if popover.isShown { popover.performClose(nil) }
        onChoose?(entry)
    }

    /// Shows the chooser beside `rect` of `view` (it must be in a window).
    public func show(relativeTo rect: NSRect, of view: NSView, edge: NSRectEdge) {
        guard view.window != nil else { return }
        anchor = view
        popover.show(relativeTo: rect, of: view, preferredEdge: edge)
    }

    /// The view the chooser was shown beside (tests).
    private(set) weak var anchor: NSView?

    public func close() { if popover.isShown { popover.close() } }

    // MARK: UI

    private func makeContent() -> NSView {
        let root = ThemedView()
        root.fill = { $0.panel }
        let heading = lineLabel("Start Workflow", font: WF.roast ? UI.Font.heading(17) : RV.sans(UI.Font.base, .semibold), color: RV.text)
        let list = NSStackView(views: rows.map { row in
            let view = RecipeChooserRow(row)
            view.onClick = { [weak self] in self?.choose(row.id) }
            return view
        })
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 2
        list.translatesAutoresizingMaskIntoConstraints = false
        for v in list.arrangedSubviews { v.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true }

        let scroll = FlatScrollView()
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(list)
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        heading.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(heading)
        root.addSubview(scroll)
        let listHeight = list.fittingSize.height
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 380),
            heading.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            heading.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            scroll.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 6),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -6),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8),
            scroll.heightAnchor.constraint(equalToConstant: min(420, max(40, listHeight))),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            list.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            list.topAnchor.constraint(equalTo: document.topAnchor),
            list.bottomAnchor.constraint(equalTo: document.bottomAnchor),
        ])
        return root
    }
}

/// One recipe: `name  source` above its description (or its error, in red); highlighted under the mouse when enabled.
@MainActor private final class RecipeChooserRow: NSView {
    var onClick: (() -> Void)?
    private let enabled: Bool
    private var hovering = false { didSet { needsDisplay = true } }

    init(_ row: RecipeChooser.Row) {
        enabled = row.enabled
        super.init(frame: .zero)
        let name = lineLabel(row.name, font: RV.sans(UI.Font.base, .medium), color: row.enabled ? RV.text : RV.dim)
        let source = lineLabel(row.source, font: RV.sans(UI.Font.caption), color: RV.secondary)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let top = NSStackView(views: [name, spacer, source])
        top.orientation = .horizontal
        var views: [NSView] = [top]
        if !row.detail.isEmpty {
            views.append(WrapLabel((row.enabled ? "" : "✗ ") + row.detail, font: RV.sans(UI.Font.body),
                                   color: row.enabled ? RV.secondary : RV.red))
        }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            top.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        for v in views.dropFirst() { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        toolTip = row.enabled ? nil : row.detail
        setAccessibilityRole(.button)
        setAccessibilityLabel(row.name)
        setAccessibilityEnabled(row.enabled)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self))
    }

    /// The whole row takes the click, not its labels.
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
    override func mouseDown(with event: NSEvent) {}
    override func mouseEntered(with event: NSEvent) { hovering = enabled }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseUp(with event: NSEvent) {
        guard enabled, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onClick?()
    }
    override func accessibilityPerformPress() -> Bool {
        guard enabled else { return false }
        onClick?()
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard hovering else { return }
        RV.hover.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
    }
}
