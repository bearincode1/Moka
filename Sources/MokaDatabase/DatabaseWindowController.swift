import AppKit
import MokaCore
import MokaAgents

/// A standalone (DataGrip-like) database window: connections tree on the left, consoles on the right.
@MainActor
public final class DatabaseWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSToolbarItemValidation {
    private static var open: [String: DatabaseWindowController] = [:]
    /// Tests set this to avoid ordering real windows front.
    static var orderFront = true

    private let key: String
    private let split = ThemedSplitView()
    private var manager: SessionManager?
    private var assistant: SessionDetailView?
    private var observer: SessionManager.ObserverToken?
    private var assistantAllowed = true
    private var assistantHidden = false
    private var assistantWidth: NSLayoutConstraint?
    private static let assistantItem = NSToolbarItem.Identifier("moka.db.assistant")
    let panel: DatabasePanel
    public let store: ConnectionStore
    /// Called on double Shift in a standalone database window (MokaApp shows its Search Everywhere palette).
    public static var searchHandler: ((DatabaseWindowController) -> Void)?
    private var shiftTracker = DoubleShiftTracker()
    private var keyMonitor: Any?

    /// Opens a saved console in this window's panel.
    public func openConsole(_ file: ConsoleFile) { panel.openConsoleFile(file) }
    private static let newDataSourceItem = NSToolbarItem.Identifier("moka.db.newDataSource")

    /// Opens (or focuses) a standalone database window for this store. `title` e.g. "Database — Global" or "Database — articular-replace".
    @discardableResult
    public static func show(store: ConnectionStore, projectRoot: String?, settings: AppSettings, title: String, assistantAllowed: Bool = true) -> DatabaseWindowController {
        controller(store: store, projectRoot: projectRoot, settings: settings, title: title, assistantAllowed: assistantAllowed)
    }

    @discardableResult
    static func controller(store: ConnectionStore, projectRoot: String?, settings: AppSettings, title: String, assistantAllowed: Bool = true) -> DatabaseWindowController {
        let key = store.fileURL.standardizedFileURL.path
        if let c = open[key], let w = c.window {
            w.title = title
            c.assistantAllowed = assistantAllowed
            c.applySettings(settings)
            if orderFront { w.makeKeyAndOrderFront(nil) }
            return c
        }
        let c = DatabaseWindowController(key: key, store: store, projectRoot: projectRoot, settings: settings, title: title)
        c.assistantAllowed = assistantAllowed
        c.applySettings(settings)
        open[key] = c
        if orderFront { c.showWindow(nil); c.window?.makeKeyAndOrderFront(nil) }
        return c
    }

    /// Number of open standalone windows (tests).
    static var openCount: Int { open.count }

    /// Shuts down the connections of all standalone windows (app quit).
    public static func closeAll() async {
        let all = Array(open.values)
        open.removeAll()
        for c in all {
            c.stopAssistant()
            await c.panel.shutdown()
            c.window?.delegate = nil
            c.window?.close()
        }
    }

    /// Re-applies editor settings to every open window.
    public static func apply(settings: AppSettings) { open.values.forEach { $0.applySettings(settings) } }

    private init(key: String, store: ConnectionStore, projectRoot: String?, settings: AppSettings, title: String) {
        self.key = key
        self.store = store
        panel = DatabasePanel(store: store, projectRoot: projectRoot, settings: settings)
        panel.sidebarWidth = 280
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = title
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 720, height: 420)
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(panel)
        w.contentView = split
        w.center()
        let name = "MokaDatabaseWindow-" + String(UInt(bitPattern: key.hashValue), radix: 16)
        super.init(window: w)
        w.delegate = self
        w.toolbarStyle = .unified
        let tb = NSToolbar(identifier: "MokaDatabaseWindowToolbar")
        tb.delegate = self
        tb.displayMode = .iconOnly
        w.toolbar = tb
        w.setFrameAutosaveName(name)
        panel.layoutSubtreeIfNeeded()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            if self.shiftTracker.handle(event) { Self.searchHandler?(self) }
            return event
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    public func windowWillClose(_ notification: Notification) {
        Self.open[key] = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        stopAssistant()
        Task { await panel.shutdown() }
    }

    private func applySettings(_ settings: AppSettings) {
        panel.apply(settings: settings)
        guard assistantAllowed, settings.isEnabled(.agents) else {
            stopAssistant()
            window?.toolbar?.validateVisibleItems()
            return
        }
        let profiles = settings.effectiveAgentProfiles
        guard let profile = profiles.first(where: { $0.id == settings.defaultAgentProfileID }) ?? profiles.first else { return }
        let directory = URL(fileURLWithPath: key).deletingPathExtension().appendingPathExtension("assistant")
        let manager = self.manager ?? SessionManager(projectRoot: directory.appendingPathComponent("workspace").path,
            store: SessionStore(directory: directory), settings: settings, projectSettings: ProjectSettings(), profiles: profiles)
        self.manager = manager
        manager.updateConfiguration(settings: settings, profiles: profiles)
        let detail = assistant ?? SessionDetailView(manager: manager, settings: settings)
        if assistant == nil {
            assistant = detail
            split.addArrangedSubview(detail)
            split.setHoldingPriority(.defaultLow, forSubviewAt: 0)
            let width = detail.widthAnchor.constraint(equalToConstant: 360)
            width.priority = .init(250)
            width.isActive = true
            assistantWidth = width
            detail.isHidden = assistantHidden
            panel.onSelectionChange = { [weak panel, weak detail] in detail?.suggestions = [panel?.selectionAttachment].compactMap { $0 } }
            panel.onSelectionChange?()
            observer = manager.addObserver { [weak detail] id in
                guard let detail, detail.sessionID == id else { return }
                detail.show(id)
            }
        }
        do { detail.show(try manager.conversation(title: "SQL Assistant", profileID: profile.id)) }
        catch { window?.presentError(error) }
        window?.toolbar?.validateVisibleItems()
    }

    private func stopAssistant() {
        panel.onSelectionChange = nil
        if let observer { manager?.removeObserver(observer) }
        observer = nil
        manager?.shutdown()
        manager = nil
        assistantWidth?.isActive = false
        assistant?.removeFromSuperview()
        assistant = nil
    }

    @objc private func toggleAssistant() {
        guard let assistant else { return }
        assistantHidden.toggle()
        assistant.isHidden = assistantHidden
        if !assistantHidden { split.setPosition(max(200, split.bounds.width - 360), ofDividerAt: 0) }
    }

    public func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        if item.itemIdentifier == Self.assistantItem { return assistant != nil }
        return true
    }

    // MARK: Toolbar

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [Self.newDataSourceItem, .flexibleSpace, Self.assistantItem] }
    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [Self.newDataSourceItem, .flexibleSpace, Self.assistantItem] }
    public func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if id == Self.assistantItem {
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = "SQL Assistant"
            item.toolTip = "Show or hide the SQL assistant"
            item.image = NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: item.label)
            item.target = self
            item.action = #selector(toggleAssistant)
            return item
        }
        guard id == Self.newDataSourceItem else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = "New Data Source"
        item.toolTip = "New Data Source"
        item.view = ToolbarIconButton(symbol: "plus", tip: "New Data Source", target: panel, action: #selector(DatabasePanel.newDataSource))
        return item
    }
}
