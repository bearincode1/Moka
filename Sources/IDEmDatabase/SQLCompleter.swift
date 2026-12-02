import Foundation
import IDEmCore

/// Schema metadata cached per connection (databases, tables per database, columns per table).
public final class SchemaCache: @unchecked Sendable {
    private let lock = NSLock()
    private var _databases: [String]?
    private var _tables: [String: [TableInfo]] = [:]
    private var _columns: [String: [ColumnInfo]] = [:]
    private var inflight: Set<String> = []

    public init() {}

    public var databases: [String] { lock.lock(); defer { lock.unlock() }; return _databases ?? [] }
    public func tables(in db: String) -> [TableInfo] { lock.lock(); defer { lock.unlock() }; return _tables[db] ?? [] }
    public func columns(of table: String, in db: String) -> [ColumnInfo] { lock.lock(); defer { lock.unlock() }; return _columns[db + "\u{0}" + table] ?? [] }

    public func setDatabases(_ v: [String]) { lock.lock(); _databases = v; lock.unlock() }
    public func setTables(_ v: [TableInfo], in db: String) { lock.lock(); _tables[db] = v; lock.unlock() }
    public func setColumns(_ v: [ColumnInfo], of table: String, in db: String) { lock.lock(); _columns[db + "\u{0}" + table] = v; lock.unlock() }
    public func clear() { lock.lock(); _databases = nil; _tables = [:]; _columns = [:]; lock.unlock() }

    private var hasDatabases: Bool { lock.lock(); defer { lock.unlock() }; return _databases != nil }
    private func needsTables(_ db: String) -> Bool { lock.lock(); defer { lock.unlock() }; return _tables[db] == nil }
    private func claimColumns(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if _columns[key] != nil || inflight.contains(key) { return false }
        inflight.insert(key); return true
    }
    private func releaseColumns(_ key: String) { lock.lock(); inflight.remove(key); lock.unlock() }

    /// Loads tables for a database and the columns of referenced tables in the background.
    public func prefetch(_ conn: DatabaseConnection, database: String?, referencing tableNames: [String] = []) async {
        if !hasDatabases, let d = try? await conn.databases() { setDatabases(d) }
        guard let database, !database.isEmpty else { return }
        if needsTables(database), let t = try? await conn.tables(in: database) { setTables(t, in: database) }
        for name in tableNames.prefix(8) {
            let key = database + "\u{0}" + name
            guard claimColumns(key) else { continue }
            if let c = try? await conn.columns(of: name, in: database) { setColumns(c, of: name, in: database) }
            releaseColumns(key)
        }
    }
}

public enum SQLCompleter {
    public static let keywords: [String] = [
        "SELECT", "FROM", "WHERE", "GROUP BY", "ORDER BY", "HAVING", "LIMIT", "OFFSET", "JOIN", "INNER JOIN", "LEFT JOIN",
        "RIGHT JOIN", "CROSS JOIN", "ON", "USING", "AS", "AND", "OR", "NOT", "IN", "IS NULL", "IS NOT NULL", "LIKE", "BETWEEN",
        "EXISTS", "DISTINCT", "UNION", "UNION ALL", "CASE", "WHEN", "THEN", "ELSE", "END", "INSERT INTO", "VALUES", "UPDATE", "SET",
        "DELETE FROM", "CREATE TABLE", "ALTER TABLE", "DROP TABLE", "TRUNCATE TABLE", "SHOW TABLES", "SHOW DATABASES",
        "SHOW CREATE TABLE", "DESCRIBE", "EXPLAIN", "USE", "WITH", "COUNT", "SUM", "AVG", "MIN", "MAX", "COALESCE", "IFNULL",
        "NULL", "TRUE", "FALSE", "ASC", "DESC", "PRIMARY KEY", "FORMAT", "FINAL", "PREWHERE", "ARRAY JOIN", "SAMPLE",
        "NOW()", "CURDATE()", "DATE_FORMAT", "CONCAT", "SUBSTRING", "LENGTH", "UPPER", "LOWER", "TRIM", "CAST",
    ]

