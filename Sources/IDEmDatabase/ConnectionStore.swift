import Foundation

public struct QueryHistoryEntry: Codable, Hashable, Sendable {
    public var sql: String
    public var date: Date
    public var database: String?
    public var elapsed: TimeInterval
    public var failed: Bool
    public init(sql: String, date: Date = Date(), database: String? = nil, elapsed: TimeInterval = 0, failed: Bool = false) {
        self.sql = sql; self.date = date; self.database = database; self.elapsed = elapsed; self.failed = failed
    }
}

/// Persists the project's database connections (JSON file) and per-connection query history
/// (`<name>-history.json` next to it).
public final class ConnectionStore: @unchecked Sendable {
    public let fileURL: URL
    private let lock = NSLock()
    private var _connections: [ConnectionConfig] = []
    private var _history: [UUID: [QueryHistoryEntry]] = [:]
    public static let historyLimit = 200
    /// Called (on the calling thread) after connections change.
    public var onChange: (() -> Void)?

    public init(fileURL: URL) {
        self.fileURL = fileURL
        if let d = try? Data(contentsOf: fileURL), let c = try? JSONDecoder().decode([ConnectionConfig].self, from: d) { _connections = c }
        if let d = try? Data(contentsOf: historyURL) {
            let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
            if let h = try? dec.decode([String: [QueryHistoryEntry]].self, from: d) {
                for (k, v) in h { if let id = UUID(uuidString: k) { _history[id] = v } }
            }
        }
    }

    var historyURL: URL {
        let base = fileURL.deletingPathExtension().lastPathComponent
        return fileURL.deletingLastPathComponent().appendingPathComponent(base + "-history.json")
    }

    public var connections: [ConnectionConfig] { lock.lock(); defer { lock.unlock() }; return _connections }

    public func connection(id: UUID) -> ConnectionConfig? { connections.first { $0.id == id } }

    /// Adds or replaces (by id).
    public func upsert(_ config: ConnectionConfig) {
        lock.lock()
        if let i = _connections.firstIndex(where: { $0.id == config.id }) { _connections[i] = config } else { _connections.append(config) }
        lock.unlock()
        save()
        onChange?()
    }

    public func remove(id: UUID) {
        lock.lock()
        _connections.removeAll { $0.id == id }
        _history[id] = nil
        lock.unlock()
        PasswordStore.delete(for: id)
        save(); saveHistory()
        onChange?()
    }

    public func save() {
        lock.lock(); let c = _connections; lock.unlock()
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(c) { try? d.write(to: fileURL, options: .atomic) }
    }

    // MARK: History

    public func history(for id: UUID) -> [QueryHistoryEntry] { lock.lock(); defer { lock.unlock() }; return _history[id] ?? [] }

    public func addHistory(_ entry: QueryHistoryEntry, for id: UUID) {
        lock.lock()
        var h = _history[id] ?? []
        if let first = h.first, first.sql == entry.sql, first.database == entry.database { h.removeFirst() }
        h.insert(entry, at: 0)
        if h.count > Self.historyLimit { h.removeLast(h.count - Self.historyLimit) }
        _history[id] = h
        lock.unlock()
        saveHistory()
    }

    public func clearHistory(for id: UUID) {
        lock.lock(); _history[id] = nil; lock.unlock()
        saveHistory()
    }

    private func saveHistory() {
        lock.lock()
        var out: [String: [QueryHistoryEntry]] = [:]
        for (k, v) in _history { out[k.uuidString] = v }
        lock.unlock()
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        if let d = try? enc.encode(out) { try? d.write(to: historyURL, options: .atomic) }
    }

    // MARK: .env import

    /// Proposes connections from `.env` / `.env.local` in `root` (Laravel DB_*, Symfony DATABASE_URL, CLICKHOUSE_*).
    public func importFromDotEnv(root: String) -> [(ConnectionConfig, password: String?)] {
        DotEnv.proposals(root: root)
    }
}

