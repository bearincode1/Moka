import Foundation

/// Owns live connections and schema caches for a panel; shared by the tree and consoles.
@MainActor
final class DatabaseService {
    let store: ConnectionStore
    private var live: [UUID: DatabaseConnection] = [:]
    private var connecting: [UUID: Task<DatabaseConnection, Error>] = [:]
    private var schemas: [UUID: SchemaCache] = [:]
    /// Fired after connect / disconnect (UI refresh).
    var onStateChange: ((UUID) -> Void)?

    init(store: ConnectionStore) { self.store = store }

    /// Tests: registers an already-open connection so consoles run against a fake.
    func injectLiveConnectionForTesting(_ c: DatabaseConnection, for id: UUID) { live[id] = c }

    func isConnected(_ id: UUID) -> Bool { live[id] != nil }
    func liveConnection(_ id: UUID) -> DatabaseConnection? { live[id] }

    func schema(for id: UUID) -> SchemaCache {
        if let s = schemas[id] { return s }
        let s = SchemaCache(); schemas[id] = s; return s
    }

    func connection(for id: UUID) async throws -> DatabaseConnection {
        if let c = live[id] { return c }
        if let t = connecting[id] { return try await t.value }
        guard let config = store.connection(id: id) else { throw DatabaseError.message("Connection no longer exists.") }
        let password: String? = config.auth == .password ? PasswordStore.load(for: id) : nil
        let hook = connectForTesting
        let task = Task { () -> DatabaseConnection in
            if let hook { return try await hook(config) }
            return try await DatabaseClient.connect(config, password: password)
        }
        connecting[id] = task
        defer { connecting[id] = nil }
        let c = try await task.value
        live[id] = c
        onStateChange?(id)
        return c
    }

    /// Tests: replaces the real connect (called with the stored config).
    var connectForTesting: ((ConnectionConfig) async throws -> DatabaseConnection)?

    /// Drops the stale connection the caller saw and opens a fresh one (re-fetching Vault credentials).
    /// When another caller already replaced it, that newer connection is reused instead of being closed.
    func reconnect(_ id: UUID, replacing stale: DatabaseConnection) async throws -> DatabaseConnection {
        if let current = live[id], current !== stale { return current }
        if live[id] != nil { await disconnect(id) }
        return try await connection(for: id)
    }

    /// Evicts a connection found dead (dropped socket), so the next use connects fresh. Does nothing when it was already replaced.
    func markDead(_ id: UUID, ifCurrent conn: DatabaseConnection) async {
        guard live[id] === conn else { return }
        live[id] = nil
        await conn.close()
        schemas[id]?.clear()
        onStateChange?(id)
    }

    func disconnect(_ id: UUID) async {
        connecting[id]?.cancel()
        if let c = live.removeValue(forKey: id) { await c.close() }
        schemas[id]?.clear()
        onStateChange?(id)
    }

    func shutdown() async {
        let all = live; live = [:]
        for (_, c) in all { await c.close() }
    }
}
