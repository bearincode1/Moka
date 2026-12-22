import Foundation

/// Tiny async mutex: serialises statements on one connection.
final class AsyncLock: @unchecked Sendable {
    private let lock = NSLock()
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock()
            if locked { waiters.append(c); lock.unlock() } else { locked = true; lock.unlock(); c.resume() }
        }
    }
    func release() {
        lock.lock()
        if waiters.isEmpty { locked = false; lock.unlock() }
        else { let c = waiters.removeFirst(); lock.unlock(); c.resume() }
    }
    func withLock<T>(_ body: () async throws -> T) async rethrows -> T {
        await acquire(); defer { release() }
        return try await body()
    }
}

/// Progress of a script run, one `started` and then `finished` or `failed` per statement.
public enum RunEvent: Sendable {
    case started(index: Int, sql: String, database: String?)
    case finished(index: Int, result: QueryResult)
    case failed(index: Int, message: String)
    case info(String)
}

/// Runs a multi-statement script statement by statement; returns the last statement's result
/// with a message summarising earlier ones.
enum ScriptRunner {
    static func useTarget(_ stmt: String) -> String? {
        let t = stmt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let re = try? NSRegularExpression(pattern: #"^use\s+(`(?:[^`]|``)+`|[A-Za-z0-9_$]+)\s*$"#, options: [.caseInsensitive]),
              let m = re.firstMatch(in: t, range: NSRange(location: 0, length: (t as NSString).length)) else { return nil }
        var name = (t as NSString).substring(with: m.range(at: 1))
        if name.hasPrefix("`") { name = String(name.dropFirst().dropLast()).replacingOccurrences(of: "``", with: "`") }
        return name
    }

    /// - Parameters:
    ///   - sendsUse: whether `USE x` is forwarded to the server (MySQL) or only tracked client-side (ClickHouse).
    ///   - run: executes one statement within the given database context.
    static func run(_ sql: String, config: ConnectionConfig, database: String?, sendsUse: Bool,
                    onEvent: @Sendable (RunEvent) -> Void = { _ in },
                    run: (String, String?) async throws -> QueryResult) async throws -> QueryResult {
        let statements = SQLText.split(sql)
        guard !statements.isEmpty else { return QueryResult(message: "Nothing to execute.") }
        if config.readOnly, let bad = statements.first(where: { !SQLText.isReadOnly($0) }) {
            throw DatabaseError.readOnly(SQLText.firstKeyword(bad)?.uppercased() ?? "this")
        }
        var db = database
        var last = QueryResult()
        var summaries: [String] = []
        var elapsed: TimeInterval = 0
        for (i, stmt) in statements.enumerated() {
            do {
                if let target = useTarget(stmt) {
                    db = target
                    onEvent(.started(index: i, sql: stmt, database: db))
                    if sendsUse { last = try await run(stmt, db) } else { last = QueryResult(message: "Database changed to \(target)") }
                    if !sendsUse { last.message = "Database changed to \(target)" }
                    onEvent(.info("Database changed to \(target)"))
                } else {
                    onEvent(.started(index: i, sql: stmt, database: db))
                    last = try await run(stmt, db)
                }
                onEvent(.finished(index: i, result: last))
            } catch DatabaseError.cancelled {
                // The user asked for this: it is news, not an error.
                onEvent(.info("Statement \(i + 1) was cancelled."))
                throw DatabaseError.cancelled
            } catch let e as DatabaseError {
                onEvent(.failed(index: i, message: e.localizedDescription))
                if statements.count > 1 { throw DatabaseError.message("Statement \(i + 1) of \(statements.count) failed: \(e.localizedDescription)") }
                throw e
            } catch {
                onEvent(.failed(index: i, message: error.localizedDescription))
                if statements.count > 1 { throw DatabaseError.message("Statement \(i + 1) of \(statements.count) failed: \(error.localizedDescription)") }
                throw error
            }
            elapsed += last.elapsed
            if i < statements.count - 1 {
                let head = stmt.split(whereSeparator: \.isWhitespace).prefix(2).joined(separator: " ")
                var s = "\(i + 1). \(head.count > 40 ? String(head.prefix(40)) + "…" : head): "
                if !last.columns.isEmpty { s += "\(last.rows.count) rows" }
                else if let a = last.affectedRows { s += "\(a) rows affected" }
                else { s += "OK" }
                summaries.append(s)
            }
        }
        last.elapsed = elapsed
        if !summaries.isEmpty {
            last.message = "Ran \(statements.count) statements. " + summaries.joined(separator: "; ") + (last.message.map { "; " + $0 } ?? "")
        }
        return last
    }
}