public enum DotEnv {
    /// Parses KEY=VALUE lines (export prefix, quotes, trailing comments).
    public static func parse(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for raw in text.components(separatedBy: .newlines) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("export ") { line = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            var val = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if let q = val.first, q == "\"" || q == "'" {
                if let end = val.dropFirst().firstIndex(of: q) {
                    val = String(val[val.index(after: val.startIndex)..<end])
                    if q == "\"" { val = val.replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\n", with: "\n") }
                } else { val = String(val.dropFirst()) }
            } else if let c = val.range(of: " #") {
                val = String(val[..<c.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
            out[key] = val
        }
        return out
    }

    /// Parses `scheme://user:pass@host:port/db?query`.
    public static func parseURL(_ s: String) -> (scheme: String, user: String?, password: String?, host: String?, port: Int?, database: String?)? {
        guard let schemeEnd = s.range(of: "://") else { return nil }
        let scheme = String(s[..<schemeEnd.lowerBound]).lowercased()
        var rest = String(s[schemeEnd.upperBound...])
        if let q = rest.firstIndex(where: { $0 == "?" || $0 == "#" }) { rest = String(rest[..<q]) }
        var path = ""
        var authority = rest
        if let slash = rest.firstIndex(of: "/") { authority = String(rest[..<slash]); path = String(rest[rest.index(after: slash)...]) }
        var user: String?, pass: String?
        var hostPart = authority
        if let at = authority.lastIndex(of: "@") {
            let cred = String(authority[..<at]); hostPart = String(authority[authority.index(after: at)...])
            if let colon = cred.firstIndex(of: ":") {
                user = String(cred[..<colon]).removingPercentEncoding ?? String(cred[..<colon])
                let p = String(cred[cred.index(after: colon)...]); pass = p.removingPercentEncoding ?? p
            } else { user = cred.removingPercentEncoding ?? cred }
        }
        var host: String? = hostPart, port: Int?
        if let colon = hostPart.lastIndex(of: ":"), !hostPart.hasSuffix("]") {
            host = String(hostPart[..<colon]); port = Int(hostPart[hostPart.index(after: colon)...])
        }
        if host?.isEmpty == true { host = nil }
        let db = path.isEmpty ? nil : (path.removingPercentEncoding ?? path)
        return (scheme, user?.isEmpty == true ? nil : user, pass?.isEmpty == true ? nil : pass, host, port, db)
    }

    static func proposals(root: String) -> [(ConnectionConfig, password: String?)] {
        var env: [String: String] = [:]
        for name in [".env", ".env.local"] {
            if let t = try? String(contentsOfFile: (root as NSString).appendingPathComponent(name), encoding: .utf8) {
                env.merge(parse(t)) { _, new in new }
            }
        }
        return proposals(env: env, projectName: (root as NSString).lastPathComponent)
    }

    public static func proposals(env: [String: String], projectName: String) -> [(ConnectionConfig, password: String?)] {
        var out: [(ConnectionConfig, password: String?)] = []
        func add(kind: DatabaseKind, host: String?, port: Int?, user: String?, pass: String?, db: String?, tls: Bool = false) {
            let h = (host?.isEmpty ?? true) ? "127.0.0.1" : host!
            let p = port ?? kind.defaultPort(tls: tls)
            let u = (user?.isEmpty ?? true) ? (kind == .mysql ? "root" : "default") : user!
            let d = (db?.isEmpty ?? true) ? nil : db
            if out.contains(where: { $0.0.kind == kind && $0.0.host == h && $0.0.port == p && $0.0.user == u && $0.0.database == d }) { return }
            let name = "\(d ?? projectName) @ \(h) (\(kind == .mysql ? "MySQL" : "ClickHouse"))"
            out.append((ConnectionConfig(name: name, kind: kind, host: h, port: p, user: u, database: d, useTLS: tls), (pass?.isEmpty ?? true) ? nil : pass))
        }
        func kindForScheme(_ s: String) -> DatabaseKind? {
            if s.hasPrefix("mysql") || s.hasPrefix("mariadb") { return .mysql }
            if s.hasPrefix("clickhouse") { return .clickhouse }
            return nil
        }
        // Laravel
        let conn = (env["DB_CONNECTION"] ?? "").lowercased()
        if ["mysql", "mariadb"].contains(conn) || (conn.isEmpty && env["DB_HOST"] != nil && env["DB_DATABASE"] != nil) {
            add(kind: .mysql, host: env["DB_HOST"], port: env["DB_PORT"].flatMap { Int($0) }, user: env["DB_USERNAME"],
                pass: env["DB_PASSWORD"], db: env["DB_DATABASE"])
        } else if conn == "clickhouse" {
            add(kind: .clickhouse, host: env["DB_HOST"], port: env["DB_PORT"].flatMap { Int($0) }, user: env["DB_USERNAME"],
                pass: env["DB_PASSWORD"], db: env["DB_DATABASE"])
        }
        // URL style (Symfony DATABASE_URL, Laravel DB_URL)
        for key in ["DATABASE_URL", "DB_URL"] {
            if let v = env[key], let u = parseURL(v), let k = kindForScheme(u.scheme) {
                add(kind: k, host: u.host, port: u.port, user: u.user, pass: u.password, db: u.database, tls: u.scheme.hasSuffix("https"))
            }
        }
        // ClickHouse
        if env["CLICKHOUSE_HOST"] != nil || env["CLICKHOUSE_URL"] != nil {
            if let v = env["CLICKHOUSE_URL"], let u = parseURL(v) {
                let tls = u.scheme.hasSuffix("https")
                add(kind: .clickhouse, host: u.host, port: u.port, user: u.user, pass: u.password, db: u.database, tls: tls)
            }
            if let h = env["CLICKHOUSE_HOST"] {
                let tls = ["1", "true", "https"].contains((env["CLICKHOUSE_HTTPS"] ?? env["CLICKHOUSE_SECURE"] ?? "").lowercased())
                add(kind: .clickhouse, host: h, port: env["CLICKHOUSE_PORT"].flatMap { Int($0) },
                    user: env["CLICKHOUSE_USERNAME"] ?? env["CLICKHOUSE_USER"], pass: env["CLICKHOUSE_PASSWORD"],
                    db: env["CLICKHOUSE_DATABASE"] ?? env["CLICKHOUSE_DB"], tls: tls)
            }
        }
        return out
    }
}
