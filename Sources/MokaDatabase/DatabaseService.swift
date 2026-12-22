import Foundation

/// Owns the server sessions and schema caches of a panel; shared by the tree and the consoles.
///
/// Each data source has one session for metadata (the tree, completion), and each console has a session of its own, so the
/// schema, the transaction and the running query of one console never touch another's.
@MainActor
final class DatabaseService {
    let store: ConnectionStore
    /// The metadata session of each data source.
    private var live: [UUID: DatabaseConnection] = [:]
    private var connecting: [UUID: Task<DatabaseConnection, Error>] = [:]
    private var schemas: [UUID: SchemaCache] = [:]

    private struct Session { var source: UUID; var connection: DatabaseConnection; var lastUsed: Date }
    /// The sessions of the consoles, by console.
    private var sessions: [UUID: Session] = [:]
    /// Tests: connections that serve as the metadata session and as the session of every console.
    private var shared: [UUID: DatabaseConnection] = [:]
    /// A console session unused for longer than this is checked before it runs anything: servers and firewalls drop idle ones.
    var idleBeforePing: TimeInterval = 30

    /// Fired after connect / disconnect (UI refresh).
    var onStateChange: ((UUID) -> Void)?

    init(store: ConnectionStore) { self.store = store }

    /// Tests: registers an already-open connection so consoles run against a fake.
    func injectLiveConnectionForTesting(_ c: DatabaseConnection, for id: UUID) { live[id] = c; shared[id] = c }
    /// Tests: replaces the real connect (called with the stored config).
    var connectForTesting: ((ConnectionConfig) async throws -> DatabaseConnection)?

    func isConnected(_ id: UUID) -> Bool { live[id] != nil || sessions.values.contains { $0.source == id } }

    func schema(for id: UUID) -> SchemaCache {
        if let s = schemas[id] { return s }
        let s = SchemaCache(); schemas[id] = s; return s
    }

    private func open(_ id: UUID) async throws -> DatabaseConnection {
        guard let config = store.connection(id: id) else { throw DatabaseError.message("Connection no longer exists.") }
        if let hook = connectForTesting { return try await hook(config) }
        let password: String? = config.auth == .password ? PasswordStore.load(for: id) : nil
        return try await DatabaseClient.connect(config, password: password)
    }

    // MARK: Metadata session

    /// The open metadata session, if there is one.
    func liveConnection(_ id: UUID) -> DatabaseConnection? { live[id] }

    /// The metadata session, opened when needed.
    func connection(for id: UUID) async throws -> DatabaseConnection {
        if let c = live[id] {
            if c.isOpen { return c }
            await markDead(id, ifCurrent: c)
        }
        if let t = connecting[id] { return try await t.value }
        let task = Task { try await self.open(id) }
        connecting[id] = task
        defer { connecting[id] = nil }
        let c = try await task.value
        live[id] = c
        onStateChange?(id)
        return c
    }

    /// Drops the stale connection the caller saw and opens a fresh one (re-fetching Vault credentials).
    /// When another caller already replaced it, that newer connection is reused instead of being closed.
    func reconnect(_ id: UUID, replacing stale: DatabaseConnection) async throws -> DatabaseConnection {
        if let current = live[id], current !== stale { return current }
        if live[id] != nil { await disconnect(id) }
        return try await connection(for: id)
    }

    /// Evicts a connection found dead (dropped socket), so the next use connects fresh. Does nothing when it was already replaced.
    func markDead(_ id: UUID, ifCurrent conn: DatabaseConnection) async {
        let wasMetadata = live[id] === conn
        guard wasMetadata || sessions.values.contains(where: { $0.connection === conn }) else { return }
        if wasMetadata { live[id] = nil; schemas[id]?.clear() }
        if shared[id] === conn { shared[id] = nil }
        sessions = sessions.filter { $0.value.connection !== conn }
        await conn.close()
        onStateChange?(id)
    }

    /// The tables of a data source may have changed.
    var onSchemaChange: ((UUID) -> Void)?
    /// A console created, altered or dropped something: what is remembered about the data source is asked for again.
    func schemaChanged(_ id: UUID) {
        schemas[id]?.clear()
        onSchemaChange?(id)
    }

    // MARK: Console sessions

    /// How a console got its session.
    enum Opening: Equatable { case reused, opened, reopened }

    /// The open session of a console, if there is one.
    func session(of console: UUID) -> DatabaseConnection? { sessions[console]?.connection }

    /// The session of a console on a data source, opened when needed. A session the server dropped while idle is replaced,
    /// except when it had a transaction open: what the user is about to run may count on it, so that is an error instead.
    func session(of console: UUID, on id: UUID) async throws -> (connection: DatabaseConnection, opening: Opening) {
        var opening = Opening.opened
        if let s = sessions[console] {
            if s.source != id {
                await closeSession(of: console)
            } else if await isAlive(s) {
                sessions[console]?.lastUsed = Date()
                return (s.connection, .reused)
            } else {
                let lostWork = s.connection.inTransaction
                await markDead(id, ifCurrent: s.connection)
                if lostWork {
                    throw DatabaseError.message("The server closed this session and rolled back its open transaction. Nothing was run.")
                }
                opening = .reopened
            }
        }
        let c: DatabaseConnection
        if let s = shared[id] { c = s; opening = .reused } else { c = try await open(id) }
        sessions[console] = Session(source: id, connection: c, lastUsed: Date())
        onStateChange?(id)
        return (c, opening)
    }

    private func isAlive(_ s: Session) async -> Bool {
        guard s.connection.isOpen else { return false }
        guard Date().timeIntervalSince(s.lastUsed) > idleBeforePing else { return true }
        do { try await s.connection.ping(); return true } catch { return false }
    }

    /// Notes that a console's session was in use until now.
    func touchSession(of console: UUID) { sessions[console]?.lastUsed = Date() }

    /// Closes a console's session (its open transaction, if any, is rolled back by the server).
    func closeSession(of console: UUID) async {
        guard let s = sessions.removeValue(forKey: console) else { return }
        guard !uses(s.connection) else { return }
        await s.connection.close()
        onStateChange?(s.source)
    }

    private func uses(_ c: DatabaseConnection) -> Bool {
        live.values.contains { $0 === c } || sessions.values.contains { $0.connection === c }
    }

    // MARK: Closing

    /// Closes every session of a data source.
    func disconnect(_ id: UUID) async {
        connecting[id]?.cancel()
        var all = sessions.values.filter { $0.source == id }.map(\.connection)
        sessions = sessions.filter { $0.value.source != id }
        shared[id] = nil
        if let c = live.removeValue(forKey: id) { all.append(c) }
        schemas[id]?.clear()
        await Self.close(all)
        onStateChange?(id)
    }

    func shutdown() async {
        let all = Array(live.values) + sessions.values.map(\.connection)
        live = [:]; sessions = [:]; shared = [:]
        await Self.close(all)
    }

    /// Closes connections once each, even when listed twice.
    private static func close(_ all: [DatabaseConnection]) async {
        var seen = Set<ObjectIdentifier>()
        for c in all where seen.insert(ObjectIdentifier(c)).inserted { await c.close() }
    }
}
