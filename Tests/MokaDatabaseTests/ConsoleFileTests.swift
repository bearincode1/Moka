import XCTest
import MokaCore
@testable import MokaDatabase

final class ConsoleFileTests: XCTestCase {
    private var dir: URL!
    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("moka-consoles-\(UUID().uuidString)")
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testNextName() {
        XCTAssertEqual(ConsoleFileStore.nextName(existing: []), "console")
        XCTAssertEqual(ConsoleFileStore.nextName(existing: ["console"]), "console_1")
        XCTAssertEqual(ConsoleFileStore.nextName(existing: ["console", "console_1"]), "console_2")
    }

    func testCreateSaveReadPerConnection() {
        let store = ConsoleFileStore(directory: dir)
        let a = UUID(), b = UUID()
        let c1 = store.create(connection: a, database: "shop")
        let c2 = store.create(connection: a, database: nil)
        XCTAssertEqual([c1.name, c2.name], ["console", "console_1"])
        store.save(c1, sql: "SELECT 1;", database: "crm")
        XCTAssertEqual(store.read(c1), "SELECT 1;")
        XCTAssertEqual(store.console(connection: a, name: "console")?.database, "crm")
        XCTAssertNil(store.console(connection: a, name: "console_1")?.database)
        XCTAssertEqual(store.list(connection: a).count, 2)
        XCTAssertTrue(store.list(connection: b).isEmpty)
        // A fresh store instance (app relaunch) sees the same consoles.
        XCTAssertEqual(ConsoleFileStore(directory: dir).read(c1), "SELECT 1;")
    }

    func testRenameAndDelete() {
        let store = ConsoleFileStore(directory: dir)
        let id = UUID()
        let c = store.create(connection: id, database: "db1", sql: "select 2")
        let other = store.create(connection: id, database: nil)
        XCTAssertNil(store.rename(c, to: other.name), "name taken")
        let r = store.rename(c, to: "orders report")
        XCTAssertEqual(r?.name, "orders report")
        XCTAssertEqual(store.read(r!), "select 2")
        XCTAssertEqual(store.console(connection: id, name: "orders report")?.database, "db1")
        store.delete(r!)
        XCTAssertEqual(store.list(connection: id).map(\.name), [other.name])
    }

    func testConsoleDirectoryNextToStore() {
        let global = ConnectionStore(fileURL: dir.appendingPathComponent("databases.json"))
        XCTAssertEqual(global.consoleFiles.directory.lastPathComponent, "consoles")
        let id = UUID()
        let project = ConnectionStore(fileURL: dir.appendingPathComponent("\(id.uuidString)-databases.json"))
        XCTAssertEqual(project.consoleFiles.directory.lastPathComponent, "\(id.uuidString)-consoles")
    }

    func testMatchesNameOrSQL() {
        let store = ConsoleFileStore(directory: dir)
        let c = store.create(connection: UUID(), database: nil, sql: "select revenue from t")
        let renamed = store.rename(c, to: "monthly")!
        XCTAssertTrue(store.matches(renamed, query: "REVENUE"))
        XCTAssertTrue(store.matches(renamed, query: "month"))
        XCTAssertFalse(store.matches(renamed, query: "churn"))
        XCTAssertTrue(store.matches(renamed, query: ""))
        XCTAssertTrue(store.exists(renamed))
        store.delete(renamed)
        XCTAssertFalse(store.exists(renamed))
    }

    func testAllConsolesGroupsByConnection() throws {
        let store = ConsoleFileStore(directory: dir)
        let a = UUID(), b = UUID()
        let old = store.create(connection: a, database: nil)
        let new = store.create(connection: a, database: nil)
        _ = store.create(connection: b, database: nil)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: old.url.path)
        let all = store.allConsoles(connections: [a, b])
        XCTAssertEqual(all[a]?.count, 2)
        XCTAssertEqual(all[b]?.count, 1)
        XCTAssertEqual(all[a]?.first?.name, new.name)
    }
}

