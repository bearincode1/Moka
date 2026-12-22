import AppKit
import XCTest
import MokaCore
@testable import MokaDatabase

/// A connection that never leaves the process: it records what runs on it and answers from a closure.
/// It splits scripts and reports events with `ScriptRunner`, as the real drivers do.
final class ScriptedConnection: DatabaseConnection, @unchecked Sendable {
    let config: ConnectionConfig
    let label: String
    /// The answer for one statement; the default is an empty OK.
    var answer: (String) throws -> QueryResult = { _ in QueryResult(affectedRows: 0, message: "OK") }
    /// Runs before each statement is answered (tests hold a statement open here).
    var gate: ((String) async -> Void)?
    private let lock = NSLock()
    private var _executed: [String] = []
    private var _databases: [String?] = []
    private var _limits: [Int] = []
    private(set) var cancelCount = 0
    private(set) var closeCount = 0
    private(set) var pingCount = 0
    var tableColumns: [String: [ColumnInfo]] = [:]
    var tableIndexes: [String: [IndexInfo]] = [:]
    var databaseNames: [String] = []
    var tableList: [String: [TableInfo]] = [:]
    var columnRequests = 0
    var keys: [String: [ForeignKey]] = [:]
    var keysPointingAt: [String: [ForeignKey]] = [:]
    var triggerList: [TriggerInfo] = []
    var routineList: [RoutineInfo] = []
    var isOpen = true
    var pingError: Error?
    private var autocommit = true
    private var _inTransaction = false
    var inTransaction: Bool { locked { _inTransaction } }

    init(_ config: ConnectionConfig, label: String = "") { self.config = config; self.label = label }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    /// Statements in the order they ran.
    var executed: [String] { locked { _executed } }
    /// The schema each statement ran in.
    var databasesUsed: [String?] { locked { _databases } }

    /// How many rows each statement was asked for.
    var limits: [Int] { locked { _limits } }

    func execute(_ sql: String, maxRows: Int) async throws -> QueryResult { try await execute(sql, maxRows: maxRows, database: nil) }
    func execute(_ sql: String, maxRows: Int, database: String?) async throws -> QueryResult {
        try await execute(sql, maxRows: maxRows, database: database, onEvent: { _ in })
    }
    func execute(_ sql: String, maxRows: Int, database: String?, onEvent: @escaping @Sendable (RunEvent) -> Void) async throws -> QueryResult {
        try await ScriptRunner.run(sql, config: config, database: database, sendsUse: true, onEvent: onEvent) { stmt, db in
            self.locked { self._executed.append(stmt); self._databases.append(db); self._limits.append(maxRows) }
            await self.gate?(stmt)
            let r = try self.answer(stmt)
            self.locked { self.track(stmt) }
            return r
        }
    }
    func ping() async throws { locked { pingCount += 1 }; if let pingError { throw pingError } }

    /// Follows the session's transaction as a server does.
    private func track(_ stmt: String) {
        let words = SQLText.keywords(stmt)
        switch words.first {
        case "start", "begin": _inTransaction = true
        case "commit": _inTransaction = false
        case "rollback": if !words.contains("savepoint") { _inTransaction = false }
        case "set" where words.contains("autocommit"): autocommit = words.last == "1"; if autocommit { _inTransaction = false }
        default: if !autocommit { _inTransaction = true }
        }
    }
    func databases() async throws -> [String] { databaseNames }
    func tables(in database: String) async throws -> [TableInfo] { tableList[database] ?? [] }
    func columns(of table: String, in database: String) async throws -> [ColumnInfo] { locked { columnRequests += 1 }; return tableColumns[table] ?? [] }
    func indexes(of table: String, in database: String) async throws -> [IndexInfo] { tableIndexes[table] ?? [] }
    func createStatement(of table: String, in database: String) async throws -> String { "CREATE TABLE \(table) (id int)" }
    func foreignKeys(of table: String, in database: String) async throws -> [ForeignKey] { keys[table] ?? [] }
    func referencingKeys(of table: String, in database: String) async throws -> [ForeignKey] { keysPointingAt[table] ?? [] }
    func triggers(in database: String) async throws -> [TriggerInfo] { triggerList }
    func routines(in database: String) async throws -> [RoutineInfo] { routineList }
    func definition(of routine: RoutineInfo, in database: String) async throws -> String { "CREATE \(routine.kind.rawValue) \(routine.name)() BEGIN SELECT 1; END" }
    func definition(ofTrigger trigger: String, in database: String) async throws -> String { "CREATE TRIGGER \(trigger)" }
    func cancelCurrentQuery() async { locked { cancelCount += 1 } }
    func close() async { locked { closeCount += 1 } }
}

/// Shared set-up of the database view tests: temporary stores, offscreen windows, synthetic keys.
@MainActor
enum DBTest {
    static func store(_ configs: [ConnectionConfig], in test: XCTestCase) -> ConnectionStore {
        _ = NSApplication.shared
        let dir = NSTemporaryDirectory() + "moka-db-\(UUID().uuidString)"
        let store = ConnectionStore(fileURL: URL(fileURLWithPath: dir).appendingPathComponent("p-databases.json"))
        test.addTeardownBlock { store.flushHistory(); try? FileManager.default.removeItem(atPath: dir) }
        for c in configs { store.upsert(c) }
        return store
    }

    /// Puts a view in a window that is never shown, so focus and field editors work.
    @discardableResult
    static func host(_ view: NSView, size: NSSize = NSSize(width: 800, height: 500), in test: XCTestCase) -> NSWindow {
        _ = NSApplication.shared
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        w.isReleasedWhenClosed = false
        view.frame = NSRect(origin: .zero, size: size)
        w.contentView = view
        view.layoutSubtreeIfNeeded()
        test.addTeardownBlock { @MainActor in w.contentView = nil }
        return w
    }

    static func key(_ code: UInt16, _ mods: NSEvent.ModifierFlags = [], characters: String = "\r") -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: 0, context: nil,
                         characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
    }

    /// Lets queued main-queue work and short tasks run.
    static func settle(_ milliseconds: UInt64 = 30) async { try? await Task.sleep(nanoseconds: milliseconds * 1_000_000) }

    /// Waits until `condition` holds (up to two seconds).
    static func until(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(nanoseconds: 10_000_000) }
    }
}
