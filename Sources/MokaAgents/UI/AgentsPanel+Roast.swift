import AppKit
import MokaCore

/// The views and layout constraints that differ between a Roast theme and every other theme. Both sets exist all the
/// time; `applyRoastChrome()` shows one and hides the other, so a theme flip never rebuilds the panel.
@MainActor final class AgentsRoastChrome {
    /// What today's New-session menu command (Code menu) is bound to.
    static let newSessionShortcut = "\u{2303}\u{21E7}\u{2318}N"

    var headerHeight: NSLayoutConstraint!
    /// The Recent / History switch and the sources filter, under the header (both themes).
    let tabsHost = NSView()
    var tabsHeight: NSLayoutConstraint!
    /// The search field, on a row of its own under the switch.
    let searchHost = NSView()
    var searchHeight: NSLayoutConstraint!
    let bottomBar = ThemedView()
    var bottomHeight: NSLayoutConstraint!
    var newButton: RoastButton?
    /// The sources filter under a roast.
    var sources: RoastButton?
    var plus: NSView?
    /// The counts label stops before the sources filter: before today's button, or before the roast one.
    var countsPlainTrailing: NSLayoutConstraint!
    var countsRoastTrailing: NSLayoutConstraint!
    let emptyStack = NSStackView()
    let emptyImage = NSImageView()
    let emptyTitle = NSTextField(labelWithString: RoastWording.emptyAgents)

    static let plainHeaderHeight: CGFloat = UI.Control.header
    static let roastHeaderHeight: CGFloat = 44
    static let roastTabsHeight: CGFloat = 40
    static let roastSearchHeight: CGFloat = 36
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

        // The filter row (Recent / History, then the sources filter) and the search row under it: every theme.
        r.tabsHost.translatesAutoresizingMaskIntoConstraints = false
        listModeControl.translatesAutoresizingMaskIntoConstraints = false
        sourcesButton.translatesAutoresizingMaskIntoConstraints = false
        r.tabsHost.addSubview(listModeControl)
        r.tabsHost.addSubview(sourcesButton)
        r.tabsHeight = r.tabsHost.heightAnchor.constraint(equalToConstant: UI.Control.header)
        r.searchHost.translatesAutoresizingMaskIntoConstraints = false
        r.searchHost.addSubview(searchField)
        searchField.setAccessibilityLabel("Search sessions")
        r.searchHeight = r.searchHost.heightAnchor.constraint(equalToConstant: UI.Control.header)

