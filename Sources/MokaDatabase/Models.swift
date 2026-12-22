import Foundation
import MySQLNIO
import NIOCore

public enum DatabaseKind: String, Codable, CaseIterable, Sendable {
    case mysql, clickhouse   // MariaDB works via mysql

    public var displayName: String { self == .mysql ? "MySQL / MariaDB" : "ClickHouse" }

    /// Default port for the kind (HTTP(S) port for ClickHouse).
    public func defaultPort(tls: Bool) -> Int {
        switch self {
        case .mysql: return 3306
        case .clickhouse: return tls ? 8443 : 8123
        }
    }
}

public struct SSHTunnelConfig: Codable, Hashable, Sendable {
    public var host: String
    public var port: Int
    public var user: String
    public var identityFile: String?
    public init(host: String = "", port: Int = 22, user: String = "", identityFile: String? = nil) {
        self.host = host; self.port = port; self.user = user; self.identityFile = identityFile
    }
}

public enum DatabaseAuth: String, Codable, Sendable, CaseIterable { case password, vault, none }

public enum VaultSecretType: String, Codable, Sendable, CaseIterable { case dynamicRole, keyValue }

public struct VaultSettings: Codable, Hashable, Sendable {
    public var address: String
    public var secret: String
    public var tokenFile: String
    public var caCertificate: String
    public var namespace: String
    public var secretType: VaultSecretType
    public var usernameKey: String
    public var passwordKey: String

    public init(address: String = "", secret: String = "", tokenFile: String = "~/.vault-token",
                caCertificate: String = "", namespace: String = "", secretType: VaultSecretType = .dynamicRole,
                usernameKey: String = "username", passwordKey: String = "password") {
        self.address = address; self.secret = secret; self.tokenFile = tokenFile
        self.caCertificate = caCertificate; self.namespace = namespace; self.secretType = secretType
        self.usernameKey = usernameKey; self.passwordKey = passwordKey
    }
}

public struct ConnectionConfig: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var kind: DatabaseKind
    public var host: String
    public var port: Int
    public var user: String
    public var database: String?
    /// mysql: TLS; clickhouse: https.
    public var useTLS: Bool
    /// When false, certificates are not verified.
    public var tlsVerify: Bool
    public var ssh: SSHTunnelConfig?
    /// Refuse non-SELECT/SHOW/DESCRIBE/EXPLAIN/WITH statements client-side.
    public var readOnly: Bool
    /// e.g. "red" for production.
    public var color: String?
    /// Schemas shown in the tree (PhpStorm "Schemas" tab). nil = all schemas.
    public var schemaFilter: [String]? = nil
    /// How the connection gets its credentials; nil (old saved JSON) means user & password.
    public var authMode: DatabaseAuth? = nil
    /// Vault settings, used when `authMode == .vault`.
    public var vault: VaultSettings? = nil

    public var auth: DatabaseAuth { authMode ?? .password }

    public func showsSchema(_ name: String) -> Bool { schemaFilter.map { $0.contains(name) } ?? true }

    public init(id: UUID = UUID(), name: String, kind: DatabaseKind, host: String = "127.0.0.1", port: Int? = nil,
                user: String = "root", database: String? = nil, useTLS: Bool = false, tlsVerify: Bool = true,
                ssh: SSHTunnelConfig? = nil, readOnly: Bool = false, color: String? = nil) {
        self.id = id; self.name = name; self.kind = kind; self.host = host
        self.port = port ?? kind.defaultPort(tls: useTLS)
        self.user = user; self.database = database; self.useTLS = useTLS; self.tlsVerify = tlsVerify
        self.ssh = ssh; self.readOnly = readOnly; self.color = color
    }
}

