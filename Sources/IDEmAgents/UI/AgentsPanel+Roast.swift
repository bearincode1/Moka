import AppKit
import IDEmCore

/// The views and layout constraints that differ between a Roast theme and every other theme. Both sets exist all the
/// time; `applyRoastChrome()` shows one and hides the other, so a theme flip never rebuilds the panel.
@MainActor final class AgentsRoastChrome {
    static let titles = ["Active", "Running", "Done", "All"]
    /// What today's New-session menu command (Code menu) is bound to.
    static let newSessionShortcut = "\u{2303}\u{21E7}\u{2318}N"

    var headerHeight: NSLayoutConstraint!
    let tabsHost = NSView()
    var tabsHeight: NSLayoutConstraint!
    let tabs = QuietSegmentedControl(titles: AgentsRoastChrome.titles)
    let bottomBar = ThemedView()
    var bottomHeight: NSLayoutConstraint!
    var newButton: RoastButton?
    var flowsQuiet: RoastButton?
    var flowsPlain: RoastButton?
    var plus: NSView?
    /// The counts label stops before the Flows toggle: before today's button, or before the roast one.
    var countsPlainTrailing: NSLayoutConstraint!
    var countsRoastTrailing: NSLayoutConstraint!
    let emptyStack = NSStackView()
    let emptyImage = NSImageView()
    let emptyTitle = NSTextField(labelWithString: RoastWording.emptyAgents)

    static let plainHeaderHeight: CGFloat = UI.Control.header
    static let roastHeaderHeight: CGFloat = 44
    static let roastTabsHeight: CGFloat = 44
    static let roastBottomHeight: CGFloat = 56
    /// The empty-state mark is drawn at this alpha over the panel: the enamel mixed 55/45 toward the panel colour.
    static let emptyImageAlpha: CGFloat = 0.55
}

extension AgentsPanel {
    // MARK: Build