    static func isIdentChar(_ c: unichar) -> Bool {
        (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36 || c > 127
    }

    /// Identifier-like words in the statement at `cursor` that are table names (also resolves `FROM tbl alias`).
    public static func referencedTables(text: String, cursor: Int, tables: [TableInfo]) -> [String: String] {
        // alias/name -> table name
        let stmt = SQLText.statement(at: cursor, in: text) ?? text
        let words = stmt.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "_" || $0 == "." || $0 == "`") })
            .map { String($0).replacingOccurrences(of: "`", with: "") }
        let names = Dictionary(tables.map { ($0.name.lowercased(), $0.name) }, uniquingKeysWith: { a, _ in a })
        var out: [String: String] = [:]
        for (i, w) in words.enumerated() {
            let base = w.split(separator: ".").last.map(String.init) ?? w
            guard let real = names[base.lowercased()] else { continue }
            out[real] = real
            if i + 1 < words.count {
                var a = words[i + 1]
                if a.lowercased() == "as", i + 2 < words.count { a = words[i + 2] }
                let reserved: Set<String> = ["where", "join", "inner", "left", "right", "cross", "on", "group", "order", "limit", "set",
                                             "values", "using", "union", "having", "final", "prewhere", "format", "as", "natural", "full", "outer"]
                if !reserved.contains(a.lowercased()), !a.contains("."), names[a.lowercased()] == nil { out[a] = real }
            }
        }
        return out
    }

    /// Completion items and the UTF-16 range of the typed prefix to replace.
    public static func completions(text: String, cursor: Int, schema: SchemaCache, database: String?) -> (range: NSRange, items: [CompletionItem]) {
        let ns = text as NSString
        let cur = max(0, min(cursor, ns.length))
        var start = cur
        while start > 0, isIdentChar(ns.character(at: start - 1)) || ns.character(at: start - 1) == 96 { start -= 1 }
        var prefix = ns.substring(with: NSRange(location: start, length: cur - start))
        var replaceStart = start
        if prefix.hasPrefix("`") { prefix.removeFirst(); replaceStart += 1 }
        let range = NSRange(location: replaceStart, length: cur - replaceStart)
        let lp = prefix.lowercased()

        // Qualified: <qualifier>.<prefix>
        if start > 0, ns.character(at: start - 1) == 46 {
            var qs = start - 1
            while qs > 0, isIdentChar(ns.character(at: qs - 1)) || ns.character(at: qs - 1) == 96 { qs -= 1 }
            let qualifier = ns.substring(with: NSRange(location: qs, length: start - 1 - qs)).replacingOccurrences(of: "`", with: "")
            var items: [CompletionItem] = []
            if let db = schema.databases.first(where: { $0.lowercased() == qualifier.lowercased() }) {
                items += schema.tables(in: db).filter { $0.name.lowercased().hasPrefix(lp) }
                    .map { CompletionItem(label: $0.name, detail: $0.kind.rawValue, kind: .class) }
            }
            if let db = database {
                let refs = referencedTables(text: text, cursor: cur, tables: schema.tables(in: db))
                var table = refs[qualifier] ?? refs.first(where: { $0.key.lowercased() == qualifier.lowercased() })?.value
                if table == nil { table = schema.tables(in: db).first(where: { $0.name.lowercased() == qualifier.lowercased() })?.name }
                if let t = table {
                    items += schema.columns(of: t, in: db).filter { $0.name.lowercased().hasPrefix(lp) }
                        .map { CompletionItem(label: $0.name, detail: $0.type, kind: .field) }
                }
            }
            return (range, items)
        }
        var items: [CompletionItem] = []
        var seen = Set<String>()
        func add(_ it: CompletionItem) { if seen.insert(it.label + it.kind.rawValue).inserted { items.append(it) } }
        if let db = database {
            let tables = schema.tables(in: db)
            let refs = referencedTables(text: text, cursor: cur, tables: tables)
            for t in Set(refs.values) {
                for c in schema.columns(of: t, in: db) where c.name.lowercased().hasPrefix(lp) {
                    add(CompletionItem(label: c.name, detail: "\(t).\(c.name): \(c.type)", kind: .field, sortText: "0" + c.name))
                }
            }
            for t in tables where t.name.lowercased().hasPrefix(lp) {
                add(CompletionItem(label: t.name, detail: t.kind.rawValue, kind: .class, sortText: "1" + t.name))
            }
        }
        for d in schema.databases where d.lowercased().hasPrefix(lp) {
            add(CompletionItem(label: d, detail: "database", kind: .module, sortText: "2" + d))
        }
        for k in keywords where k.lowercased().hasPrefix(lp) {
            add(CompletionItem(label: k, kind: .keyword, sortText: "3" + k))
        }
        if lp.isEmpty { items = Array(items.prefix(200)) }
        return (range, items)
    }
}
