import AppKit
import IDEmCore
import IDEmCodeReview

/// The views that differ between a Roast theme and every other theme. Both sets exist all the time and
/// `applyRoastHeader()` shows one and hides the other, so a theme flip never rebuilds the panel.
@MainActor final class FlowsRoastChrome {
    /// Roast twins of the header action buttons, per title: `[primary, quiet]`.
    var actions: [String: (primary: RoastButton, quiet: RoastButton)] = [:]
    var newFlow: RoastButton?
    var openSession: RoastButton?
    var askCoder: RoastButton?
    let tabsHost = NSView()
    let tabs = QuietSegmentedControl(titles: ["Spec", "Code", "Review", "Activity"])
    var tabsHeight: NSLayoutConstraint!
    /// What the flow's state asks for, independent of which look is showing.
    var wantedActions: [String: Bool] = [:]
    var finishPrimary = false
    var wantsOpenSession = false
    var wantsAsk = false

    static let roastTabsHeight: CGFloat = 44
}

extension FlowsPanel {
    static let actionTitles = ["Continue", "Resume", "Stop", "Finish…"]

    private func roastButton(_ title: String, primary: Bool, _ sel: Selector) -> RoastButton {
        let b = RoastButton(kind: primary ? .primary(shortcut: nil) : .text(quiet: true), title: title, target: self, action: sel)
        b.translatesAutoresizingMaskIntoConstraints = false
        b.heightAnchor.constraint(equalToConstant: 30).isActive = true
        b.isHidden = true
        return b
    }

    /// Creates the roast twins of the header buttons. Called once from `build()` before the rows are assembled.
    func buildRoastButtons() {
        let r = roast
        let sels: [String: Selector] = ["Continue": #selector(continueTapped), "Resume": #selector(resumeTapped),
                                        "Stop": #selector(stopTapped), "Finish…": #selector(finishTapped)]
        for t in Self.actionTitles {
            r.actions[t] = (roastButton(t, primary: true, sels[t]!), roastButton(t, primary: false, sels[t]!))
        }
        r.newFlow = roastButton("+ New Flow", primary: false, #selector(newFlowTapped))
        r.openSession = roastButton("Open Session", primary: false, #selector(noticeTapped))
        r.askCoder = roastButton("Ask the Coder…", primary: false, #selector(askCoderTapped))
        r.tabs.onSelect = { [weak self] i in self?.tab = i; self?.tabs.select(i, notify: false); self?.showTabContent() }
        r.tabs.setAccessibilityLabel("Flow stage")
    }

    /// Every roast action twin, in title order, for the title row.
    var roastActionViews: [NSView] {
        Self.actionTitles.flatMap { t in [roast.actions[t]!.primary, roast.actions[t]!.quiet] as [NSView] }
    }

    /// Puts the tab bar and its quiet twin in one slot of `right`.
    func buildRoastTabsHost() {
        let r = roast
        r.tabsHost.translatesAutoresizingMaskIntoConstraints = false
        r.tabs.translatesAutoresizingMaskIntoConstraints = false
        tabs.translatesAutoresizingMaskIntoConstraints = false
        r.tabsHost.addSubview(tabs)
        r.tabsHost.addSubview(r.tabs)
        r.tabsHeight = r.tabsHost.heightAnchor.constraint(equalToConstant: UI.Control.header)
        NSLayoutConstraint.activate([
            r.tabsHeight,
            tabs.leadingAnchor.constraint(equalTo: r.tabsHost.leadingAnchor), tabs.trailingAnchor.constraint(equalTo: r.tabsHost.trailingAnchor),
            tabs.topAnchor.constraint(equalTo: r.tabsHost.topAnchor), tabs.bottomAnchor.constraint(equalTo: r.tabsHost.bottomAnchor),
            r.tabs.leadingAnchor.constraint(equalTo: r.tabsHost.leadingAnchor, constant: 12),
            r.tabs.trailingAnchor.constraint(lessThanOrEqualTo: r.tabsHost.trailingAnchor, constant: -12),
            r.tabs.centerYAnchor.constraint(equalTo: r.tabsHost.centerYAnchor),
            r.tabs.heightAnchor.constraint(equalToConstant: QuietSegmentedControl.height),
        ])
    }

    /// Shows the roast header (heading title, RoastButtons, quiet tabs) under a Roast theme and today's otherwise.
    func applyRoastHeader() {
        let isRoast = IconCatalog.isRoast(for: self)
        let r = roast
        titleLabel.font = isRoast ? UI.Font.heading(17) : RV.sans(UI.Font.title, .semibold)
        func show(_ flat: NSView, _ twin: NSView?, wanted: Bool) {
            flat.isHidden = isRoast || !wanted
            twin?.isHidden = !isRoast || !wanted
        }
        for t in Self.actionTitles {
            let wanted = r.wantedActions[t] ?? false
            let b = actionButtons.first { $0.title == t }!
            let twins = r.actions[t]!
            let primary = t == "Stop" ? false : (t == "Finish…" ? r.finishPrimary : true)
            b.isHidden = isRoast || !wanted
            twins.primary.isHidden = !isRoast || !wanted || !primary
            twins.quiet.isHidden = !isRoast || !wanted || primary
        }
        show(newFlowButton, r.newFlow, wanted: true)
        show(noticeButton, r.openSession, wanted: r.wantsOpenSession)
        show(askButton, r.askCoder, wanted: r.wantsAsk)
        r.tabsHeight.constant = isRoast ? FlowsRoastChrome.roastTabsHeight : UI.Control.header
        tabs.isHidden = isRoast
        r.tabs.isHidden = !isRoast
        r.tabs.select(tab, notify: false)
        needsLayout = true
    }

    // MARK: Test accessors

    var titleFontForTesting: NSFont { titleLabel.font ?? RV.sans(UI.Font.title, .semibold) }
    var quietTabsForTesting: QuietSegmentedControl { roast.tabs }
    var flatTabsForTesting: FlatTabBar { tabs }
    /// Every button of the header row, the "+ New Flow" button and the notice that is showing.
    var visibleHeaderButtonsForTesting: [NSButton] {
        var all: [NSButton] = actionButtons + [newFlowButton, noticeButton, askButton]
        all += Self.actionTitles.flatMap { [roast.actions[$0]!.primary, roast.actions[$0]!.quiet] }
        all += [roast.newFlow, roast.openSession, roast.askCoder].compactMap { $0 }
        return all.filter { !$0.isHidden }
    }
}