public struct QueryResult: Sendable {
    public var columns: [String]
    public var columnTypes: [String]
    public var rows: [[String?]]
    public var affectedRows: Int?
    public var elapsed: TimeInterval
    public var truncated: Bool
    public var message: String?
    /// Number of warnings the server reported for the statement (MySQL); nil when unknown.
    public var warningCount: Int?
    /// "Level: Message" lines from `SHOW WARNINGS`.
    public var warnings: [String]
    /// All the bytes of the binary cells whose row text is only a placeholder ("<BLOB 300 bytes>"), by row and column,
    /// so that copies and exports are faithful.
    public var blobs: [Int: [Int: Data]] = [:]
    /// SQL keywords (DEFAULT) that cells stand for, by row and column: only in a copy of a grid with pending edits.
    var sqlKeywords: [Int: [Int: String]] = [:]
    /// Results that came before this one from the same statement (a CALL may return several).
    public var earlier: [QueryResult] = []

    public init(columns: [String] = [], columnTypes: [String] = [], rows: [[String?]] = [], affectedRows: Int? = nil,
                elapsed: TimeInterval = 0, truncated: Bool = false, message: String? = nil,
                warningCount: Int? = nil, warnings: [String] = []) {
        self.columns = columns; self.columnTypes = columnTypes; self.rows = rows
        self.affectedRows = affectedRows; self.elapsed = elapsed; self.truncated = truncated; self.message = message
        self.warningCount = warningCount; self.warnings = warnings
    }
}

public struct TableInfo: Hashable, Sendable {
    public enum Kind: String, Sendable { case table, view }
    public var name: String
    public var kind: Kind
    public var engine: String?
    public var rowsEstimate: Int?
    public init(name: String, kind: Kind = .table, engine: String? = nil, rowsEstimate: Int? = nil) {
        self.name = name; self.kind = kind; self.engine = engine; self.rowsEstimate = rowsEstimate
    }
}

public struct ColumnInfo: Hashable, Sendable {
    public var name: String
    public var type: String
    public var nullable: Bool
    /// "PRI", "MUL", "UNI" or nil.
    public var key: String?
    public var defaultValue: String?
    public var comment: String?
    /// The server numbers the rows.
    public var isAutoIncrement = false
    /// The value is computed from other columns; it cannot be written.
    public var isGenerated = false
    public init(name: String, type: String, nullable: Bool = true, key: String? = nil, defaultValue: String? = nil, comment: String? = nil,
                isAutoIncrement: Bool = false, isGenerated: Bool = false) {
        self.name = name; self.type = type; self.nullable = nullable; self.key = key
        self.defaultValue = defaultValue; self.comment = comment
        self.isAutoIncrement = isAutoIncrement; self.isGenerated = isGenerated
    }
}

public struct IndexInfo: Hashable, Sendable {
    public var name: String
    public var columns: [String]
    public var unique: Bool
    public var type: String?
    public init(name: String, columns: [String], unique: Bool, type: String? = nil) {
        self.name = name; self.columns = columns; self.unique = unique; self.type = type
    }
}

public enum DatabaseError: Error, LocalizedError, Sendable {
    case message(String)
    case readOnly(String)
    case cancelled
    case notConnected

    public var errorDescription: String? {
        switch self {
        case .message(let m): return m
        case .readOnly(let k): return "Connection is read-only: \(k) statements are not allowed."
        case .cancelled: return "Query cancelled."
        case .notConnected: return "Not connected."
        }
    }
}

