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
    static let roastBottomHeight: CGFloat = 56

    // The list side, like the Agents tool: a heading with counts on top and a primary "New flow" button at the bottom.
    let sidebarHeader = SidebarHeader(title: "Flows")
    let bottomBar = ThemedView()
    var plainListConstraints: [NSLayoutConstraint] = []
    var roastListConstraints: [NSLayoutConstraint] = []
    var plainTop: NSView?

    /// "1 running · 1 needs you", or the number of flows when none is active.
    static func counts(_ flows: [Flow]) -> String {
        let running = flows.filter(FlowFormat.isRunning).count
        let needs = flows.filter(FlowFormat.needsUser).count
        var parts: [String] = []
        if running > 0 { parts.append("\(running) running") }
        if needs > 0 { parts.append("\(needs) need\(needs == 1 ? "s" : "") you") }
        if parts.isEmpty { return flows.isEmpty ? "" : "\(flows.count) flow\(flows.count == 1 ? "" : "s")" }
        return parts.joined(separator: " · ")
    }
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
        let newFlow = RoastButton(kind: .primary(shortcut: nil), title: "New flow", target: self, action: #selector(newFlowTapped))
        newFlow.translatesAutoresizingMaskIntoConstraints = false
        newFlow.leadingImage = IconCatalog.image(.flows, for: ThemeRegistry.shared.resolvedTheme(dark: true))
        newFlow.toolTip = "New Flow"
        newFlow.isHidden = true
        r.newFlow = newFlow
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

    /// Lays out the list side: today's "+ New Flow" row above the list, or the Roast heading above it and the
    /// "New flow" button in a bar below it. `left` holds `plainTop` and `list`.
    func buildRoastSidebar(left: NSView, plainTop: NSView, list: NSView) {
        let r = roast
        r.plainTop = plainTop
        r.bottomBar.fill = { $0.panel }
        r.bottomBar.translatesAutoresizingMaskIntoConstraints = false
        r.bottomBar.addSubview(r.newFlow!)
        for v in [r.sidebarHeader, r.bottomBar] as [NSView] { left.addSubview(v) }
        NSLayoutConstraint.activate([
            r.sidebarHeader.topAnchor.constraint(equalTo: left.topAnchor, constant: 4),
            r.sidebarHeader.leadingAnchor.constraint(equalTo: left.leadingAnchor),
            r.sidebarHeader.trailingAnchor.constraint(equalTo: left.trailingAnchor),
            r.bottomBar.leadingAnchor.constraint(equalTo: left.leadingAnchor),
            r.bottomBar.trailingAnchor.constraint(equalTo: left.trailingAnchor),
            r.bottomBar.bottomAnchor.constraint(equalTo: left.bottomAnchor),
            r.bottomBar.heightAnchor.constraint(equalToConstant: FlowsRoastChrome.roastBottomHeight),
            r.newFlow!.leadingAnchor.constraint(equalTo: r.bottomBar.leadingAnchor, constant: 12),
            r.newFlow!.trailingAnchor.constraint(equalTo: r.bottomBar.trailingAnchor, constant: -12),
            r.newFlow!.centerYAnchor.constraint(equalTo: r.bottomBar.centerYAnchor),
            r.newFlow!.heightAnchor.constraint(equalToConstant: 36),
        ])
        r.plainListConstraints = [
            list.topAnchor.constraint(equalTo: plainTop.bottomAnchor, constant: 8),
            list.bottomAnchor.constraint(equalTo: left.bottomAnchor, constant: -6),
        ]
        r.roastListConstraints = [
            list.topAnchor.constraint(equalTo: r.sidebarHeader.bottomAnchor, constant: 4),
            list.bottomAnchor.constraint(equalTo: r.bottomBar.topAnchor),
        ]
        NSLayoutConstraint.activate(r.plainListConstraints)
    }

    /// Shows the roast header (heading title, RoastButtons, quiet tabs) under a Roast theme and today's otherwise.
    func applyRoastHeader() {
        let isRoast = IconCatalog.isRoast(for: self)
        let r = roast
        r.plainTop?.isHidden = isRoast
        r.sidebarHeader.isHidden = !isRoast
        r.bottomBar.isHidden = !isRoast
        NSLayoutConstraint.deactivate(isRoast ? r.plainListConstraints : r.roastListConstraints)
        NSLayoutConstraint.activate(isRoast ? r.roastListConstraints : r.plainListConstraints)
        applyListLook()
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
    var sidebarCountsForTesting: String { roast.sidebarHeader.counts }
    /// Every button of the header row, the "+ New Flow" button and the notice that is showing.
    var visibleHeaderButtonsForTesting: [NSButton] {
        var all: [NSButton] = actionButtons + [newFlowButton, noticeButton, askButton]
        all += Self.actionTitles.flatMap { [roast.actions[$0]!.primary, roast.actions[$0]!.quiet] }
        all += [roast.newFlow, roast.openSession, roast.askCoder].compactMap { $0 }
        return all.filter { !$0.isHidden }
    }
}
