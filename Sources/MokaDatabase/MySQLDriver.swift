import Foundation
import MySQLNIO
import NIOCore
import NIOPosix
import NIOSSL

/// One shared single-thread event loop group for all MySQL connections.
enum MySQLLoop {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _group: MultiThreadedEventLoopGroup?
    static var group: MultiThreadedEventLoopGroup {
        lock.lock(); defer { lock.unlock() }
        if let g = _group { return g }
        let g = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        _group = g
        return g
    }
}

/// COM_QUERY that captures column metadata even for empty result sets and the OK packet's affected rows.
final class MySQLTextCommand: MySQLCommand, @unchecked Sendable {
    let sql: String
    let maxRows: Int
    private enum State { case ready, columns(Int), rows, done }
    private var state: State = .ready

    var columns: [MySQLProtocol.ColumnDefinition41] = []
    var rows: [[String?]] = []
    var truncated = false
    var affectedRows: Int?
    var warningsCount: Int?
    var info: String = ""

    init(sql: String, maxRows: Int) { self.sql = sql; self.maxRows = maxRows }

    /// Warning count from the packet that ends a result set. `payload` includes the 0xFE header byte.
    /// Classic EOF: 0xFE, warnings int<2>, status int<2>. With CLIENT_DEPRECATE_EOF it is an OK-style packet:
    /// 0xFE, affected_rows lenenc, last_insert_id lenenc, status int<2>, warnings int<2>.
    static func eofWarningCount(_ payload: ByteBuffer, deprecateEOF: Bool = false) -> Int? {
        var b = payload
        guard b.readInteger(as: UInt8.self) == 0xFE else { return nil }
        if deprecateEOF {
            for _ in 0..<2 {
                guard let first = b.readInteger(as: UInt8.self) else { return nil }
                let extra: Int
                switch first {
                case 0xFC: extra = 2
                case 0xFD: extra = 3
                case 0xFE: extra = 8
                default: extra = 0
                }
                guard b.readSlice(length: extra) != nil else { return nil }
            }
            guard b.readInteger(endianness: .little, as: UInt16.self) != nil else { return nil }
        }
        return b.readInteger(endianness: .little, as: UInt16.self).map { Int($0) }
    }

    func activate(capabilities: MySQLProtocol.CapabilityFlags) throws -> MySQLCommandState {
        MySQLCommandState(response: [try MySQLPacket.encode(MySQLProtocol.COM_QUERY(query: sql), capabilities: capabilities)])
    }

    func handle(packet: inout MySQLPacket, capabilities: MySQLProtocol.CapabilityFlags) throws -> MySQLCommandState {
        if packet.isError {
            state = .done
            let err = try packet.decode(MySQLProtocol.ERR_Packet.self, capabilities: capabilities)
            throw MySQLError.server(err)
        }
        switch state {
        case .ready:
            if packet.isOK {
                let ok = try packet.decode(MySQLProtocol.OK_Packet.self, capabilities: capabilities)
                affectedRows = Int(ok.affectedRows)
                warningsCount = ok.warningsCount.map { Int($0) }
                info = ok.info
                state = .done
                return MySQLCommandState(done: true)
            }
            let res = try packet.decode(MySQLProtocol.COM_QUERY_Response.self, capabilities: capabilities)
            state = .columns(Int(res.columnCount))
            return MySQLCommandState()
        case .columns(let total):
            columns.append(try packet.decode(MySQLProtocol.ColumnDefinition41.self, capabilities: capabilities))
            if columns.count == total { state = .rows }
            return MySQLCommandState()
        case .rows:
            if packet.isEOF && packet.payload.readableBytes < 0xFF_FFFF {
                warningsCount = MySQLTextCommand.eofWarningCount(packet.payload,
                                                                 deprecateEOF: capabilities.contains(.CLIENT_DEPRECATE_EOF))
                state = .done
                return MySQLCommandState(done: true)
            }
            let r = try MySQLProtocol.TextResultSetRow.decode(from: &packet, columnCount: columns.count)
            if rows.count >= maxRows { truncated = true; return MySQLCommandState() }
            var out: [String?] = []
            out.reserveCapacity(columns.count)
            for (def, buf) in zip(columns, r.values) { out.append(MySQLDriver.render(buf, def)) }
            rows.append(out)
            return MySQLCommandState()
        case .done:
            throw MySQLError.protocolError
        }
    }
}