final class SchemaFilterTests: XCTestCase {
    func testShowsSchema() {
        var c = ConnectionConfig(name: "x", kind: .clickhouse)
        XCTAssertTrue(c.showsSchema("anything"))
        c.schemaFilter = ["atlas"]
        XCTAssertTrue(c.showsSchema("atlas"))
        XCTAssertFalse(c.showsSchema("bida_crm"))
    }

    func testFilterRoundTripsThroughJSON() throws {
        var c = ConnectionConfig(name: "x", kind: .mysql)
        c.schemaFilter = ["a", "b"]
        let back = try JSONDecoder().decode(ConnectionConfig.self, from: JSONEncoder().encode(c))
        XCTAssertEqual(back.schemaFilter, ["a", "b"])
        // Old files without the key decode as "all schemas".
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(c)) as! [String: Any]
        json.removeValue(forKey: "schemaFilter")
        let old = try JSONDecoder().decode(ConnectionConfig.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.schemaFilter)
    }

    @MainActor func testSheetResult() {
        let all = ["a", "b", "c"]
        XCTAssertNil(SchemaFilterSheet.result(all: all, checked: ["a"], allSchemas: true))
        XCTAssertNil(SchemaFilterSheet.result(all: all, checked: Set(all), allSchemas: false))
        XCTAssertEqual(SchemaFilterSheet.result(all: all, checked: ["c", "a"], allSchemas: false), ["a", "c"])
        XCTAssertEqual(SchemaFilterSheet.result(all: all, checked: [], allSchemas: false), [])
        XCTAssertEqual(SchemaFilterSheet.filter(["bida_crm", "atlas", "BIDA_x"], query: "bida"), ["bida_crm", "BIDA_x"])
    }
}

@MainActor
final class SchemaFilterSheetUITests: XCTestCase {
    private func views<T: NSView>(_ type: T.Type, in v: NSView) -> [T] {
        (v as? T).map { [$0] } ?? [] + v.subviews.flatMap { views(type, in: $0) }
    }
    private func spin(_ s: Double = 0.2) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }

    /// Reproduces the reported crash: the sheet must survive after the caller drops it, and search /
    /// Select None / toggling / OK must work through the real controls.
    func testSheetSurvivesAndHandlesSearchSelectNoneToggle() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        let schemas = (0..<300).map { $0 % 3 == 0 ? "bida_\($0)" : "atlas_\($0)" }
        var result: [String]?? = .none
        do {
            let sheet = SchemaFilterSheet(connectionName: "ch", schemas: schemas, selected: nil)
            sheet.onDone = { result = .some($0) }
            sheet.present(in: window)
        } // caller's reference is gone here
        spin()
        let panel = try XCTUnwrap(window.attachedSheet)
        let root = try XCTUnwrap(panel.contentView)

        let search = try XCTUnwrap(views(FieldTextBox.self, in: root).first?.field)
        for q in ["b", "bi", "bida", "bida_1", "", "bida"] {
            search.stringValue = q
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: search)
            spin(0.05)
        }
        let table = try XCTUnwrap(views(NSTableView.self, in: root).first)
        XCTAssertEqual(table.numberOfRows, 100)

        let buttons = views(NSButton.self, in: root)
        func button(_ title: String) throws -> NSButton { try XCTUnwrap(buttons.first { $0.title == title }) }
        try button("Select None").performClick(nil)   // deselect the 100 visible "bida_" schemas
        spin(0.05)
        search.stringValue = ""
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: search)
        spin(0.05)
        // Re-check one row through its checkbox.
        let first = try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSButton)
        XCTAssertEqual(first.title, "bida_0")
        XCTAssertEqual(first.state, .off)
        first.performClick(nil)
        spin(0.05)
        try button("OK").performClick(nil)
        spin()
        XCTAssertNil(window.attachedSheet)
        let chosen = try XCTUnwrap(result ?? nil)
        XCTAssertEqual(chosen.count, 201)
        XCTAssertTrue(chosen.contains("bida_0"))
        XCTAssertFalse(chosen.contains("bida_3"))
        window.close()
    }
}
