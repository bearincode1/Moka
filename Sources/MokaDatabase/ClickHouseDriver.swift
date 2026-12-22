import Foundation

final class ClickHouseDriver: DatabaseConnection, @unchecked Sendable {
    let config: ConnectionConfig
    private let endpoint: ConnectionConfig   // host/port possibly rewritten to the SSH tunnel
    private let password: String
    private var tunnel: TunnelLease?
    private let session: URLSession
    private let delegate: TrustDelegate
    private let stateLock = NSLock()
    private var currentQueryID: String?
    private var currentTask: Task<(Data, URLResponse), Error>?

    private final class TrustDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
        let verify: Bool
        init(verify: Bool) { self.verify = verify }
        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            if !verify, challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
               let trust = challenge.protectionSpace.serverTrust {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
        }
    }

    init(config effective: ConnectionConfig, original config: ConnectionConfig, password: String?, tunnel: TunnelLease?) {
        self.config = config
        self.endpoint = effective
        self.password = password ?? ""
        self.tunnel = tunnel
        self.delegate = TrustDelegate(verify: config.tlsVerify)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 3600
        cfg.timeoutIntervalForResource = 24 * 3600
        cfg.httpMaximumConnectionsPerHost = 4
        self.session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
    }

    // MARK: Requests

    func baseURL(params: [(String, String)]) -> URL {
        var c = URLComponents()
        c.scheme = config.useTLS ? "https" : "http"
        c.host = endpoint.host
        c.port = endpoint.port
        c.path = "/"
        c.queryItems = params.map { URLQueryItem(name: $0.0, value: $0.1) }
        return c.url!
    }

    private func setCurrent(_ id: String?, _ task: Task<(Data, URLResponse), Error>?) {
        stateLock.lock(); currentQueryID = id; currentTask = task; stateLock.unlock()
    }
    private func getCurrent() -> (String?, Task<(Data, URLResponse), Error>?) {
        stateLock.lock(); defer { stateLock.unlock() }
        return (currentQueryID, currentTask)
    }

    struct RawResponse { var data: Data; var summary: [String: String] }

    func send(_ sql: String, params: [(String, String)], queryID: String? = nil, timeout: TimeInterval? = nil) async throws -> RawResponse {
        var req = URLRequest(url: baseURL(params: params))
        if let timeout { req.timeoutInterval = timeout }
        req.httpMethod = "POST"
        req.httpBody = Data(sql.utf8)
        req.setValue(config.user, forHTTPHeaderField: "X-ClickHouse-User")
        req.setValue(password, forHTTPHeaderField: "X-ClickHouse-Key")
        req.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        let task = Task { try await session.data(for: req) }
        if let queryID { setCurrent(queryID, task) }
        defer { if queryID != nil { setCurrent(nil, nil) } }
        let data: Data, response: URLResponse
        do {
            (data, response) = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch let e as URLError where e.code == .cancelled {
            throw DatabaseError.cancelled
        } catch let e as URLError {
            throw DatabaseError.message("ClickHouse connection failed: \(e.localizedDescription)")
        }
        guard let http = response as? HTTPURLResponse else { throw DatabaseError.message("Invalid response") }
        if http.statusCode != 200 {
            throw ClickHouseDriver.parseError(data, status: http.statusCode)
        }
        var summary: [String: String] = [:]
        if let s = http.value(forHTTPHeaderField: "X-ClickHouse-Summary"),
           case let .object(items)? = try? JSONLite.parse(s) {
            for (k, v) in items { summary[k] = v.display ?? "" }
        }
        return RawResponse(data: data, summary: summary)
    }

    static func parseError(_ data: Data, status: Int) -> DatabaseError {
        var text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return .message("ClickHouse HTTP \(status)") }
        if let inFormat = exceptionInOutputFormat(text) { text = inFormat }
        if let r = text.range(of: " (version ", options: .backwards) { text = String(text[..<r.lowerBound]) }
        if text.contains("QUERY_WAS_CANCELLED") || text.hasPrefix("Code: 394") { return .cancelled }
        if text.hasPrefix("Code: "), let r = text.range(of: "DB::Exception: ") {
            text = String(text[r.upperBound...])
        }
        return .message(text)
    }

    /// Newer servers write the exception inside the requested output format
    /// (`http_write_exception_in_output_format`): for JSONCompactEachRow that is
    /// empty name/type rows followed by `["Code: …"]`, for JSON formats an
    /// `{"exception": "Code: …"}` object. Returns the plain message, if any.
    static func exceptionInOutputFormat(_ text: String) -> String? {
        guard text.hasPrefix("[") || text.hasPrefix("{") else { return nil }
        for line in text.split(whereSeparator: \.isNewline).reversed() {
            guard let v = try? JSONLite.parse(String(line)) else { continue }
            switch v {
            case .array(let a):
                if let s = a.compactMap({ $0.display }).first(where: { $0.contains("Exception") || $0.hasPrefix("Code: ") }) { return s }
            case .object(let items):
                for (k, val) in items where k == "exception" { if let s = val.display { return s } }
            default: break
            }
        }
        return nil
    }

    // MARK: Parsing

    struct Parsed { var columns: [String]; var types: [String]; var rows: [[String?]]; var truncated: Bool }

    /// Parses `JSONCompactEachRowWithNamesAndTypes` output.
    static func parseResult(_ data: Data, maxRows: Int) throws -> Parsed {
        guard !data.isEmpty else { return Parsed(columns: [], types: [], rows: [], truncated: false) }
        var lines = data.split(separator: 10, omittingEmptySubsequences: true).makeIterator()
        func parseLine(_ l: Data.SubSequence) throws -> [JSONLite] {
            guard case .array(let a) = try JSONLite.parse(String(decoding: l, as: UTF8.self)) else {
                throw DatabaseError.message("Unexpected ClickHouse response")
            }
            return a
        }
        guard let h1 = lines.next(), let h2 = lines.next() else {
            throw DatabaseError.message("Unexpected ClickHouse response: \(String(decoding: data.prefix(200), as: UTF8.self))")
        }
        let names = try parseLine(h1).map { $0.display ?? "" }
        let types = try parseLine(h2).map { $0.display ?? "" }
        var rows: [[String?]] = []
        var truncated = false
        while let l = lines.next() {
            if rows.count >= maxRows { truncated = true; break }
            rows.append(try parseLine(l).map { $0.display })
        }
        return Parsed(columns: names, types: types, rows: rows, truncated: truncated)
    }

    // MARK: DatabaseConnection

    /// An unreachable server must not leave the caller waiting as long as a query may take.
    func ping() async throws { _ = try await send("SELECT 1", params: dbParams(config.database), timeout: 15) }

    /// Read-only connections say so with every query. Level 2 refuses writes and still allows the settings sent here.
    static func readOnlyParameters(for config: ConnectionConfig) -> [(String, String)] { config.readOnly ? [("readonly", "2")] : [] }

    private func dbParams(_ db: String?) -> [(String, String)] {
        if let db, !db.isEmpty { return [("database", db)] }
        return []
    }

    func execute(_ sql: String, maxRows: Int) async throws -> QueryResult {
        try await execute(sql, maxRows: maxRows, database: nil)
    }

    func execute(_ sql: String, maxRows: Int, database: String?) async throws -> QueryResult {
        try await execute(sql, maxRows: maxRows, database: database, onEvent: { _ in })
    }

    func execute(_ sql: String, maxRows: Int, database: String?, onEvent: @escaping @Sendable (RunEvent) -> Void) async throws -> QueryResult {
        try await ScriptRunner.run(sql, config: config, database: database ?? config.database, sendsUse: false, onEvent: onEvent) { stmt, db in
            try await self.runOne(stmt, database: db, maxRows: maxRows)
        }
    }

    private func runOne(_ stmt: String, database: String?, maxRows: Int) async throws -> QueryResult {
        let start = Date()
        let qid = UUID().uuidString.lowercased()
        var params = dbParams(database)
        params += [("default_format", "JSONCompactEachRowWithNamesAndTypes"),
                   ("max_result_rows", String(maxRows + 1)), ("result_overflow_mode", "break"),
                   ("query_id", qid), ("wait_end_of_query", "1")] + Self.readOnlyParameters(for: config)
        let raw = try await send(stmt, params: params, queryID: qid)
        let parsed = try ClickHouseDriver.parseResult(raw.data, maxRows: maxRows)
        var r = QueryResult(columns: parsed.columns, columnTypes: parsed.types, rows: parsed.rows,
                            elapsed: Date().timeIntervalSince(start), truncated: parsed.truncated)
        if parsed.columns.isEmpty {
            r.affectedRows = raw.summary["written_rows"].flatMap { Int($0) }
            r.message = "OK"
        }
        return r
    }

    private func query(_ sql: String) async throws -> [[String?]] {
        let raw = try await send(sql, params: [("default_format", "JSONCompactEachRowWithNamesAndTypes")])
        return try ClickHouseDriver.parseResult(raw.data, maxRows: .max).rows
    }

    func databases() async throws -> [String] {
        try await query("SELECT name FROM system.databases ORDER BY name").compactMap { $0.first ?? nil }
    }

    func tables(in database: String) async throws -> [TableInfo] {
        try await query("SELECT name, engine, total_rows FROM system.tables WHERE database = \(database.sqlLiteral) ORDER BY name").map { r in
            let engine = r[1] ?? ""
            let isView = engine.hasSuffix("View")
            return TableInfo(name: r[0] ?? "", kind: isView ? .view : .table, engine: engine, rowsEstimate: r[2].flatMap { Int($0) })
        }
    }

    func columns(of table: String, in database: String) async throws -> [ColumnInfo] {
        try await query("""
            SELECT name, type, is_in_primary_key, is_in_sorting_key, default_expression, comment FROM system.columns \
            WHERE database = \(database.sqlLiteral) AND table = \(table.sqlLiteral) ORDER BY position
            """).map { r in
            let type = r[1] ?? ""
            let key: String? = r[2] == "1" ? "PRI" : (r[3] == "1" ? "MUL" : nil)
            let def = (r[4] ?? "").isEmpty ? nil : r[4]
            let comment = (r[5] ?? "").isEmpty ? nil : r[5]
            return ColumnInfo(name: r[0] ?? "", type: type, nullable: type.hasPrefix("Nullable("), key: key, defaultValue: def, comment: comment)
        }
    }

    func indexes(of table: String, in database: String) async throws -> [IndexInfo] {
        let rows = try await query("SELECT sorting_key, primary_key, engine FROM system.tables WHERE database = \(database.sqlLiteral) AND name = \(table.sqlLiteral)")
        var result: [IndexInfo] = []
        func cols(_ s: String?) -> [String] {
            (s ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        if let r = rows.first {
            let pk = cols(r[1]), sk = cols(r[0])
            if !pk.isEmpty { result.append(IndexInfo(name: "PRIMARY KEY", columns: pk, unique: false, type: r[2])) }
            if !sk.isEmpty && sk != pk { result.append(IndexInfo(name: "ORDER BY", columns: sk, unique: false, type: r[2])) }
        }
        return result
    }

    func createStatement(of table: String, in database: String) async throws -> String {
        let rows = try await query("SHOW CREATE TABLE \(database.sqlIdent).\(table.sqlIdent)")
        return rows.first?.first.flatMap { $0 } ?? ""
    }

    func cancelCurrentQuery() async {
        let (qid, task) = getCurrent()
        guard let qid else { return }
        _ = try? await send("KILL QUERY WHERE query_id = \(qid.sqlLiteral)", params: [])
        // Give the server a moment to abort; then drop the HTTP request if it is still pending.
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        task?.cancel()
    }

    func close() async {
        session.invalidateAndCancel()
        tunnel?.close(); tunnel = nil
    }
}