        // Bottom bar: zero height (and hidden) outside the roasts.
        r.bottomBar.translatesAutoresizingMaskIntoConstraints = false
        r.bottomBar.fill = { $0.panel }
        r.bottomBar.isHidden = true
        let newButton = RoastButton(kind: .primary(shortcut: AgentsRoastChrome.newSessionShortcut), title: "New Session", target: self, action: #selector(newSession))
        newButton.keyEquivalent = ""   // the shortcut is shown, not bound: Return must not start a session
        newButton.toolTip = "New Agent Session"
        newButton.leadingImage = IconCatalog.image(.newSession, for: ThemeRegistry.shared.resolvedTheme(dark: true))
        newButton.translatesAutoresizingMaskIntoConstraints = false
        r.newButton = newButton
        r.bottomBar.addSubview(newButton)
        r.bottomHeight = r.bottomBar.heightAnchor.constraint(equalToConstant: 0)

        // The sources filter under a roast: a plain text button that opens the same menu.
        let src = RoastButton(kind: .text(quiet: false), title: Self.sourcesTitle(sources), target: self, action: #selector(showSourcesMenu(_:)))
        src.translatesAutoresizingMaskIntoConstraints = false
        src.isHidden = true
        src.toolTip = "Which sessions to list"
        src.showsMenuArrow = true
        r.tabsHost.addSubview(src)
        NSLayoutConstraint.activate([src.trailingAnchor.constraint(equalTo: r.tabsHost.trailingAnchor, constant: -12), src.centerYAnchor.constraint(equalTo: r.tabsHost.centerYAnchor), src.heightAnchor.constraint(equalToConstant: 30)])
        r.sources = src
        r.countsRoastTrailing = countsLabel.trailingAnchor.constraint(lessThanOrEqualTo: headerBox.trailingAnchor, constant: -12)

        // Empty state: two coffee beans in faded print above "Nothing brewing".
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

        for v in [r.tabsHost, r.searchHost, r.bottomBar, r.emptyStack] as [NSView] { leftPane.addSubview(v) }
        NSLayoutConstraint.activate([
            r.tabsHost.leadingAnchor.constraint(equalTo: leftPane.leadingAnchor), r.tabsHost.trailingAnchor.constraint(equalTo: leftPane.trailingAnchor),
            r.tabsHost.topAnchor.constraint(equalTo: headerBox.bottomAnchor), r.tabsHeight,
            listModeControl.leadingAnchor.constraint(equalTo: r.tabsHost.leadingAnchor, constant: 12), listModeControl.centerYAnchor.constraint(equalTo: r.tabsHost.centerYAnchor),
            sourcesButton.trailingAnchor.constraint(equalTo: r.tabsHost.trailingAnchor, constant: -12), sourcesButton.centerYAnchor.constraint(equalTo: r.tabsHost.centerYAnchor),
            sourcesButton.leadingAnchor.constraint(greaterThanOrEqualTo: listModeControl.trailingAnchor, constant: 8),
            src.leadingAnchor.constraint(greaterThanOrEqualTo: listModeControl.trailingAnchor, constant: 8),
            r.searchHost.leadingAnchor.constraint(equalTo: leftPane.leadingAnchor), r.searchHost.trailingAnchor.constraint(equalTo: leftPane.trailingAnchor),
            r.searchHost.topAnchor.constraint(equalTo: r.tabsHost.bottomAnchor), r.searchHeight,
            searchField.leadingAnchor.constraint(equalTo: r.searchHost.leadingAnchor, constant: 12), searchField.trailingAnchor.constraint(equalTo: r.searchHost.trailingAnchor, constant: -12),
            searchField.centerYAnchor.constraint(equalTo: r.searchHost.centerYAnchor),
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

    /// Styles the Folio chrome: heading title, mono counts, segmented tabs, search and the New session bottom bar.
    func applyRoastChrome() {
        let r = roast
        titleLabel.font = UI.Font.heading(19)
        titleLabel.textColor = TX.text
        countsLabel.font = UI.Font.monoUI(11)
        countsLabel.textColor = TX.secondary
        r.countsPlainTrailing.isActive = false
        r.countsRoastTrailing.isActive = true
        // The header holds only the title and the counts; with the title in the dock it goes away.
        let collapse = !showsTitle
        r.headerHeight.constant = collapse ? 0 : AgentsRoastChrome.roastHeaderHeight
        countsLabel.isHidden = collapse
        r.tabsHeight.constant = AgentsRoastChrome.roastTabsHeight
        r.searchHeight.constant = AgentsRoastChrome.roastSearchHeight
        r.bottomBar.isHidden = false
        r.bottomHeight.constant = AgentsRoastChrome.roastBottomHeight
        r.plus?.isHidden = true   // new session lives in the bottom bar
        sourcesButton.isHidden = true   // the text-button filter (`roast.sources`) replaces it
        applyRoastSourcesTitle()
        refreshRoastEmptyImage()
        updateEmptyState(isEmpty: listIsEmpty)
        needsLayout = true
    }

    /// The enamel image follows light/dark within a roast too, so it is refreshed on every appearance change.
    func refreshRoastEmptyImage() {
        let img = IconCatalog.image(.beans, fallbackSymbol: "cup.and.saucer", for: table, pointSize: 32)
        img?.size = NSSize(width: 32, height: 32)
        roast.emptyImage.image = img
        if let leading = roast.newButton {
            let dark = table.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            leading.leadingImage = IconCatalog.image(.newSession, for: ThemeRegistry.shared.resolvedTheme(dark: dark))
        }
    }

    func applyRoastSourcesTitle() {
        roast.sources?.title = Self.sourcesTitle(sources)
        roast.sources?.isHidden = conversationsOnly   // no outside scanner: nothing to filter by
    }

    func updateEmptyState(isEmpty: Bool) {
        emptyLabel.isHidden = true
        roast.emptyStack.isHidden = !isEmpty
    }

    /// Section and status headers under a roast: sentence case, `ui(12, .medium)`, secondary text, a mono count.
    func roastHeader(_ title: String, count: Int) -> NSAttributedString {
        let s = NSMutableAttributedString(string: title, attributes: [.font: UI.Font.ui(12, .medium), .foregroundColor: TX.secondary])
        s.append(NSAttributedString(string: "  \(count)", attributes: [.font: UI.Font.monoUI(11), .foregroundColor: TX.secondary]))
        return s
    }

    // MARK: Test accessors

    var searchFieldForTesting: NSSearchField { searchField }
    var bottomBarForTesting: NSView { roast.bottomBar }
    var newSessionButtonForTesting: RoastButton? { roast.newButton }
    var titleFontForTesting: NSFont { titleLabel.font ?? UI.Font.ui(13) }
    var headerPlusForTesting: NSView { roast.plus ?? NSView() }
    var visibleSourcesButtonForTesting: NSView? { [sourcesButton, roast.sources].compactMap { $0 }.first { !$0.isHidden } }
    var emptyTitleForTesting: String { roast.emptyTitle.stringValue }
    var roastEmptyHiddenForTesting: Bool { roast.emptyStack.isHidden }
    var plainEmptyHiddenForTesting: Bool { emptyLabel.isHidden }
    var plainEmptyTextForTesting: String { emptyLabel.stringValue }
    var roastEmptyFontForTesting: NSFont? { roast.emptyTitle.font }
    var roastEmptyImageSizeForTesting: NSSize? { roast.emptyImage.image?.size }
    var roastEmptyImageAlphaForTesting: CGFloat { roast.emptyImage.alphaValue }
}
