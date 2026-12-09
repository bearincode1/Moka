import XCTest
import AppKit
import SwiftUI
import MokaCore
@testable import MokaDatabase

/// Renders the Database dialogs that have no snapshot of their own, for reviewing the look. Asserts nothing about pixels.
@MainActor
final class LookAuditSnapshots: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MOKA_SNAPSHOT_DIR"] != nil,
                          "writes pictures for review and checks nothing: set MOKA_SNAPSHOT_DIR to run it")
    }

    static let variants: [(tag: String, dark: Bool, roast: Bool)] = [("dark-roast", true, true), ("light-roast", false, true), ("moka-dark", true, false)]

    private func settle(_ view: NSView?) {
        for _ in 0..<6 { RunLoop.current.run(until: Date().addingTimeInterval(0.05)); view?.layoutSubtreeIfNeeded() }
    }

    private func shoot(_ view: NSView, _ size: NSSize, dark: Bool, _ name: String) {
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        w.contentView = view
        settle(view)
        ViewSnapshot.write(view, size: size, dark: dark, name: name)
        w.contentView = nil
        w.close()
    }

    /// Presents a sheet on a scratch window and snapshots its content view.
    private func shootSheet(dark: Bool, _ name: String, present: (NSWindow) -> Void) {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        present(w)
        settle(w.attachedSheet?.contentView)
        if let sheet = w.attachedSheet, let content = sheet.contentView {
            sheet.appearance = w.appearance
            settle(content)
            ViewSnapshot.write(content, size: content.frame.size, dark: dark, name: name)
            w.endSheet(sheet)
        } else { XCTFail("no sheet for \(name)") }
        w.close()
    }

    func testDatabaseDialogs() {
        for v in Self.variants {
            RoastTestTheme.with(dark: v.dark, roast: v.roast) {
                shoot(DataSourceChooserView(), NSSize(width: 420, height: 420), dark: v.dark, "audit-db-chooser-\(v.tag)")

                let config = ConnectionConfig(id: UUID(), name: "local", kind: .mysql, host: "127.0.0.1", port: 3306, user: "root",
                                              database: "shop", useTLS: false, tlsVerify: true, ssh: nil, readOnly: false, color: nil)
                let editor = ConnectionEditorController(model: ConnectionEditorModel(config: config, password: nil), onSave: {}, onCancel: {})
                shoot(editor.view, NSSize(width: 540, height: 700), dark: v.dark, "audit-db-connection-\(v.tag)")

                let filter = SchemaFilterSheet(connectionName: "local", schemas: ["shop", "shop_test", "analytics", "mysql"], selected: ["shop"])
                shootSheet(dark: v.dark, "audit-db-schemafilter-\(v.tag)") { filter.present(in: $0) }
            }
        }
    }

    /// The results grid with its search bar, and the explorer window with the SQL assistant beside it.
    func testResultsGridAndAssistant() async {
        _ = NSApplication.shared
        DatabaseWindowController.orderFront = false
        defer { DatabaseWindowController.orderFront = true }
        for v in Self.variants {
            RoastTestTheme.with(dark: v.dark, roast: v.roast) {
                let grid = ResultsGridView(frame: NSRect(x: 0, y: 0, width: 760, height: 300))
                grid.show(QueryResult(columns: ["id", "name", "email"],
                                      rows: [["1", "Alice", "alice@example.test"], ["2", "Bob", nil], ["3", "Carol", "carol@example.test"]]))
                shoot(grid, NSSize(width: 760, height: 300), dark: v.dark, "audit-db-grid-\(v.tag)")

                let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                let store = ConnectionStore(fileURL: dir.appendingPathComponent("db.json"))
                let cfg = ConnectionConfig(name: "offline", kind: .clickhouse, host: "127.0.0.1", port: 1)
                store.upsert(cfg)
                let controller = DatabaseWindowController.controller(store: store, projectRoot: nil, settings: AppSettings(), title: "Explorer \(v.tag)")
                controller.panel.openConsoleFile(store.consoleFiles.create(connection: cfg.id, database: nil, sql: "SELECT 12;\nSELECT 99;"))
                if let root = controller.window?.contentView {
                    controller.window?.appearance = NSAppearance(named: v.dark ? .darkAqua : .aqua)
                    settle(root)
                    ViewSnapshot.write(root, size: root.frame.size, dark: v.dark, name: "audit-db-window-\(v.tag)")
                }
                try? FileManager.default.removeItem(at: dir)
            }
            await DatabaseWindowController.closeAll()
        }
    }
}