public protocol DatabaseConnection: AnyObject, Sendable {
    var config: ConnectionConfig { get }
    /// False once the socket is known to be gone.
    var isOpen: Bool { get }
    /// Whether the server says this session has a transaction open (as of its last answer).
    var inTransaction: Bool { get }
    /// Something the user should know about how the session was opened, e.g. a protection the server does not offer.
    var sessionNotice: String? { get }
    /// Asks the server for a sign of life; throws when the session is gone or does not answer in time.
    func ping() async throws
    func execute(_ sql: String, maxRows: Int) async throws -> QueryResult
    /// Like `execute`, but runs in the given database context (nil = connection default / last `USE`).
    func execute(_ sql: String, maxRows: Int, database: String?) async throws -> QueryResult
    /// Like `execute(_:maxRows:database:)`, reporting per-statement progress through `onEvent`.
    func execute(_ sql: String, maxRows: Int, database: String?, onEvent: @escaping @Sendable (RunEvent) -> Void) async throws -> QueryResult
    func databases() async throws -> [String]
    func tables(in database: String) async throws -> [TableInfo]
    func columns(of table: String, in database: String) async throws -> [ColumnInfo]
    func indexes(of table: String, in database: String) async throws -> [IndexInfo]
    func createStatement(of table: String, in database: String) async throws -> String
    func foreignKeys(of table: String, in database: String) async throws -> [ForeignKey]
    /// Foreign keys of any table that point at this one.
    func referencingKeys(of table: String, in database: String) async throws -> [ForeignKey]
    func triggers(in database: String) async throws -> [TriggerInfo]
    func routines(in database: String) async throws -> [RoutineInfo]
    /// The CREATE statement of a routine or an event.
    func definition(of routine: RoutineInfo, in database: String) async throws -> String
    func definition(ofTrigger trigger: String, in database: String) async throws -> String
    /// Runs one query without a row limit and hands its rows over as they arrive.
    func stream(_ sql: String, database: String?, to sink: RowSink) async throws
    func cancelCurrentQuery() async
    func close() async
}

extension DatabaseConnection {
    public var isOpen: Bool { true }
    public var inTransaction: Bool { false }
    public var sessionNotice: String? { nil }
    public func ping() async throws {}

    /// Default: no events (test fakes and drivers that do not report progress).
    public func execute(_ sql: String, maxRows: Int, database: String?, onEvent: @escaping @Sendable (RunEvent) -> Void) async throws -> QueryResult {
        try await execute(sql, maxRows: maxRows, database: database)
    }
}

public enum DatabaseClient {
    /// The user and password to actually log in with, per the connection's auth mode, always asking Vault (no saved user).
    static func resolveCredentials(
        _ config: ConnectionConfig, password: String?,
        vault: (VaultSettings) async throws -> VaultCredentials = { try await VaultClient.credentials($0) }
    ) async throws -> (ConnectionConfig, String?) {
        switch config.auth {
        case .password: return (config, password)
        case .none: return (config, nil)
        case .vault:
            guard let settings = config.vault else { throw DatabaseError.message("Vault settings are missing for this connection.") }
            let creds = try await vault(settings)
            var resolved = config
            resolved.user = creds.username
            return (resolved, creds.password)
        }
    }

    /// True when the server refused the login (MySQL 1045 "Access denied for user", ClickHouse AUTHENTICATION_FAILED / code 516):
    /// stale Vault credentials look like this. Privilege errors (1044, 1142, 1227) are not login rejections.
    static func isCredentialRejection(_ error: Error) -> Bool {
        let m = error.localizedDescription.lowercased()
        if m.contains("access denied for user"), m.contains("(1045)") || m.contains("error 1045") { return true }
        return m.contains("authentication_failed") || m.contains("code: 516")
    }

    /// True when the socket itself is gone (a Vault lease expiring on MySQL closes the connection): the connection can never work again.
    static func isConnectionLost(_ error: Error) -> Bool {
        if let e = error as? DatabaseError, case .notConnected = e { return true }
        if let e = error as? MySQLError, case .closed = e { return true }
        if error is IOError || error is ChannelError { return true }
        let m = error.localizedDescription.lowercased()
        // Anchored to the drivers' own texts: server errors embed arbitrary text, so `contains` would misfire.
        return m.hasPrefix("connection closed") || m.hasPrefix("connection failed:") || m == "not connected."
    }

    public static func connect(_ original: ConnectionConfig, password originalPassword: String?) async throws -> DatabaseConnection {
        try await connectDetailed(original, password: originalPassword).connection
    }