final class MySQLDriver: DatabaseConnection, @unchecked Sendable {
    let config: ConnectionConfig
    private let endpoint: ConnectionConfig
    private let password: String?
    private var tunnel: SSHTunnel?
    private let conn: MySQLConnection
    private let lock = AsyncLock()
    private var connectionID: Int?
    private var currentDB: String?
    private var closed = false

    private init(config: ConnectionConfig, endpoint: ConnectionConfig, password: String?, tunnel: SSHTunnel?, conn: MySQLConnection) {
        self.config = config; self.endpoint = endpoint; self.password = password; self.tunnel = tunnel; self.conn = conn
        self.currentDB = config.database
    }

    static func openRaw(_ ep: ConnectionConfig, password: String?) async throws -> MySQLConnection {
        let group = MySQLLoop.group
        let address: SocketAddress
        do { address = try SocketAddress.makeAddressResolvingHost(ep.host, port: ep.port) }
        catch { throw DatabaseError.message("Cannot resolve host \(ep.host)") }
        var tls: TLSConfiguration? = nil
        if ep.useTLS {
            var t = TLSConfiguration.makeClientConfiguration()
            if !ep.tlsVerify { t.certificateVerification = .none }
            tls = t
        }
        // SNI must not be an IP address; only send a hostname.
        let isIP = ep.host.split(separator: ".").count == 4 && ep.host.allSatisfy { $0.isNumber || $0 == "." } || ep.host.contains(":")
        let sni = ep.useTLS && !isIP ? ep.host : nil
        let future = MySQLConnection.connect(
            to: address, username: ep.user, database: ep.database ?? "",
            password: (password?.isEmpty ?? true) ? nil : password,
            tlsConfiguration: tls, serverHostname: sni, on: group.next())
        do {
            // A server that accepts TCP but never completes the handshake must not hang the UI.
            // (A task group would wait for the uncancellable future, so race with a one-shot continuation.)
            return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<MySQLConnection, Error>) in
                let once = OnceFlag()
                future.whenComplete { result in
                    if once.claim() { cont.resume(with: result) }
                    else if case .success(let c) = result { _ = c.close() }   // too late: discard
                }
                group.next().scheduleTask(in: .seconds(15)) {
                    if once.claim() {
                        cont.resume(throwing: DatabaseError.message("Timed out connecting to \(ep.host):\(ep.port) (no MySQL handshake within 15 s)"))
                    }
                }
            }
        } catch {
            throw mapError(error)
        }
    }

    static func connect(_ endpoint: ConnectionConfig, original: ConnectionConfig, password: String?, tunnel: SSHTunnel?) async throws -> MySQLDriver {
        let c = try await openRaw(endpoint, password: password)
        let d = MySQLDriver(config: original, endpoint: endpoint, password: password, tunnel: tunnel, conn: c)
        do {
            let r = try await d.raw("SELECT CONNECTION_ID()", maxRows: 1)
            d.connectionID = r.rows.first?.first.flatMap { $0 }.flatMap { Int($0) }
        } catch {
            try? await c.close().get()
            throw error
        }
        return d
    }

    static func mapError(_ error: Error) -> Error {
        if let e = error as? MySQLError {
            switch e {
            case .server(let p): return DatabaseError.message("\(p.errorMessage) (\(p.errorCode))")
            case .secureConnectionRequired:
                return DatabaseError.message("The server requires a secure connection to authenticate. Enable TLS in the connection settings.")
            case .closed: return DatabaseError.message("Connection closed.")
            default: return DatabaseError.message(e.message)
            }
        }
        if let e = error as? DatabaseError { return e }
        if let e = error as? NIOSSLError { return DatabaseError.message("TLS error: \(e)") }
        if let e = error as? IOError { return DatabaseError.message("Connection failed: \(e.localizedDescription)") }
        return DatabaseError.message(error.localizedDescription)
    }

    // MARK: Rendering

    static func typeName(_ def: MySQLProtocol.ColumnDefinition41) -> String {
        let names: [UInt8: String] = [0: "decimal", 1: "tinyint", 2: "smallint", 3: "int", 4: "float", 5: "double", 6: "null",
                                      7: "timestamp", 8: "bigint", 9: "mediumint", 10: "date", 11: "time", 12: "datetime", 13: "year",
                                      14: "date", 15: "varchar", 16: "bit", 17: "timestamp", 18: "datetime", 19: "time",
                                      245: "json", 246: "decimal", 247: "enum", 248: "set", 249: "tinyblob", 250: "mediumblob",
                                      251: "longblob", 252: "blob", 253: "varchar", 254: "char", 255: "geometry"]
        var n = names[def.columnType.rawValue] ?? "type\(def.columnType.rawValue)"
        let binary = def.characterSet == .binary
        if binary {
            if n == "varchar" { n = "varbinary" } else if n == "char" { n = "binary" }
        } else if ["tinyblob", "blob", "mediumblob", "longblob"].contains(n) {
            n = n.replacingOccurrences(of: "blob", with: "text")
        }
        if def.flags.contains(.COLUMN_UNSIGNED) { n += " unsigned" }
        return n
    }

    static func render(_ buf: ByteBuffer?, _ def: MySQLProtocol.ColumnDefinition41) -> String? {
        guard var b = buf else { return nil }
        let n = b.readableBytes
        let t = def.columnType.rawValue
        let isBlobType = (249...252).contains(t)
        let isStringType = t == 253 || t == 254 || t == 15
        if def.characterSet == .binary && (isBlobType || isStringType) {
            if isBlobType && n > 256 { return "<BLOB \(n) bytes>" }
            let bytes = b.readBytes(length: n) ?? []
            if let s = String(validatingUTF8: bytes.map { CChar(bitPattern: $0) } + [0]), !bytes.contains(0) { return s }
            return "0x" + bytes.map { String(format: "%02X", $0) }.joined()
        }
        if t == 16 { // BIT: raw bytes -> number
            let bytes = b.readBytes(length: n) ?? []
            return String(bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) })
        }
        return b.readString(length: n)
    }

    // MARK: Execution

    private func raw(_ sql: String, maxRows: Int) async throws -> QueryResult {
        let start = Date()
        let cmd = MySQLTextCommand(sql: sql, maxRows: maxRows)
        do { try await conn.send(cmd, logger: conn.logger).get() } catch { throw MySQLDriver.mapError(error) }
        var r = QueryResult(columns: cmd.columns.map(\.name), columnTypes: cmd.columns.map(MySQLDriver.typeName),
                            rows: cmd.rows, affectedRows: cmd.affectedRows, elapsed: Date().timeIntervalSince(start),
                            truncated: cmd.truncated)
        r.warningCount = cmd.warningsCount
        if cmd.columns.isEmpty { r.message = cmd.info.isEmpty ? "OK" : cmd.info }
        return r
    }

    func execute(_ sql: String, maxRows: Int) async throws -> QueryResult {
        try await execute(sql, maxRows: maxRows, database: nil)
    }

    func execute(_ sql: String, maxRows: Int, database: String?) async throws -> QueryResult {
        try await execute(sql, maxRows: maxRows, database: database, onEvent: { _ in })
    }

    func execute(_ sql: String, maxRows: Int, database: String?, onEvent: @escaping @Sendable (RunEvent) -> Void) async throws -> QueryResult {
        guard !closed else { throw DatabaseError.notConnected }
        return try await ScriptRunner.run(sql, config: config, database: database ?? currentDB, sendsUse: true, onEvent: onEvent) { stmt, db in
            try await self.lock.withLock {
                if let db, db != self.currentDB {
                    _ = try await self.raw("USE \(db.sqlIdent)", maxRows: 1)
                    self.currentDB = db
                }
                var r = try await self.raw(stmt, maxRows: maxRows)
                // Same lock acquisition and connection, so SHOW WARNINGS sees this statement's warnings.
                if let n = r.warningCount, n > 0,
                   let w = try? await self.raw("SHOW WARNINGS", maxRows: 1000) {
                    r.warnings = w.rows.map { "\($0.first.flatMap { $0 } ?? ""): \($0.count > 2 ? ($0[2] ?? "") : "")" }
                }
                return r
            }
        }
    }

    private func query(_ sql: String) async throws -> [[String?]] {
        try await lock.withLock { try await raw(sql, maxRows: .max).rows }
    }

    func databases() async throws -> [String] {
        try await query("SELECT schema_name FROM information_schema.schemata ORDER BY schema_name").compactMap { $0.first ?? nil }
    }

    func tables(in database: String) async throws -> [TableInfo] {
        try await query("""
            SELECT table_name, table_type, engine, table_rows FROM information_schema.tables \
            WHERE table_schema = \(database.sqlLiteral) ORDER BY table_name
            """).map { r in
            TableInfo(name: r[0] ?? "", kind: (r[1] ?? "").contains("VIEW") ? .view : .table, engine: r[2], rowsEstimate: r[3].flatMap { Int($0) })
        }
    }

    func columns(of table: String, in database: String) async throws -> [ColumnInfo] {
        try await query("""
            SELECT column_name, column_type, is_nullable, column_key, column_default, column_comment FROM information_schema.columns \
            WHERE table_schema = \(database.sqlLiteral) AND table_name = \(table.sqlLiteral) ORDER BY ordinal_position
            """).map { r in
            ColumnInfo(name: r[0] ?? "", type: r[1] ?? "", nullable: r[2] == "YES",
                       key: (r[3] ?? "").isEmpty ? nil : r[3], defaultValue: r[4],
                       comment: (r[5] ?? "").isEmpty ? nil : r[5])
        }
    }

    func indexes(of table: String, in database: String) async throws -> [IndexInfo] {
        let rows = try await query("""
            SELECT index_name, column_name, non_unique, index_type FROM information_schema.statistics \
            WHERE table_schema = \(database.sqlLiteral) AND table_name = \(table.sqlLiteral) ORDER BY index_name, seq_in_index
            """)
        var order: [String] = []
        var map: [String: IndexInfo] = [:]
        for r in rows {
            let name = r[0] ?? ""
            if map[name] == nil { order.append(name); map[name] = IndexInfo(name: name, columns: [], unique: r[2] == "0", type: r[3]) }
            map[name]?.columns.append(r[1] ?? "(expression)")
        }
        return order.compactMap { map[$0] }
    }

    func createStatement(of table: String, in database: String) async throws -> String {
        let rows = try await query("SHOW CREATE TABLE \(database.sqlIdent).\(table.sqlIdent)")
        return rows.first.flatMap { $0.count > 1 ? $0[1] : nil } ?? ""
    }

    func cancelCurrentQuery() async {
        guard let id = connectionID else { return }
        let side: MySQLConnection
        do { side = try await MySQLDriver.openRaw(endpoint, password: password) }
        catch { cancelFailureLock.withLock { cancelFailure = MySQLDriver.cancelFailureMessage(error) }; return }
        _ = try? await side.simpleQuery("KILL QUERY \(id)").get()
        try? await side.close().get()
    }

    private let cancelFailureLock = NSLock()
    private var cancelFailure: String?

    /// "Cancel failed: …" when the last cancel could not open its side connection (read once).
    func takeCancelFailure() -> String? {
        cancelFailureLock.withLock { let f = cancelFailure; cancelFailure = nil; return f }
    }

    static func cancelFailureMessage(_ error: Error) -> String {
        "Cancel failed: could not open a side connection (\(error.localizedDescription))."
    }

    func close() async {
        guard !closed else { return }
        closed = true
        try? await conn.close().get()
        tunnel?.close(); tunnel = nil
    }
}

/// Thread-safe "first caller wins" flag.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
}
