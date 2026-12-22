import Foundation

/// Whether each statement is committed as it runs, or only when the user says so.
enum CommitMode: Equatable, CaseIterable {
    case auto, manual
    var title: String { self == .auto ? "Auto Commit" : "Manual Commit" }
}

/// Why a run stopped, as the user should read it.
struct SessionFailure: Error {
    var message: String
    /// The driver already reported it as a run event.
    var reported: Bool
    var cancelled = false
}

/// One console's side of the server: opens its session when first needed, keeps its commit mode, and says whether a
/// transaction is open.
@MainActor
final class ConsoleSession {
    private let service: DatabaseService
    private let id = UUID()
    /// Connection events for the Output log ("Connected to …").
    var onNotice: ((String) -> Void)?
    /// The mode the user chose; it reaches the server with the next statement.
    private(set) var mode: CommitMode = .auto
    /// The connection whose `autocommit` was last set, and to what (a new session always starts in auto).
    private var applied: (connection: ObjectIdentifier, mode: CommitMode)?

    init(service: DatabaseService) { self.service = service }

    var connection: DatabaseConnection? { service.session(of: id) }
    /// Whether the server has a transaction open in this session.
    var inTransaction: Bool { connection?.inTransaction ?? false }

    /// Transactions exist on MySQL connections that may write.
    static func hasTransactions(_ c: ConnectionConfig?) -> Bool { c.map { $0.kind == .mysql && !$0.readOnly } ?? false }

    /// The open session on a data source, in the chosen commit mode.
    func open(_ source: UUID) async throws -> DatabaseConnection {
        let config = service.store.connection(id: source)
        var got: (connection: DatabaseConnection, opening: DatabaseService.Opening)
        do { got = try await service.session(of: id, on: source) }
        catch where config?.auth == .vault && DatabaseClient.isCredentialRejection(error) {
            // The server refused freshly fetched Vault credentials: fetch again once more before giving up.
            got = try await service.session(of: id, on: source)
        }
        if got.opening != .reused {
            wrote = false
            announce(got.connection, got.opening, name: config?.name ?? "")
        }
        try await applyMode(to: got.connection)
        return got.connection
    }

    private func announce(_ c: DatabaseConnection, _ opening: DatabaseService.Opening, name: String) {
        onNotice?(opening == .reopened ? "Reconnected to \(name): the server had closed the idle session." : "Connected to \(name)")
        if let notice = c.sessionNotice { onNotice?(notice) }
    }

    private func applyMode(to c: DatabaseConnection) async throws {
        guard Self.hasTransactions(c.config) else { return }
        let current = applied.flatMap { $0.connection == ObjectIdentifier(c) ? $0.mode : nil } ?? .auto
        guard current != mode else { return }
        _ = try await c.execute("SET autocommit = \(mode == .auto ? 1 : 0)", maxRows: 1)
        applied = (ObjectIdentifier(c), mode)
    }

    func setMode(_ m: CommitMode) { mode = m }

    /// A statement that writes ran and its transaction is still open: closing the session would undo it.
    var hasUncommittedWork: Bool { wrote && inTransaction }
    private var wrote = false

    /// Notes a statement that finished in this session.
    func finished(_ sql: String) {
        guard inTransaction else { wrote = false; return }
        let opens = ["start", "begin", "set", "savepoint"].contains(SQLText.firstKeyword(sql) ?? "")
        if !opens, !SQLText.isReadOnly(sql) { wrote = true }
    }

    /// Runs a script in this session. Vault credentials the server no longer accepts are fetched again and the script run
    /// once more, but only when no statement has run yet: a script is never replayed.
    func execute(_ sql: String, maxRows: Int, database: String?, on source: UUID,
                 onEvent: @escaping @Sendable (RunEvent) -> Void) async throws -> (result: QueryResult, connection: DatabaseConnection) {
        let failed = Flag(), finished = Flag()
        let report: @Sendable (RunEvent) -> Void = { e in
            if case .failed = e { failed.set() }
            if case .finished = e { finished.set() }
            onEvent(e)
        }
        var used: DatabaseConnection?
        var retryFailed = false
        do {
            let conn = try await open(source)
            // Cancelled while connecting: nothing may run any more.
            try Task.checkCancellation()
            used = conn
            defer { service.touchSession(of: id) }
            do {
                return (try await conn.execute(sql, maxRows: maxRows, database: database, onEvent: report), conn)
            } catch where !finished.isSet && service.store.connection(id: source)?.auth == .vault && DatabaseClient.isCredentialRejection(error) {
                used = nil
                await service.markDead(source, ifCurrent: conn)
                let fresh: DatabaseConnection
                do { fresh = try await open(source) } catch { retryFailed = true; throw error }
                used = fresh
                return (try await fresh.execute(sql, maxRows: maxRows, database: database, onEvent: report), fresh)
            }
        } catch {
            throw await failure(error, on: used, source: source, reported: failed.isSet && !retryFailed)
        }
    }

    /// Submits grid edits. They join a transaction that is already open (or manual mode) instead of committing it.
    func submit(_ statements: [EditStatement], on source: UUID) async throws -> SubmitReport {
        let conn = try await open(source)
        defer { service.touchSession(of: id) }
        do {
            let report = try await TableEditExecutor.submit(statements, on: conn, keepOpen: mode == .manual)
            wrote = conn.inTransaction
            return report
        }
        catch {
            let f = await failure(error, on: conn, source: source, reported: false)
            throw f.cancelled ? DatabaseError.cancelled : DatabaseError.message(f.message)
        }
    }

    /// Runs a query without a row limit and writes its rows to a file. The file appears only when it is complete.
    func export(_ sql: String, database: String?, on source: UUID, to file: FullExport) async throws {
        var used: DatabaseConnection?
        do {
            let conn = try await open(source)
            try Task.checkCancellation()
            used = conn
            defer { service.touchSession(of: id) }
            try await conn.stream(sql, database: database, to: file.sink)
            try await Task.detached { try file.finish() }.value
        } catch {
            file.discard()
            throw await failure(error, on: used, source: source, reported: false)
        }
    }

    /// Turns an error into what the user reads, and forgets a connection that is gone.
    private func failure(_ error: Error, on conn: DatabaseConnection?, source: UUID, reported: Bool) async -> SessionFailure {
        if error is CancellationError { return SessionFailure(message: "Cancelled.", reported: reported, cancelled: true) }
        if case .cancelled? = error as? DatabaseError { return SessionFailure(message: "Cancelled.", reported: reported, cancelled: true) }
        var message = error.localizedDescription
        if let conn, DatabaseClient.isConnectionLost(error) || !conn.isOpen {
            // The socket is gone; never re-run the statement (the server may have run it). The next run connects fresh.
            if conn.inTransaction { message += " The open transaction was rolled back." }
            await service.markDead(source, ifCurrent: conn)
            message += " Run again to reconnect."
        }
        return SessionFailure(message: message, reported: reported)
    }

    /// Commits or rolls back the open transaction.
    func endTransaction(commit: Bool) async throws {
        guard let conn = connection else { return }
        _ = try await conn.execute(commit ? "COMMIT" : "ROLLBACK", maxRows: 1)
        wrote = false
        service.touchSession(of: id)
    }

    /// Closes the session; the server rolls back what was not committed.
    func close() async { await service.closeSession(of: id) }

    /// Drops the socket under a query that does not react to a cancel.
    func abandon() async {
        guard let conn = connection else { return }
        await conn.close()
    }
}

/// Set once from any thread.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
