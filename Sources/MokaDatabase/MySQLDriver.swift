import Foundation
import MySQLNIO
import NIOCore
import NIOPosix
import NIOSSL
import Darwin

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
    /// Takes the rows instead of keeping them.
    let sink: RowSink?
    /// The server keeps sending rows nobody will see: called once, when it is worth stopping it.
    var onOverflow: (() -> Void)?
    /// Rows read past the limit before the server is told to stop. A few are cheaper to read than to stop.
    static let overflow = 5000
    private var dropped = 0
    private var sinkError: Error?
    private enum State { case ready, columns(Int), rows, done }
    private var state: State = .ready

    var columns: [MySQLProtocol.ColumnDefinition41] = []
    var rows: [[String?]] = []
    var blobs: [Int: [Int: Data]] = [:]
    var truncated = false
    var affectedRows: Int?
    var warningsCount: Int?
    /// The session's status flags in the packet that ended the statement.
    var status: UInt16?
    var info: String = ""
    /// Results that ended before the current one: a CALL answers with one per SELECT and an OK.
    var earlier: [QueryResult] = []
    /// SERVER_MORE_RESULTS_EXISTS.
    static let moreResultsFlag: UInt16 = 0x0008

    init(sql: String, maxRows: Int, sink: RowSink? = nil) { self.sql = sql; self.maxRows = maxRows; self.sink = sink }

    var result: QueryResult {
        var r = QueryResult(columns: columns.map(\.name), columnTypes: columns.map(MySQLDriver.typeName), rows: rows,
                            affectedRows: affectedRows, truncated: truncated)
        r.warningCount = warningsCount
        r.blobs = blobs
        if columns.isEmpty { r.message = info.isEmpty ? "OK" : info }
        return r
    }

    /// Ends the current result, and gets ready for the next one when the server has more.
    private func ended() -> MySQLCommandState {
        guard let status, status & Self.moreResultsFlag != 0 else { state = .done; return MySQLCommandState(done: true) }
        if !columns.isEmpty { earlier.append(result) }
        columns = []; rows = []; blobs = [:]; truncated = false; affectedRows = nil; warningsCount = nil; info = ""
        state = .ready
        return MySQLCommandState()
    }

    /// Warning count and status flags from the packet that ends a result set. `payload` includes the 0xFE header byte.
    /// Classic EOF: 0xFE, warnings int<2>, status int<2>. With CLIENT_DEPRECATE_EOF it is an OK-style packet:
    /// 0xFE, affected_rows lenenc, last_insert_id lenenc, status int<2>, warnings int<2>.
    static func endOfRows(_ payload: ByteBuffer, deprecateEOF: Bool = false) -> (warnings: Int, status: UInt16?)? {
        var b = payload
        guard b.readInteger(as: UInt8.self) == 0xFE else { return nil }
        var status: UInt16?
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
            status = b.readInteger(endianness: .little, as: UInt16.self)
            guard status != nil else { return nil }
        }
        guard let warnings = b.readInteger(endianness: .little, as: UInt16.self) else { return nil }
        if !deprecateEOF { status = b.readInteger(endianness: .little, as: UInt16.self) }
        return (Int(warnings), status)
    }
    static func eofWarningCount(_ payload: ByteBuffer, deprecateEOF: Bool = false) -> Int? {
        endOfRows(payload, deprecateEOF: deprecateEOF)?.warnings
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
                status = ok.statusFlags.rawValue
                info = ok.info
                return ended()
            }
            let res = try packet.decode(MySQLProtocol.COM_QUERY_Response.self, capabilities: capabilities)
            state = .columns(Int(res.columnCount))
            return MySQLCommandState()
        case .columns(let total):
            columns.append(try packet.decode(MySQLProtocol.ColumnDefinition41.self, capabilities: capabilities))
            if columns.count == total {
                state = .rows
                hand { try $0.columns(columns.map(\.name), columns.map(MySQLDriver.typeName)) }
            }
            return MySQLCommandState()
        case .rows:
            if packet.isEOF && packet.payload.readableBytes < 0xFF_FFFF {
                let end = MySQLTextCommand.endOfRows(packet.payload, deprecateEOF: capabilities.contains(.CLIENT_DEPRECATE_EOF))
                warningsCount = end?.warnings
                status = end?.status
                if let sinkError { state = .done; throw sinkError }
                return ended()
            }
            if rows.count >= maxRows || sinkError != nil {
                truncated = true
                dropped += 1
                if dropped == (sinkError == nil ? Self.overflow : 1) { onOverflow?() }
                return MySQLCommandState()
            }
            let r = try MySQLProtocol.TextResultSetRow.decode(from: &packet, columnCount: columns.count)
            var out: [String?] = []
            out.reserveCapacity(columns.count)
            var bytes: [Int: Data] = [:]
            for (def, buf) in zip(columns, r.values) {
                if MySQLDriver.isLongBinary(buf, def), let buf { bytes[out.count] = Data(buf.readableBytesView) }
                out.append(MySQLDriver.render(buf, def))
            }
            if sink != nil { hand { try $0.row(out, bytes) }; return MySQLCommandState() }
            if !bytes.isEmpty { blobs[rows.count] = bytes }
            rows.append(out)
            return MySQLCommandState()
        case .done:
            throw MySQLError.protocolError
        }
    }

    /// Gives something to the sink. Its error (a full disk) ends the command once the server has stopped sending.
    private func hand(_ body: (RowSink) throws -> Void) {
        guard let sink, sinkError == nil else { return }
        do { try body(sink) } catch { sinkError = error }
    }
}

