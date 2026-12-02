import XCTest
import AppKit
import IDEmCore
@testable import IDEmDatabase

@MainActor
final class UITests: XCTestCase {
    func testPanelConstructsAndLaysOut() async throws {
        _ = NSApplication.shared
        let dir = NSTemporaryDirectory() + "idem-ui-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = ConnectionStore(fileURL: URL(fileURLWithPath: dir).appendingPathComponent("p-databases.json"))
        store.upsert(ConnectionConfig(name: "local", kind: .mysql, color: "red"))
        let panel = DatabasePanel(store: store, projectRoot: dir, settings: AppSettings())
        panel.frame = NSRect(x: 0, y: 0, width: 1000, height: 600)
        panel.layoutSubtreeIfNeeded()
        panel.apply(settings: AppSettings())
        await panel.shutdown()
    }

    func testResultsGrid() {
        let grid = ResultsGridView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        grid.show(QueryResult(columns: ["a", "b"], columnTypes: ["int", "text"], rows: [["1", nil], ["2", "x"]]))
        grid.layoutSubtreeIfNeeded()
        XCTAssertEqual(grid.result.rows.count, 2)
        grid.show(QueryResult())
    }

    func testConsoleCreates() {
        let dir = NSTemporaryDirectory() + "idem-ui2-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = ConnectionStore(fileURL: URL(fileURLWithPath: dir).appendingPathComponent("p-databases.json"))
        let cfg = ConnectionConfig(name: "ch", kind: .clickhouse)
        store.upsert(cfg)
        let console = ConsoleView(service: DatabaseService(store: store), settings: AppSettings(), connectionID: cfg.id, database: nil, initialSQL: "select 1")
        console.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        console.layoutSubtreeIfNeeded()
        XCTAssertEqual(console.title, "ch")
    }

    func testPersistentConsolesAutosaveAndShowInTree() async throws {
        _ = NSApplication.shared
        let dir = NSTemporaryDirectory() + "idem-ui3-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = ConnectionStore(fileURL: URL(fileURLWithPath: dir).appendingPathComponent("p-databases.json"))
        // Unreachable server: consoles must still be listed (they're local files).
        var cfg = ConnectionConfig(name: "Clickhouse production analytics cluster", kind: .clickhouse, host: "127.0.0.1", port: 1)
        cfg.schemaFilter = ["atlas"]
        store.upsert(cfg)
        let files = store.consoleFiles
        let saved = files.create(connection: cfg.id, database: "atlas", sql: "SELECT count() FROM events;")

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 600), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let panel = DatabasePanel(store: store, projectRoot: dir, settings: AppSettings())
        window.contentView = panel
        panel.layoutSubtreeIfNeeded()

        // "New Console" creates console_1 on disk and opens it as a tab named after the file.
        panel.openConsole(connection: cfg.id)
        XCTAssertEqual(files.list(connection: cfg.id).map(\.name).sorted(), ["console", "console_1"])
        // Re-opening an already open console doesn't duplicate it.
        panel.openConsoleFile(saved); panel.openConsoleFile(saved)

        panel.expandConnections()
        for _ in 0..<40 { try await Task.sleep(nanoseconds: 100_000_000) }
        panel.layoutSubtreeIfNeeded(); panel.display()
        if let out = ProcessInfo.processInfo.environment["IDEM_SNAPSHOT"], let rep = panel.bitmapImageRepForCachingDisplay(in: panel.bounds) {
            panel.cacheDisplay(in: panel.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
        }
        await panel.shutdown()
        XCTAssertEqual(files.read(saved), "SELECT count() FROM events;")
    }
}
