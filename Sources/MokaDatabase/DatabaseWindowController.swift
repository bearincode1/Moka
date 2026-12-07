import AppKit
import MokaCore

/// A standalone (DataGrip-like) database window: connections tree on the left, consoles on the right.
@MainActor
public final class DatabaseWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    private static var open: [String: DatabaseWindowController] = [:]
    /// Tests set this to avoid ordering real windows front.
    static var orderFront = true

    private let key: String
    let panel: DatabasePanel
    private static let newDataSourceItem = NSToolbarItem.Identifier("idem.db.newDataSource")

    /// Opens (or focuses) a standalone database window for this store. `title` e.g. "Database — Global" or "Database — articular-replace".
    public static func show(store: ConnectionStore, projectRoot: String?, settings: AppSettings, title: String) {
        _ = controller(store: store, projectRoot: projectRoot, settings: settings, title: title)
    }

    @discardableResult
    static func controller(store: ConnectionStore, projectRoot: String?, settings: AppSettings, title: String) -> DatabaseWindowController {
        let key = store.fileURL.standardizedFileURL.path
        if let c = open[key], let w = c.window {
            w.title = title
            c.panel.apply(settings: settings)
            if orderFront { w.makeKeyAndOrderFront(nil) }
            return c
        }
        let c = DatabaseWindowController(key: key, store: store, projectRoot: projectRoot, settings: settings, title: title)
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
            await c.panel.shutdown()
            c.window?.delegate = nil
            c.window?.close()
        }
    }

    /// Re-applies editor settings to every open window.
    public static func apply(settings: AppSettings) { open.values.forEach { $0.panel.apply(settings: settings) } }

    private init(key: String, store: ConnectionStore, projectRoot: String?, settings: AppSettings, title: String) {
        self.key = key
        panel = DatabasePanel(store: store, projectRoot: projectRoot, settings: settings)
        panel.sidebarWidth = 280
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = title
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 720, height: 420)
        w.contentView = panel
        w.center()
        let name = "IDEmDatabaseWindow-" + String(UInt(bitPattern: key.hashValue), radix: 16)
        super.init(window: w)
        w.delegate = self
        w.toolbarStyle = .unified
        let tb = NSToolbar(identifier: "IDEmDatabaseWindowToolbar")
        tb.delegate = self
        tb.displayMode = .iconOnly
        w.toolbar = tb
        w.setFrameAutosaveName(name)
        panel.layoutSubtreeIfNeeded()
    }
    required init?(coder: NSCoder) { fatalError() }

    public func windowWillClose(_ notification: Notification) {
        Self.open[key] = nil
        Task { await panel.shutdown() }
    }

    // MARK: Toolbar

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [Self.newDataSourceItem, .flexibleSpace] }
    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [Self.newDataSourceItem, .flexibleSpace] }
    public func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard id == Self.newDataSourceItem else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = "New Data Source"
        item.toolTip = "New Data Source"
        item.view = ToolbarIconButton(symbol: "plus", tip: "New Data Source", target: panel, action: #selector(DatabasePanel.newDataSource))
        return item
    }
}