    /// Creates the roast-only views and the containers every theme lays out through. Called once from `build()`.
    func buildRoastChrome() {
        let r = roast
        leftPane.addSubview(headerBox)
        leftPane.addSubview(tableScroll)
        r.headerHeight = headerBox.heightAnchor.constraint(equalToConstant: AgentsRoastChrome.plainHeaderHeight)

        // Tabs: today's bar and the quiet segmented control share one slot.
        r.tabsHost.translatesAutoresizingMaskIntoConstraints = false
        r.tabsHost.addSubview(filterBar)
        r.tabsHost.addSubview(r.tabs)
        r.tabs.onSelect = { [weak self] i in self?.filter = Filter(rawValue: i) ?? .active }
        r.tabs.setAccessibilityLabel("Session filter")
        r.tabsHeight = r.tabsHost.heightAnchor.constraint(equalToConstant: UI.Control.header)

        // Bottom bar: zero height (and hidden) outside the roasts.
        r.bottomBar.translatesAutoresizingMaskIntoConstraints = false
        r.bottomBar.fill = { $0.panel }
        r.bottomBar.isHidden = true
        let newButton = RoastButton(kind: .primary(shortcut: AgentsRoastChrome.newSessionShortcut), title: "New session", target: self, action: #selector(newSession))
        newButton.keyEquivalent = ""   // the shortcut is shown, not bound: Return must not start a session
        newButton.toolTip = "New Agent Session"
        newButton.leadingImage = IconCatalog.image(.portafilter, for: ThemeRegistry.shared.resolvedTheme(dark: true))
        newButton.translatesAutoresizingMaskIntoConstraints = false
        r.newButton = newButton
        r.bottomBar.addSubview(newButton)
        r.bottomHeight = r.bottomBar.heightAnchor.constraint(equalToConstant: 0)

        // The Flows toggle: quiet (filled) while flow sessions are listed, plain otherwise.
        for quiet in [true, false] {
            let b = RoastButton(kind: .text(quiet: quiet), title: "Flows", target: self, action: #selector(toggleFlowSessions))
            b.translatesAutoresizingMaskIntoConstraints = false
            b.isHidden = true
            headerBox.addSubview(b)
            NSLayoutConstraint.activate([b.trailingAnchor.constraint(equalTo: headerBox.trailingAnchor, constant: -12), b.centerYAnchor.constraint(equalTo: headerBox.centerYAnchor), b.heightAnchor.constraint(equalToConstant: 30)])
            if quiet { r.flowsQuiet = b } else { r.flowsPlain = b }
        }
        r.countsRoastTrailing = countsLabel.trailingAnchor.constraint(lessThanOrEqualTo: r.flowsQuiet!.leadingAnchor, constant: -6)

        // Empty state: the portafilter in faded print above "Nothing brewing".
        r.emptyImage.imageScaling = .scaleProportionallyUpOrDown
        r.emptyImage.alphaValue = AgentsRoastChrome.emptyImageAlpha
        r.emptyImage.setAccessibilityElement(false)
        r.emptyTitle.font = UI.Font.ui(13, .medium)
        r.emptyTitle.textColor = TX.secondary
        r.emptyTitle.alignment = .center
        r.emptyStack.orientation = .vertical
        r.emptyStack.alignment = .centerX
        r.emptyStack.spacing = 10
        r.emptyStack.addArrangedSubview(r.emptyImage)
        r.emptyStack.addArrangedSubview(r.emptyTitle)
        r.emptyStack.translatesAutoresizingMaskIntoConstraints = false
        r.emptyStack.isHidden = true

        for v in [r.tabsHost, r.bottomBar, r.emptyStack] as [NSView] { leftPane.addSubview(v) }
        r.tabs.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            r.tabsHost.leadingAnchor.constraint(equalTo: leftPane.leadingAnchor), r.tabsHost.trailingAnchor.constraint(equalTo: leftPane.trailingAnchor),
            r.tabsHost.topAnchor.constraint(equalTo: headerBox.bottomAnchor), r.tabsHeight,
            filterBar.leadingAnchor.constraint(equalTo: r.tabsHost.leadingAnchor), filterBar.trailingAnchor.constraint(equalTo: r.tabsHost.trailingAnchor),
            filterBar.topAnchor.constraint(equalTo: r.tabsHost.topAnchor), filterBar.bottomAnchor.constraint(equalTo: r.tabsHost.bottomAnchor),
            r.tabs.leadingAnchor.constraint(equalTo: r.tabsHost.leadingAnchor, constant: 12), r.tabs.trailingAnchor.constraint(equalTo: r.tabsHost.trailingAnchor, constant: -12),
            r.tabs.centerYAnchor.constraint(equalTo: r.tabsHost.centerYAnchor), r.tabs.heightAnchor.constraint(equalToConstant: QuietSegmentedControl.height),
            r.bottomBar.leadingAnchor.constraint(equalTo: leftPane.leadingAnchor), r.bottomBar.trailingAnchor.constraint(equalTo: leftPane.trailingAnchor),
            r.bottomBar.bottomAnchor.constraint(equalTo: leftPane.bottomAnchor), r.bottomHeight,
            newButton.leadingAnchor.constraint(equalTo: r.bottomBar.leadingAnchor, constant: 12), newButton.trailingAnchor.constraint(equalTo: r.bottomBar.trailingAnchor, constant: -12),
            newButton.centerYAnchor.constraint(equalTo: r.bottomBar.centerYAnchor), newButton.heightAnchor.constraint(equalToConstant: 30),
            r.emptyImage.widthAnchor.constraint(equalToConstant: 32), r.emptyImage.heightAnchor.constraint(equalToConstant: 32),
            r.emptyStack.centerXAnchor.constraint(equalTo: tableScroll.centerXAnchor), r.emptyStack.centerYAnchor.constraint(equalTo: tableScroll.centerYAnchor),
            r.emptyStack.widthAnchor.constraint(lessThanOrEqualTo: tableScroll.widthAnchor, constant: -24),
        ])
    }

    // MARK: Style