    /// Like `resolveCredentials`, but for Vault reuses the user saved by an earlier connect while it has more than
    /// a minute left (`fresh` skips it), and saves a newly issued leased user. `reusedUntil` is set when a saved user is used.
    static func resolveVault(
        _ config: ConnectionConfig, password: String? = nil, fresh: Bool,
        cache: VaultCredentialCache = .keychain, now: Date = Date(),
        vault: (VaultSettings) async throws -> VaultCredentials = { try await VaultClient.credentials($0) }
    ) async throws -> (config: ConnectionConfig, password: String?, reusedUntil: Date?) {
        guard config.auth == .vault, let settings = config.vault else {
            let (c, p) = try await resolveCredentials(config, password: password, vault: vault)
            return (c, p, nil)
        }
        let key = VaultCredentialCache.key(settings)
        var reusedUntil: Date?
        let creds: VaultCredentials
        if !fresh, let saved = cache.load(key), let expires = saved.expires {
            if expires.timeIntervalSince(now) > VaultCredentialCache.margin {
                creds = saved; reusedUntil = expires
            } else {
                cache.delete(key)
                creds = try await vault(settings)
            }
        } else {
            creds = try await vault(settings)
        }
        if reusedUntil == nil, creds.expires != nil { cache.save(key, creds) }
        var resolved = config
        resolved.user = creds.username
        return (resolved, creds.password, reusedUntil)
    }

    /// Connects, reusing a saved Vault user when there is one. When the server refuses that saved user,
    /// it is deleted and Vault is asked once for a new one. `reusedUntil` tells Test Connection which user it got.
    static func connectDetailed(
        _ original: ConnectionConfig, password originalPassword: String?,
        cache: VaultCredentialCache = .keychain, now: Date = Date(),
        vault: (VaultSettings) async throws -> VaultCredentials = { try await VaultClient.credentials($0) },
        open: (ConnectionConfig, String?) async throws -> DatabaseConnection = { try await openResolved($0, password: $1) }
    ) async throws -> (connection: DatabaseConnection, reusedUntil: Date?) {
        let first = try await resolveVault(original, password: originalPassword, fresh: false, cache: cache, now: now, vault: vault)
        do {
            return (try await open(first.config, first.password), first.reusedUntil)
        } catch where first.reusedUntil != nil && isCredentialRejection(error) {
            if let settings = original.vault { cache.delete(VaultCredentialCache.key(settings)) }
            let next = try await resolveVault(original, password: originalPassword, fresh: true, cache: cache, now: now, vault: vault)
            return (try await open(next.config, next.password), nil)
        }
    }

    /// "saved Vault user, valid until 20:21" (the date too when it is not today).
    static func validUntilText(_ date: Date) -> String {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = Calendar.current.isDateInToday(date) ? .none : .short
        return "saved Vault user, valid until " + f.string(from: date)
    }

    /// Opens the driver (and SSH tunnel) with credentials already resolved.
    static func openResolved(_ config: ConnectionConfig, password: String?) async throws -> DatabaseConnection {
        var effective = config
        var tunnel: TunnelLease?
        if let ssh = config.ssh, !ssh.host.isEmpty {
            let t = try await TunnelPool.shared.lease(.init(ssh: ssh, host: config.host, port: config.port))
            tunnel = t
            effective.host = "127.0.0.1"
            effective.port = t.localPort
        }
        do {
            switch config.kind {
            case .mysql:
                let c = try await MySQLDriver.connect(effective, original: config, password: password, tunnel: tunnel)
                return c
            case .clickhouse:
                let c = ClickHouseDriver(config: effective, original: config, password: password, tunnel: tunnel)
                try await c.ping()
                return c
            }
        } catch {
            tunnel?.close()
            throw error
        }
    }
}

extension String {
    /// Quote an identifier with backticks.
    var sqlIdent: String { "`" + replacingOccurrences(of: "`", with: "``") + "`" }
    /// Single-quoted SQL string literal.
    var sqlLiteral: String {
        "'" + replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'"
    }
}
