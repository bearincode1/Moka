import AppKit
import IDEmCore

/// Open sessions as closable tabs across the top of the conversation area (selected tab: accent outline and tint).
@MainActor final class SessionTabBar: ThemedView {
    struct Tab: Equatable {
        var id: UUID
        var title: String
        var profileID: String
        var symbol: String
        var working: Bool
        var needsYou: Bool
    }

    static let height: CGFloat = 44
    var onSelect: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?
    private let scroll = NSScrollView()
    private let stack = NSStackView()
    private(set) var tabs: [Tab] = []
    private(set) var selected: UUID?
    private var items: [UUID: TabItem] = [:]
    private var barHeight: NSLayoutConstraint!

    override init(frame: NSRect) {
        super.init(frame: frame)
        fill = { $0.editor }
        bottomBorder = true
        stack.orientation = .horizontal; stack.spacing = 6; stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        let doc = NSView(); doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        scroll.documentView = doc
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false; scroll.hasVerticalScroller = false
        scroll.horizontalScrollElasticity = .allowed; scroll.verticalScrollElasticity = .none
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        let clip = scroll.contentView
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8), scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            doc.leadingAnchor.constraint(equalTo: clip.leadingAnchor), doc.topAnchor.constraint(equalTo: clip.topAnchor),
            doc.heightAnchor.constraint(equalTo: clip.heightAnchor),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor), stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: doc.centerYAnchor),
        ])
        barHeight = heightAnchor.constraint(equalToConstant: 0)
        barHeight.isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(_ tabs: [Tab], selected: UUID?) {
        self.selected = selected
        barHeight.constant = tabs.isEmpty ? 0 : Self.height
        guard tabs != self.tabs || items.values.contains(where: { $0.isSelected != ($0.tab.id == selected) }) else { return }
        self.tabs = tabs
        for v in stack.arrangedSubviews { stack.removeArrangedSubview(v); v.removeFromSuperview() }
        var next: [UUID: TabItem] = [:]
        for t in tabs {
            let item = items[t.id] ?? TabItem()
            item.configure(t, selected: t.id == selected)
            item.onSelect = { [weak self] in self?.onSelect?(t.id) }
            item.onClose = { [weak self] in self?.onClose?(t.id) }
            next[t.id] = item
            stack.addArrangedSubview(item)
        }
        items = next
        isHidden = tabs.isEmpty
        barHeight.constant = tabs.isEmpty ? 0 : Self.height
        if let s = selected, let v = items[s] { scroll.contentView.scrollToVisible(v.frame) }
    }

    var titles: [String] { tabs.map(\.title) }
    func closeTab(at i: Int) { if tabs.indices.contains(i) { onClose?(tabs[i].id) } }
    func selectTab(at i: Int) { if tabs.indices.contains(i) { onSelect?(tabs[i].id) } }

    @MainActor final class TabItem: NSView {
        var onSelect: (() -> Void)?
        var onClose: (() -> Void)?
        private(set) var tab = Tab(id: UUID(), title: "", profileID: "", symbol: "", working: false, needsYou: false)
        private(set) var isSelected = false
        private let icon = NSImageView()
        private let label = oneLineLabel(size: 13)
        private let close = NSButton()
        private let spinner = NSProgressIndicator()
        private var hovering = false { didSet { refresh() } }
        private var tracking: NSTrackingArea?

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.cornerRadius = UI.Radius.medium
            translatesAutoresizingMaskIntoConstraints = false
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.symbolConfiguration = .init(pointSize: 13, weight: .regular)
            close.isBordered = false; close.imagePosition = .imageOnly
            close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close tab")?.withSymbolConfiguration(.init(pointSize: 9, weight: .semibold))
            close.target = self; close.action = #selector(closeTapped)
            close.translatesAutoresizingMaskIntoConstraints = false
            close.toolTip = "Close tab"
            spinner.style = .spinning; spinner.controlSize = .small; spinner.isDisplayedWhenStopped = false
            spinner.translatesAutoresizingMaskIntoConstraints = false
            label.setContentCompressionResistancePriority(.init(300), for: .horizontal)
            for v in [icon, label, close, spinner] as [NSView] { addSubview(v) }
            NSLayoutConstraint.activate([
                heightAnchor.constraint(equalToConstant: UI.Control.regular),
                icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10), icon.centerYAnchor.constraint(equalTo: centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 16), icon.heightAnchor.constraint(equalToConstant: 16),
                label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6), label.centerYAnchor.constraint(equalTo: centerYAnchor),
                label.widthAnchor.constraint(lessThanOrEqualToConstant: 190),
                spinner.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 6), spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
                spinner.widthAnchor.constraint(equalToConstant: 12), spinner.heightAnchor.constraint(equalToConstant: 12),
                close.leadingAnchor.constraint(equalTo: spinner.trailingAnchor, constant: 4), close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
                close.centerYAnchor.constraint(equalTo: centerYAnchor), close.widthAnchor.constraint(equalToConstant: 14), close.heightAnchor.constraint(equalToConstant: 14),
            ])
            let w = widthAnchor.constraint(greaterThanOrEqualToConstant: 110); w.priority = .init(200); w.isActive = true
        }
        required init?(coder: NSCoder) { fatalError() }

        func configure(_ t: Tab, selected: Bool) {
            tab = t; isSelected = selected
            label.stringValue = t.title
            icon.image = ProviderArtwork.image(profileID: t.profileID, symbol: t.symbol)
            toolTip = t.title
            if t.working { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
            spinner.isHidden = !t.working
            refresh()
        }

        private func refresh() {
            let c = ChromeTheme.current(for: self)
            layer?.backgroundColor = (isSelected ? c.accent.withAlphaComponent(c.isDark ? 0.16 : 0.10) : (hovering ? c.hover : .clear)).cgColor
            layer?.borderWidth = isSelected ? 1 : 0
            layer?.borderColor = c.accent.withAlphaComponent(0.8).cgColor
            label.textColor = isSelected ? c.text : c.secondaryText
            icon.contentTintColor = isSelected ? c.text : c.secondaryText
            close.contentTintColor = c.secondaryText
            close.isHidden = !(isSelected || hovering)
        }
        override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); refresh() }
        override func updateTrackingAreas() {
            if let tracking { removeTrackingArea(tracking) }
            tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
            addTrackingArea(tracking!)
        }
        override func mouseEntered(with event: NSEvent) { hovering = true }
        override func mouseExited(with event: NSEvent) { hovering = false }
        override func mouseDown(with event: NSEvent) { onSelect?() }
        @objc private func closeTapped() { onClose?() }
    }
}
