import XCTest
@testable import IDEmDatabase

final class ConsoleFileTests: XCTestCase {
    private var dir: URL!
    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("idem-consoles-\(UUID().uuidString)")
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
