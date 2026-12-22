import Foundation

/// What is known about one table: enough to edit its rows, follow its keys and draw it in the tree.
struct TableDetails: Sendable {
    var columns: [ColumnInfo]
    var indexes: [IndexInfo]
    var foreignKeys: [ForeignKey]
    var loaded = Date()
}

/// Schema metadata cached per connection (databases, tables per database, columns and keys per table).
public final class SchemaCache: @unchecked Sendable {
    private let lock = NSLock()
    private var _databases: [String]?
    private var _tables: [String: [TableInfo]] = [:]
    private var _columns: [String: [ColumnInfo]] = [:]
    private var _details: [String: TableDetails] = [:]
    /// Foreign keys from a table and to it.
    private var _links: [String: [ForeignKey]] = [:]
    private var loading: [String: Task<TableDetails, Error>] = [:]
    private var inflight: Set<String> = []
    /// Changes when the cache is emptied: an answer asked for before that is not kept.
    private var generation = 0
    /// Someone else may change a table: its keys are asked for again after a while.
    private static let detailsAge: TimeInterval = 300

    public init() {}

    private static func key(_ table: String, _ db: String) -> String { db + "\u{0}" + table }

    public var databases: [String] { lock.withLock { _databases ?? [] } }
    public func tables(in db: String) -> [TableInfo] { lock.withLock { _tables[db] ?? [] } }
    public func columns(of table: String, in db: String) -> [ColumnInfo] { lock.withLock { _columns[Self.key(table, db)] ?? [] } }

    public func setDatabases(_ v: [String]) { lock.withLock { _databases = v } }
    public func setTables(_ v: [TableInfo], in db: String) { lock.withLock { _tables[db] = v } }
    public func setColumns(_ v: [ColumnInfo], of table: String, in db: String) { lock.withLock { _columns[Self.key(table, db)] = v } }
    public func clear() {
        lock.withLock { _databases = nil; _tables = [:]; _columns = [:]; _details = [:]; _links = [:]; loading = [:]; inflight = []; generation += 1 }
    }

    func links(of table: String, in db: String) -> [ForeignKey] { lock.withLock { _links[Self.key(table, db)] ?? [] } }
    func setLinks(_ v: [ForeignKey], of table: String, in db: String) { lock.withLock { _links[Self.key(table, db)] = v } }

    /// Loads the keys that link some tables of a database to others.
    func prefetchLinks(_ conn: DatabaseConnection, database: String, of tables: [String]) async {
        let asked = lock.withLock { generation }
        for name in tables.prefix(8) {
            let key = Self.key(name, database), claimed = "\u{1}links\u{0}" + key
            guard claim(claimed, { self._links[key] == nil }) else { continue }
            // Without the privilege to read them there are none to offer: not asked again until the schema is refreshed.
            let from = (try? await conn.foreignKeys(of: name, in: database)) ?? []
            let to = (try? await conn.referencingKeys(of: name, in: database)) ?? []
            lock.withLock { if generation == asked { _links[key] = from + to } }
            release(claimed)
        }
    }

    func cachedDetails(of table: String, in db: String) -> TableDetails? {
        lock.withLock { recentDetails(Self.key(table, db)) }
    }
    /// Called with the lock held.
    private func recentDetails(_ key: String) -> TableDetails? {
        _details[key].flatMap { Date().timeIntervalSince($0.loaded) < Self.detailsAge ? $0 : nil }
    }

    /// Columns, indexes and foreign keys of a table; asked once, whoever needs them.
    func details(of table: String, in db: String, from conn: DatabaseConnection, fresh: Bool = false) async throws -> TableDetails {
        let key = Self.key(table, db)
        // Looked up in one go: between "not here" and "not on its way" another load could end.
        enum Found { case here(TableDetails), coming(Task<TableDetails, Error>), started(Task<TableDetails, Error>, Int) }
        let found: Found = lock.withLock {
            if !fresh, let d = recentDetails(key) { return .here(d) }
            if let t = loading[key] { return .coming(t) }
            let t = Task {
                let columns = try await conn.columns(of: table, in: db)
                let indexes = try await conn.indexes(of: table, in: db)
                // Without the privilege to read them, the rest is still useful.
                let keys = (try? await conn.foreignKeys(of: table, in: db)) ?? []
                return TableDetails(columns: columns, indexes: indexes, foreignKeys: keys)
            }
            loading[key] = t
            return .started(t, generation)
        }
        let task: Task<TableDetails, Error>, asked: Int
        switch found {
        case .here(let d): return d
        case .coming(let t): return try await t.value
        case .started(let t, let g): (task, asked) = (t, g)
        }
        // Whoever started the load keeps its answer.
        let result = await task.result
        lock.withLock {
            guard generation == asked else { return }
            loading[key] = nil
            if case .success(let d) = result, !d.columns.isEmpty { _details[key] = d; _columns[key] = d.columns }
        }
        return try result.get()
    }

    /// Loads the names of a database's tables and the columns of some of them.
    public func prefetch(_ conn: DatabaseConnection, database: String?, referencing tableNames: [String] = []) async {
        let asked = lock.withLock { generation }
        func keep(_ body: () -> Void) { lock.withLock { if generation == asked { body() } } }
        if claim("\u{1}databases", { self._databases == nil }) {
            if let d = try? await conn.databases() { keep { _databases = d } }
            release("\u{1}databases")
        }
        guard let database, !database.isEmpty else { return }
        if claim("\u{1}tables\u{0}" + database, { self._tables[database] == nil }) {
            if let t = try? await conn.tables(in: database) { keep { _tables[database] = t } }
            release("\u{1}tables\u{0}" + database)
        }
        for name in tableNames.prefix(8) {
            let key = Self.key(name, database)
            guard claim(key, { self._columns[key] == nil }) else { continue }
            if let c = try? await conn.columns(of: name, in: database) { keep { _columns[key] = c } }
            release(key)
        }
    }
    /// True when `missing` and nobody is loading it already.
    private func claim(_ key: String, _ missing: () -> Bool) -> Bool {
        lock.withLock { missing() && inflight.insert(key).inserted }
    }
    private func release(_ key: String) { lock.withLock { _ = inflight.remove(key) } }
}