final class MySQLDriver: DatabaseConnection, @unchecked Sendable {
    let config: ConnectionConfig
    private let endpoint: ConnectionConfig
    private let password: String?
    private var tunnel: TunnelLease?
    private let conn: MySQLConnection
    private let lock = AsyncLock()
    private var connectionID: Int?
    private var currentDB: String?
    private let stateLock = NSLock()
    private var _closed = false
    private var _inTransaction = false
    private var closed: Bool { get { stateLock.withLock { _closed } } set { stateLock.withLock { _closed = newValue } } }
    private(set) var sessionNotice: String?
    var isOpen: Bool { !closed && !conn.isClosed }
    /// From the status flags the server sends with every answer, so it is right however the transaction was opened.
    var inTransaction: Bool { stateLock.withLock { _inTransaction } }
    /// SERVER_STATUS_IN_TRANS.
    private static let inTransactionFlag: UInt16 = 0x0001

    private init(config: ConnectionConfig, endpoint: ConnectionConfig, password: String?, tunnel: TunnelLease?, conn: MySQLConnection) {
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

    static func connect(_ endpoint: ConnectionConfig, original: ConnectionConfig, password: String?, tunnel: TunnelLease?) async throws -> MySQLDriver {
        let c = try await openRaw(endpoint, password: password)
        let d = MySQLDriver(config: original, endpoint: endpoint, password: password, tunnel: tunnel, conn: c)
        do {
            let r = try await d.raw("SELECT CONNECTION_ID()", maxRows: 1)
            d.connectionID = r.rows.first?.first.flatMap { $0 }.flatMap { Int($0) }
            for statement in sessionSetup(for: original) {
                do { _ = try await d.raw(statement, maxRows: 1) }
                catch where d.isOpen {
                    // An old server or proxy may not know the statement: the check of each statement's text still applies.
                    d.sessionNotice = "The server did not accept a read-only session (\(error.localizedDescription)). Statements that write are still refused."
                }
            }
        } catch {
            try? await c.close().get()
            throw error
        }
        d.keepAlive()
        return d
    }

    /// Statements that prepare a new session. Read-only connections are read-only on the server too, whatever a statement hides.
    static func sessionSetup(for config: ConnectionConfig) -> [String] {
        config.readOnly ? ["SET SESSION TRANSACTION READ ONLY"] : []
    }

    /// TCP keep-alives after a minute of silence: routers forget quiet connections, and a dead peer is noticed.
    private func keepAlive() {
        let c = conn.channel
        c.setOption(ChannelOptions.socketOption(.so_keepalive), value: 1).whenComplete { _ in }
        c.setOption(ChannelOptions.tcpOption(.init(rawValue: TCP_KEEPALIVE)), value: 60).whenComplete { _ in }
    }

    /// A round trip that gives up after five seconds; a server that does not answer is taken for gone.
    func ping() async throws {
        guard isOpen else { throw DatabaseError.notConnected }
        let timeout = conn.eventLoop.scheduleTask(in: .seconds(5)) { [conn] in _ = conn.close() }
        defer { timeout.cancel() }
        _ = try await lock.withLock { try await raw("DO 0", maxRows: 1) }
    }

    static func mapError(_ error: Error) -> Error {
        if let e = error as? MySQLError {
            switch e {
            case .server(let p) where p.errorCode.rawValue == 1317: return DatabaseError.cancelled   // interrupted by KILL QUERY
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

    /// BINARY, VARBINARY, BLOB and geometry columns: bytes, not characters.
    private static func isBinary(_ def: MySQLProtocol.ColumnDefinition41) -> Bool {
        let t = def.columnType.rawValue
        return t == 255 || (def.characterSet == .binary && ((249...252).contains(t) || t == 253 || t == 254 || t == 15))
    }

    /// Binary values too long to show: the cell gets a placeholder and the result keeps the bytes (`QueryResult.blobs`).
    static func isLongBinary(_ buf: ByteBuffer?, _ def: MySQLProtocol.ColumnDefinition41) -> Bool {
        isBinary(def) && (buf?.readableBytes ?? 0) > 256
    }

    static func render(_ buf: ByteBuffer?, _ def: MySQLProtocol.ColumnDefinition41) -> String? {
        guard var b = buf else { return nil }
        let n = b.readableBytes
        let t = def.columnType.rawValue
        if isBinary(def) {
            if isLongBinary(buf, def) { return "<BLOB \(n) bytes>" }
            let bytes = b.readBytes(length: n) ?? []
            // Readable bytes show as text, except geometry and text that would read back as a hex literal.
            if t != 255, !bytes.contains(0), let s = String(bytes: bytes, encoding: .utf8), !ResultExport.isHexLiteral(s) { return s }
            return ResultExport.hexLiteral(Data(bytes))
        }
        if t == 16 { // BIT: raw bytes -> number
            let bytes = b.readBytes(length: n) ?? []
            return String(bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) })
        }
        return b.readString(length: n)
    }

    // MARK: Execution

    private func raw(_ sql: String, maxRows: Int, sink: RowSink? = nil) async throws -> QueryResult {
        let start = Date()
        let cmd = MySQLTextCommand(sql: sql, maxRows: maxRows, sink: sink)
        // Stopping the server: the caller holds the connection until this has ended, so it never hits the next statement.
        let stopping = Stopping()
        cmd.onOverflow = { [weak self] in stopping.task = Task { await self?.cancelCurrentQuery() } }
        do { try await conn.send(cmd, logger: conn.logger).get() }
        catch {
            await stopping.task?.value
            let mapped = MySQLDriver.mapError(error)
            // The rows wanted are here: that the rest was cut short is what was asked for.
            guard cmd.truncated, stopping.task != nil, case .cancelled? = mapped as? DatabaseError else { throw mapped }
        }
        await stopping.task?.value
        if let s = cmd.status { stateLock.withLock { _inTransaction = s & Self.inTransactionFlag != 0 } }
        var r = cmd.result
        if var last = cmd.earlier.last, r.columns.isEmpty {
            // The OK that ends a CALL says nothing the last rows do not.
            last.warningCount = r.warningCount
            r = last
            r.earlier = Array(cmd.earlier.dropLast())
        } else { r.earlier = cmd.earlier }
        r.elapsed = Date().timeIntervalSince(start)
        return r
    }
    /// Written on the event loop while the command runs, read when it has ended.
    private final class Stopping: @unchecked Sendable { var task: Task<Void, Never>? }

    // MARK: Row limit

    /// The most rows the server was told to send (nil: all of them).
    private var selectLimit: Int?
    /// False once a script set the limit itself, or the server does not know it: then rows are only counted here.
    private var limitsOnServer = true

    /// What the server should stop at for a statement: one row more than wanted, to know that there are more. nil: no limit.
    /// A locking read locks what it reads, so it always reads everything it was asked to.
    static func serverLimit(for sql: String, maxRows: Int) -> Int? {
        guard maxRows < Int(Int32.max) else { return nil }
        let words = SQLText.keywords(sql)
        guard ["select", "with", "table", "values"].contains(words.first ?? ""), SQLText.isReadOnly(sql) else { return nil }
        for (a, b) in zip(words, words.dropFirst()) where (a == "for" && (b == "update" || b == "share")) || (a == "lock" && b == "in") { return nil }
        return words.contains("into") ? nil : maxRows + 1
    }

    /// Tells the server where to stop, when that changes: a query without a LIMIT on a huge table must not send all of it.
    private func setSelectLimit(_ limit: Int?) async {
        guard limitsOnServer, limit != selectLimit else { return }
        do {
            _ = try await raw("SET SESSION sql_select_limit = \(limit.map(String.init) ?? "DEFAULT")", maxRows: 1)
            selectLimit = limit
        } catch { limitsOnServer = false }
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
                if SQLText.mayReturnRows(stmt) { await self.setSelectLimit(Self.serverLimit(for: stmt, maxRows: maxRows)) }
                else if stmt.range(of: "sql_select_limit", options: .caseInsensitive) != nil { self.limitsOnServer = false }
                var r: QueryResult
                do { r = try await self.raw(stmt, maxRows: maxRows) }
                catch {
                    // Error packets carry no status, and some errors (a deadlock) end the transaction: ask.
                    if self.inTransaction, self.isOpen { _ = try? await self.raw("DO 0", maxRows: 1) }
                    throw error
                }
                // Same lock acquisition and connection, so SHOW WARNINGS sees this statement's warnings.
                if let n = r.warningCount, n > 0,
                   let w = try? await self.raw("SHOW WARNINGS", maxRows: 1000) {
                    r.warnings = w.rows.map { "\($0.first.flatMap { $0 } ?? ""): \($0.count > 2 ? ($0[2] ?? "") : "")" }
                }
                return r
            }
        }
    }

