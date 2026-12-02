import XCTest
import AppKit
import IDEmCore
@testable import IDEmDatabase

@MainActor
final class DataSourceTests: XCTestCase {
    private func tempStoreURL() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory() + "idem-ds-\(UUID().uuidString)").appendingPathComponent("p-databases.json")
    }

    func testTechnologyFiltering() {
        let all = DataSourceTechnology.filter("")
        XCTAssertEqual(all.available.map(\.name), ["MySQL", "MariaDB", "ClickHouse"])
        XCTAssertEqual(all.comingLater.map(\.name), ["PostgreSQL", "SQLite", "Redis"])
        XCTAssertTrue(all.comingLater.allSatisfy { !$0.isAvailable })
        XCTAssertEqual(DataSourceTechnology.filter("MARIA").available.map(\.name), ["MariaDB"])
        XCTAssertEqual(DataSourceTechnology.filter("sql").available.map(\.name), ["MySQL"])
        XCTAssertEqual(DataSourceTechnology.filter("sql").comingLater.map(\.name), ["PostgreSQL", "SQLite"])
        XCTAssertTrue(DataSourceTechnology.filter("zzz").available.isEmpty)
        let rows = DataSourceChooserView.rows(for: "redis")
        XCTAssertEqual(rows, [.header("Coming later"), .tech(.redis)])
        let view = DataSourceChooserView()
        view.setQuery("click")
        XCTAssertEqual(view.selectedTechnology, .clickhouse)
        view.setQuery("redis")
        XCTAssertNil(view.selectedTechnology)   // disabled
    }

    func testMariaDBDefaults() throws {
        let cfg = try XCTUnwrap(DataSourceTechnology.mariadb.makeConfig())
        XCTAssertEqual(cfg.kind, .mysql)
        XCTAssertEqual(cfg.name, "MariaDB")
        XCTAssertEqual(cfg.port, 3306)
        XCTAssertEqual(cfg.user, "root")
        let ch = try XCTUnwrap(DataSourceTechnology.clickhouse.makeConfig())
        XCTAssertEqual(ch.port, 8123)
        XCTAssertEqual(ch.user, "default")
        XCTAssertNil(DataSourceTechnology.postgresql.makeConfig())
    }

    func testStoreReloadsAfterExternalWrite() async throws {
        let url = tempStoreURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let a = ConnectionStore(fileURL: url)
        let b = ConnectionStore(fileURL: url)
        let notified = expectation(description: "observer")
        notified.assertForOverFulfill = false
        a.addObserver { notified.fulfill() }
        XCTAssertTrue(a.connections.isEmpty)
        b.upsert(ConnectionConfig(name: "from-b", kind: .mysql))
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(a.connections.map(\.name), ["from-b"])
        await fulfillment(of: [notified], timeout: 3)
        // and back again: a writes on top of what it reloaded
        a.upsert(ConnectionConfig(name: "from-a", kind: .clickhouse))
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(Set(b.connections.map(\.name)), ["from-a", "from-b"])
    }

    func testDatabaseWindowShowCreatesAndReusesWindow() async throws {
        _ = NSApplication.shared
        DatabaseWindowController.orderFront = false
        defer { DatabaseWindowController.orderFront = true }
        let url = tempStoreURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let before = DatabaseWindowController.openCount
        let c1 = DatabaseWindowController.controller(store: ConnectionStore(fileURL: url), projectRoot: nil, settings: AppSettings(), title: "Database — Global")
        let c2 = DatabaseWindowController.controller(store: ConnectionStore(fileURL: url), projectRoot: nil, settings: AppSettings(), title: "Database — Global")
        XCTAssertTrue(c1 === c2)
        XCTAssertEqual(DatabaseWindowController.openCount, before + 1)
        let w = try XCTUnwrap(c1.window)
        XCTAssertEqual(w.title, "Database — Global")
        XCTAssertTrue(w.styleMask.contains(.resizable))
        XCTAssertNotNil(w.toolbar)
        XCTAssertGreaterThanOrEqual(w.frame.width, 700)
        await DatabaseWindowController.closeAll()
        XCTAssertEqual(DatabaseWindowController.openCount, 0)
    }

    func testPanelOpenInNewWindowButton() {
        _ = NSApplication.shared
        let url = tempStoreURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let panel = DatabasePanel(store: ConnectionStore(fileURL: url), projectRoot: nil, settings: AppSettings())
        panel.frame = NSRect(x: 0, y: 0, width: 600, height: 500)
        panel.layoutSubtreeIfNeeded()
        panel.onOpenInNewWindow = {}
        panel.onOpenInNewWindow = nil
    }
}
