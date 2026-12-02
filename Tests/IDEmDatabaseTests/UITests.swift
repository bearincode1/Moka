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
}
