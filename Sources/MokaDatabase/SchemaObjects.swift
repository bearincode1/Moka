import Foundation

/// A foreign key: `columns` of `table` hold values of `referencedColumns` of `referencedTable`.
public struct ForeignKey: Hashable, Sendable {
    public var name: String
    public var database: String
    public var table: String
    public var columns: [String]
    public var referencedDatabase: String
    public var referencedTable: String
    public var referencedColumns: [String]
    /// "ON DELETE CASCADE", when it does something.
    public var rules: String?
    public init(name: String, database: String, table: String, columns: [String], referencedDatabase: String, referencedTable: String,
                referencedColumns: [String], rules: String? = nil) {
        self.name = name; self.database = database; self.table = table; self.columns = columns
        self.referencedDatabase = referencedDatabase; self.referencedTable = referencedTable; self.referencedColumns = referencedColumns
        self.rules = rules
    }

    /// The condition that finds the row a value of `table` points at; nil when part of the key is NULL.
    func referencedRow(_ row: [String: String?]) -> String? { Self.condition(referencedColumns, columns, row) }
    /// The condition that finds the rows of `table` that point at a row of the referenced table.
    func referencingRows(_ row: [String: String?]) -> String? { Self.condition(columns, referencedColumns, row) }

    private static func condition(_ names: [String], _ from: [String], _ row: [String: String?]) -> String? {
        let row = Dictionary(row.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { a, _ in a })
        var parts: [String] = []
        for (name, source) in zip(names, from) {
            guard let v = row[source.lowercased()] ?? nil else { return nil }
            // Quoted, a number still compares as one, and a binary key needs its bytes.
            parts.append("\(name.sqlIdent) = \(ResultExport.isHexLiteral(v) ? v : SQLLiteral.quoted(v))")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " AND ")
    }
}

public struct TriggerInfo: Hashable, Sendable {
    public var name: String
    public var table: String
    /// "BEFORE INSERT"
    public var event: String
    public init(name: String, table: String, event: String) { self.name = name; self.table = table; self.event = event }
}

public struct RoutineInfo: Hashable, Sendable {
    public enum Kind: String, Sendable { case procedure = "PROCEDURE", function = "FUNCTION", event = "EVENT" }
    public var name: String
    public var kind: Kind
    /// What a function returns.
    public var returns: String?
    public init(name: String, kind: Kind, returns: String? = nil) { self.name = name; self.kind = kind; self.returns = returns }
}

/// Where the rows of a query go when they are not kept: to a file, one at a time.
public struct RowSink: Sendable {
    /// Names and types, once, before the first row.
    public var columns: @Sendable ([String], [String]) throws -> Void
    /// A row, and the bytes of its binary cells whose text is a placeholder.
    public var row: @Sendable ([String?], [Int: Data]) throws -> Void
    public init(columns: @escaping @Sendable ([String], [String]) throws -> Void, row: @escaping @Sendable ([String?], [Int: Data]) throws -> Void) {
        self.columns = columns; self.row = row
    }
}

extension DatabaseConnection {
    public func foreignKeys(of table: String, in database: String) async throws -> [ForeignKey] { [] }
    public func referencingKeys(of table: String, in database: String) async throws -> [ForeignKey] { [] }
    public func triggers(in database: String) async throws -> [TriggerInfo] { [] }
    public func routines(in database: String) async throws -> [RoutineInfo] { [] }
    public func definition(of routine: RoutineInfo, in database: String) async throws -> String { "" }
    public func definition(ofTrigger trigger: String, in database: String) async throws -> String { "" }

    /// Default: loads everything and hands it over (test fakes).
    public func stream(_ sql: String, database: String?, to sink: RowSink) async throws {
        let r = try await execute(sql, maxRows: .max, database: database)
        try sink.columns(r.columns, r.columnTypes)
        for (i, row) in r.rows.enumerated() { try sink.row(row, r.blobs[i] ?? [:]) }
    }
}

// MARK: - Writing every row of a query to a file

/// Encodes rows as they arrive and writes them to a file, so a table of any size is exported without being held in memory.
final class FullExport: @unchecked Sendable {
    /// The formats that can be written piece by piece.
    static let formats: [ResultFormat] = [.csv, .tsv, .json, .insert]

    private let format: ResultFormat
    private let table: String
    private let url: URL
    private let partial: URL
    private var handle: FileHandle?
    private let lock = NSLock()
    private var part = QueryResult()
    private var wrote = false
    private var _count = 0
    var count: Int { lock.withLock { _count } }
    private static let batch = 1000

    init(format: ResultFormat, table: String, to url: URL) {
        self.format = format; self.table = table; self.url = url
        partial = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString.prefix(8)).part")
    }

    var sink: RowSink {
        RowSink(columns: { names, types in
            try self.lock.withLock {
                guard FileManager.default.createFile(atPath: self.partial.path, contents: nil) else {
                    throw DatabaseError.message("Could not write to \(self.url.deletingLastPathComponent().path).")
                }
                self.handle = try FileHandle(forWritingTo: self.partial)
                self.part = QueryResult(columns: names, columnTypes: types)
                if self.format == .csv || self.format == .tsv { try self.write(self.format.encode(self.part, table: self.table) + "\n") }
                if self.format == .json { try self.write("[") }
            }
        }, row: { cells, blobs in
            try self.lock.withLock {
                if !blobs.isEmpty { self.part.blobs[self.part.rows.count] = blobs }
                self.part.rows.append(cells)
                self._count += 1
                if self.part.rows.count >= Self.batch { try self.flush() }
            }
        })
    }

    private func write(_ s: String) throws { try handle?.write(contentsOf: Data(s.utf8)) }

    private func flush() throws {
        guard !part.rows.isEmpty else { return }
        var text = format.encode(part, table: table, header: false)
        if format == .json {
            // The pieces are lists of their own: only what is between their brackets goes into the file's list.
            text = (wrote ? "," : "") + text.dropFirst().dropLast(2)
        } else { text += "\n" }
        try write(text)
        wrote = true
        part.rows = []
        part.blobs = [:]
    }

    /// Writes what is left and puts the file in its place.
    func finish() throws {
        try lock.withLock {
            guard handle != nil else { throw DatabaseError.message("The query returned no rows to export.") }
            try flush()
            if format == .json { try write(wrote ? "\n]" : "]") }
            try handle?.close()
            handle = nil
            if FileManager.default.fileExists(atPath: url.path) { _ = try FileManager.default.replaceItemAt(url, withItemAt: partial) }
            else { try FileManager.default.moveItem(at: partial, to: url) }
        }
    }

    /// Leaves no half-written file behind.
    func discard() {
        lock.withLock {
            try? handle?.close()
            handle = nil
            try? FileManager.default.removeItem(at: partial)
        }
    }
}
