import AppKit
import MokaCore
import MokaAgents

/// A standalone (DataGrip-like) database window: connections tree on the left, consoles on the right.
@MainActor
public final class DatabaseWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    private static var open: [String: DatabaseWindowController] = [:]
    /// Tests set this to avoid ordering real windows front.
    static var orderFront = true

    private let key: String
    private let split = PaneSplitView(sideBySide: true, position: .second(DatabaseLayout.assistantWidth))
    private var manager: SessionManager?
    private var assistant: AgentsPanel?
    private var assistantAllowed = true
    private var assistantHidden = false
    private lazy var assistantButton = FolioIconButton(symbol: "sidebar.right", tip: "Show or hide the SQL assistant", target: self,
                                                       action: #selector(toggleAssistant))
    private static let assistantItem = NSToolbarItem.Identifier("moka.db.assistant")
    let panel: DatabasePanel
    /// The assistant column's sessions panel (nil while the assistant is off). Tests read it.
    var assistantPanel: AgentsPanel? { assistant }
    var assistantManager: SessionManager? { manager }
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
            c.panel.saveConsoles()
            await c.panel.shutdown()
            c.window?.delegate = nil
            c.window?.close()
        }
    }

    /// Asks each open window about unfinished work and writes its consoles; false when the user wants to stay (app quit).
    public static func confirmCloseAll() -> Bool { open.values.allSatisfy { $0.panel.confirmClose() } }

    public func windowShouldClose(_ sender: NSWindow) -> Bool { panel.confirmClose() }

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
        split.defaultPosition = .second(360)
        split.minimums = (360, 240)
        split.onUserMove = { if case .second(let width) = $0 { DatabaseLayout.assistantWidth = width } }
        split.setPanes(panel, nil)
        w.contentView = split
        w.center()
        let name = "MokaDatabaseWindow-" + String(UInt(bitPattern: key.hashValue), radix: 16)
        super.init(window: w)
        w.delegate = self
        w.toolbarStyle = .unified
        w.titlebarAppearsTransparent = true
        w.backgroundColor = UI.dynamic { $0.panel }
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
        panel.saveConsoles()
        Task { await panel.shutdown() }
    }

    private func applySettings(_ settings: AppSettings) {
        panel.apply(settings: settings)
        guard assistantAllowed, settings.isEnabled(.agents) else {
            stopAssistant()
            assistantButton.isEnabled = assistant != nil
            return
        }
        let profiles = settings.effectiveAgentProfiles
        guard let profile = profiles.first(where: { $0.id == settings.defaultAgentProfileID }) ?? profiles.first else { return }
        let directory = URL(fileURLWithPath: key).deletingPathExtension().appendingPathExtension("assistant")
        let manager = self.manager ?? SessionManager(projectRoot: directory.appendingPathComponent("workspace").path,
            store: SessionStore(directory: directory), settings: settings, projectSettings: ProjectSettings(), profiles: profiles)
        self.manager = manager
        manager.updateConfiguration(settings: settings, profiles: profiles)
        if let agents = assistant {
            agents.apply(settings: settings)
        } else {
            let agents = AgentsPanel(manager: manager, settings: settings, externalScanner: nil, conversationsOnly: true)
            assistant = agents
            agents.isHidden = assistantHidden
            split.setPanes(panel, agents)
            // One detail view is shared by all sessions, so suggestions reach whichever session is shown (and the draft).
            panel.onSelectionChange = { [weak panel, weak agents] in agents?.setEditorSuggestions([panel?.selectionAttachment].compactMap { $0 }) }
            panel.onSelectionChange?()
            // Seed the first conversation so the column is not empty; otherwise show the most recent one.
            if manager.sessions.isEmpty {
                do { agents.select(try manager.conversation(title: "SQL Assistant", profileID: profile.id)) }
                catch { window?.presentError(error) }
            } else if let latest = manager.sessions.max(by: { $0.lastActivity < $1.lastActivity }) {
                agents.select(latest.id)
            }
        }
        assistantButton.isEnabled = assistant != nil
    }

    private func stopAssistant() {
        panel.onSelectionChange = nil
        manager?.shutdown()
        manager = nil
        split.setPanes(panel, nil)
        assistant = nil
    }

    @objc private func toggleAssistant() {
        guard let assistant else { return }
        assistantHidden.toggle()
        assistant.isHidden = assistantHidden
        split.panesChanged()
    }

    // MARK: Toolbar

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [Self.newDataSourceItem, .flexibleSpace, Self.assistantItem] }
    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [Self.newDataSourceItem, .flexibleSpace, Self.assistantItem] }
    public func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if id == Self.assistantItem {
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = "SQL Assistant"
            item.toolTip = "Show or hide the SQL assistant"
            item.view = assistantButton
            assistantButton.isEnabled = assistant != nil
            return item
        }
        guard id == Self.newDataSourceItem else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = "New Data Source"
        item.toolTip = "New Data Source"
        item.view = FolioIconButton(symbol: "plus", tip: "New Data Source", target: panel, action: #selector(DatabasePanel.newDataSource))
        return item
    }
}