    func stream(_ sql: String, database: String?, to sink: RowSink) async throws {
        guard !closed else { throw DatabaseError.notConnected }
        if config.readOnly, !SQLText.isReadOnly(sql) { throw DatabaseError.readOnly(SQLText.firstKeyword(sql)?.uppercased() ?? "this") }
        try await lock.withLock {
            if let db = database, db != currentDB {
                _ = try await raw("USE \(db.sqlIdent)", maxRows: 1)
                currentDB = db
            }
            await setSelectLimit(nil)
            _ = try await raw(sql, maxRows: .max, sink: sink)
        }
    }

    private func query(_ sql: String) async throws -> [[String?]] {
        try await lock.withLock {
            await setSelectLimit(nil)
            return try await raw(sql, maxRows: .max).rows
        }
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
            SELECT column_name, column_type, is_nullable, column_key, column_default, column_comment, extra FROM information_schema.columns \
            WHERE table_schema = \(database.sqlLiteral) AND table_name = \(table.sqlLiteral) ORDER BY ordinal_position
            """).map { r in
            ColumnInfo(name: r[0] ?? "", type: r[1] ?? "", nullable: r[2] == "YES",
                       key: (r[3] ?? "").isEmpty ? nil : r[3], defaultValue: r[4],
                       comment: (r[5] ?? "").isEmpty ? nil : r[5],
                       isAutoIncrement: Self.extra(r, has: "auto_increment"),
                       isGenerated: Self.extra(r, has: "virtual generated") || Self.extra(r, has: "stored generated"))
        }
    }
    private static func extra(_ row: [String?], has word: String) -> Bool { row.count > 6 && (row[6] ?? "").lowercased().contains(word) }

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

    func foreignKeys(of table: String, in database: String) async throws -> [ForeignKey] {
        try await keys("k.table_schema = \(database.sqlLiteral) AND k.table_name = \(table.sqlLiteral)")
    }
    func referencingKeys(of table: String, in database: String) async throws -> [ForeignKey] {
        try await keys("k.referenced_table_schema = \(database.sqlLiteral) AND k.referenced_table_name = \(table.sqlLiteral)")
    }
    private func keys(_ condition: String) async throws -> [ForeignKey] {
        Self.foreignKeys(try await query("""
            SELECT k.constraint_name, k.table_schema, k.table_name, k.column_name, k.referenced_table_schema, k.referenced_table_name, \
            k.referenced_column_name, r.update_rule, r.delete_rule FROM information_schema.key_column_usage k \
            LEFT JOIN information_schema.referential_constraints r ON r.constraint_schema = k.constraint_schema \
            AND r.constraint_name = k.constraint_name AND r.table_name = k.table_name \
            WHERE \(condition) AND k.referenced_table_name IS NOT NULL ORDER BY k.table_schema, k.table_name, k.constraint_name, k.ordinal_position
            """))
    }
    /// One key per constraint, from a row for each of its columns.
    static func foreignKeys(_ rows: [[String?]]) -> [ForeignKey] {
        var out: [ForeignKey] = []
        for r in rows where r.count >= 9 {
            let v = r.map { $0 ?? "" }
            if let last = out.last, last.name == v[0], last.database == v[1], last.table == v[2] {
                out[out.count - 1].columns.append(v[3])
                out[out.count - 1].referencedColumns.append(v[6])
                continue
            }
            let rules = [("ON UPDATE", v[7]), ("ON DELETE", v[8])].filter { !["", "NO ACTION", "RESTRICT"].contains($0.1) }.map { "\($0.0) \($0.1)" }
            out.append(ForeignKey(name: v[0], database: v[1], table: v[2], columns: [v[3]], referencedDatabase: v[4], referencedTable: v[5],
                                  referencedColumns: [v[6]], rules: rules.isEmpty ? nil : rules.joined(separator: " ")))
        }
        return out
    }

    func triggers(in database: String) async throws -> [TriggerInfo] {
        try await query("""
            SELECT trigger_name, event_object_table, action_timing, event_manipulation FROM information_schema.triggers \
            WHERE trigger_schema = \(database.sqlLiteral) ORDER BY event_object_table, action_order, trigger_name
            """).map { TriggerInfo(name: $0[0] ?? "", table: $0[1] ?? "", event: "\($0[2] ?? "") \($0[3] ?? "")") }
    }

    func routines(in database: String) async throws -> [RoutineInfo] {
        let routines = try await query("""
            SELECT routine_name, routine_type, dtd_identifier FROM information_schema.routines \
            WHERE routine_schema = \(database.sqlLiteral) ORDER BY routine_type DESC, routine_name
            """).compactMap { r in RoutineInfo.Kind(rawValue: (r[1] ?? "").uppercased()).map { RoutineInfo(name: r[0] ?? "", kind: $0, returns: r[2]) } }
        // Events need a privilege of their own; without it there is still the rest.
        let events = try? await query("SELECT event_name FROM information_schema.events WHERE event_schema = \(database.sqlLiteral) ORDER BY event_name")
        return routines + (events ?? []).map { RoutineInfo(name: $0[0] ?? "", kind: .event) }
    }

    func definition(of routine: RoutineInfo, in database: String) async throws -> String {
        try await definition("SHOW CREATE \(routine.kind.rawValue) \(database.sqlIdent).\(routine.name.sqlIdent)", what: "routine")
    }
    func definition(ofTrigger trigger: String, in database: String) async throws -> String {
        try await definition("SHOW CREATE TRIGGER \(database.sqlIdent).\(trigger.sqlIdent)", what: "trigger")
    }
    /// The answer has a column with the statement; it is NULL for a user who may not read it.
    private func definition(_ sql: String, what: String) async throws -> String {
        let r = try await lock.withLock { try await raw(sql, maxRows: 1) }
        let at = r.columns.firstIndex { $0.lowercased().hasPrefix("create ") || $0.lowercased() == "sql original statement" }
        guard let at, let text = r.rows.first?[at] else {
            throw DatabaseError.message("This user is not allowed to read the definition of the \(what).")
        }
        return text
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