    /// Shows the roast chrome under a Roast theme and today's chrome otherwise. The selected tab is `filter`, which both
    /// controls mirror.
    func applyRoastChrome() {
        let isRoast = IconCatalog.isRoast(for: table)
        let r = roast
        titleLabel.font = isRoast ? UI.Font.heading(19) : .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = isRoast ? TX.text : .labelColor
        countsLabel.font = isRoast ? UI.Font.monoUI(11) : .systemFont(ofSize: 11)
        countsLabel.textColor = isRoast ? TX.secondary : .secondaryLabelColor
        r.countsPlainTrailing.isActive = !isRoast
        r.countsRoastTrailing.isActive = isRoast
        r.headerHeight.constant = isRoast ? AgentsRoastChrome.roastHeaderHeight : AgentsRoastChrome.plainHeaderHeight
        r.tabsHeight.constant = isRoast ? AgentsRoastChrome.roastTabsHeight : UI.Control.header
        filterBar.isHidden = isRoast
        r.tabs.isHidden = !isRoast
        filterBar.select(filter.rawValue, notify: false)
        r.tabs.select(filter.rawValue, notify: false)
        r.bottomBar.isHidden = !isRoast
        r.bottomHeight.constant = isRoast ? AgentsRoastChrome.roastBottomHeight : 0
        r.plus?.isHidden = isRoast   // new session moves to the bottom bar
        flowsButton.isHidden = isRoast
        applyRoastFlowToggle()
        refreshRoastEmptyImage()
        updateEmptyState(isEmpty: listIsEmpty)
        needsLayout = true
    }

    /// The enamel image follows light/dark within a roast too, so it is refreshed on every appearance change.
    func refreshRoastEmptyImage() {
        guard IconCatalog.isRoast(for: table) else { return }
        let img = IconCatalog.image(.portafilter, fallbackSymbol: "cup.and.saucer", for: table, pointSize: 32)
        img?.size = NSSize(width: 32, height: 32)
        roast.emptyImage.image = img
        if let leading = roast.newButton {
            let dark = table.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            leading.leadingImage = IconCatalog.image(.portafilter, for: ThemeRegistry.shared.resolvedTheme(dark: dark))
        }
    }

    func applyRoastFlowToggle() {
        let isRoast = IconCatalog.isRoast(for: table)
        let tip = showsFlowSessions ? "Hide sessions started by flows" : "Show sessions started by flows"
        roast.flowsQuiet?.isHidden = !(isRoast && showsFlowSessions)
        roast.flowsPlain?.isHidden = !(isRoast && !showsFlowSessions)
        roast.flowsQuiet?.toolTip = tip
        roast.flowsPlain?.toolTip = tip
    }

    func updateEmptyState(isEmpty: Bool) {
        let isRoast = IconCatalog.isRoast(for: table)
        emptyLabel.isHidden = !isEmpty || isRoast
        roast.emptyStack.isHidden = !isEmpty || !isRoast
    }

    /// Section and status headers under a roast: sentence case, `ui(12, .medium)`, secondary text, a mono count.
    func roastHeader(_ title: String, count: Int) -> NSAttributedString {
        let s = NSMutableAttributedString(string: title, attributes: [.font: UI.Font.ui(12, .medium), .foregroundColor: TX.secondary])
        s.append(NSAttributedString(string: "  \(count)", attributes: [.font: UI.Font.monoUI(11), .foregroundColor: TX.secondary]))
        return s
    }

    /// The project row's new-session button under a roast: the portafilter icon button.
    func roastProjectPlus() -> NSButton {
        let b = RoastButton(kind: .icon(.portafilter, fallbackSymbol: "plus.circle"), title: "", target: self, action: #selector(newSession))
        b.toolTip = "New Agent Session"
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }

    // MARK: Test accessors

    var quietTabsForTesting: QuietSegmentedControl { roast.tabs }
    var flatTabsForTesting: FlatTabBar { filterBar }
    var bottomBarForTesting: NSView { roast.bottomBar }
    var newSessionButtonForTesting: RoastButton? { roast.newButton }
    var titleFontForTesting: NSFont { titleLabel.font ?? .systemFont(ofSize: 13) }
    var headerPlusForTesting: NSView { roast.plus ?? NSView() }
    var visibleFlowsButtonForTesting: NSView? { [flowsButton, roast.flowsQuiet, roast.flowsPlain].compactMap { $0 }.first { !$0.isHidden } }
    var emptyTitleForTesting: String { roast.emptyTitle.stringValue }
    var roastEmptyHiddenForTesting: Bool { roast.emptyStack.isHidden }
    var plainEmptyHiddenForTesting: Bool { emptyLabel.isHidden }
    var plainEmptyTextForTesting: String { emptyLabel.stringValue }
    var roastEmptyFontForTesting: NSFont? { roast.emptyTitle.font }
    var roastEmptyImageSizeForTesting: NSSize? { roast.emptyImage.image?.size }
    var roastEmptyImageAlphaForTesting: CGFloat { roast.emptyImage.alphaValue }
}
