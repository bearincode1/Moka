import Foundation

// Editable table data: single-table SELECT detection, key resolution, SQL literals,
// the pending-change model, statement generation and transactional submission.

/// Why a result grid cannot be edited (shown as "read-only: …").
struct EditRejection: Error, Equatable, CustomStringConvertible {
    var reason: String
    init(_ reason: String) { self.reason = reason }
    var description: String { reason }
    static let clickHouse = EditRejection("ClickHouse tables are append-oriented; editing is not supported")
}

// MARK: - Single-table SELECT detection

/// `SELECT ... FROM [db.]table [[AS] alias] [WHERE ...] [ORDER BY ...] [LIMIT ...]` with plain columns or `*`.
struct SingleTableSelect: Equatable {
    var database: String?
    var table: String
    /// nil = `*`.
    var columns: [String]?

    private enum Tok: Equatable {
        case word(String)      // bare word / number
        case ident(String)     // `quoted`
        case string
        case sym(Character)

        var wordLower: String? { if case .word(let w) = self { return w.lowercased() } else { return nil } }
        var name: String? {
            switch self { case .word(let w): return w; case .ident(let i): return i; default: return nil }
        }
    }

    private static func tokenize(_ sql: String) -> [Tok]? {
        let u = Array(sql)
        var toks: [Tok] = []
        var i = 0
        let n = u.count
        func isWordChar(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" || c == "$" || !c.isASCII }
        while i < n {
            let c = u[i]
            if c.isWhitespace { i += 1; continue }
            if c == "-", i + 1 < n, u[i + 1] == "-", i + 2 >= n || u[i + 2].isWhitespace {
                while i < n && u[i] != "\n" { i += 1 }; continue
            }
            if c == "#" { while i < n && u[i] != "\n" { i += 1 }; continue }
            if c == "/", i + 1 < n, u[i + 1] == "*" {
                i += 2
                while i + 1 < n && !(u[i] == "*" && u[i + 1] == "/") { i += 1 }
                i = min(i + 2, n); continue
            }
            if c == "`" {
                var s = ""; i += 1
                while i < n {
                    if u[i] == "`" { if i + 1 < n, u[i + 1] == "`" { s.append("`"); i += 2; continue }; break }
                    s.append(u[i]); i += 1
                }
                if i >= n { return nil }
                i += 1; toks.append(.ident(s)); continue
            }
            if c == "'" || c == "\"" {
                let q = c; i += 1
                while i < n {
                    if u[i] == "\\" { i += 2; continue }
                    if u[i] == q { if i + 1 < n, u[i + 1] == q { i += 2; continue }; break }
                    i += 1
                }
                if i >= n { return nil }
                i += 1; toks.append(.string); continue
            }
            if isWordChar(c) {
                var s = ""
                while i < n, isWordChar(u[i]) { s.append(u[i]); i += 1 }
                toks.append(.word(s)); continue
            }
            toks.append(.sym(c)); i += 1
        }
        return toks
    }

    static func parse(_ sql: String) -> Result<SingleTableSelect, EditRejection> {
        func no(_ r: String) -> Result<SingleTableSelect, EditRejection> { .failure(EditRejection(r)) }
        guard var toks = tokenize(sql) else { return no("could not parse the statement") }
        while toks.last == .sym(";") { toks.removeLast() }
        if toks.contains(.sym(";")) { return no("multiple statements") }
        guard toks.first?.wordLower == "select" else { return no("not a SELECT statement") }

        // Depth-0 keyword scan.
        var depth = 0
        var fromIdx: Int?
        let forbidden: Set<String> = ["join", "union", "group", "having", "into", "procedure", "window", "intersect", "except", "straight_join"]
        let labels: [String: String] = ["join": "JOIN", "straight_join": "JOIN", "union": "UNION", "group": "GROUP BY", "having": "HAVING",
                                        "into": "INTO", "procedure": "PROCEDURE", "window": "WINDOW", "intersect": "INTERSECT", "except": "EXCEPT"]
        for (i, t) in toks.enumerated() {
            if t == .sym("(") { depth += 1; continue }
            if t == .sym(")") { depth -= 1; continue }
            guard depth == 0, let w = t.wordLower else { continue }
            if forbidden.contains(w) { return no("query uses \(labels[w] ?? w.uppercased())") }
            if i == 1, w == "distinct" || w == "distinctrow" { return no("query uses DISTINCT") }
            if w == "from", fromIdx == nil { fromIdx = i }
        }
        guard let from = fromIdx else { return no("no FROM clause") }

        // Select list.
        let list = Array(toks[1..<from])
        guard !list.isEmpty else { return no("empty select list") }
        var items: [[Tok]] = [[]]
        for t in list { if t == .sym(",") { items.append([]) } else { items[items.count - 1].append(t) } }

        // Table reference.
        var p = from + 1
        guard p < toks.count else { return no("missing table name") }
        if toks[p] == .sym("(") { return no("subquery in FROM") }
        guard let first = toks[p].name else { return no("unsupported table reference") }
        p += 1
        var db: String?
        var table = first
        if p + 1 < toks.count, toks[p] == .sym("."), let second = toks[p + 1].name {
            db = first; table = second; p += 2
        }
        // The table's other name, by which its columns are then called.
        var called = table
        let clauses: Set<String> = ["where", "order", "limit"]
        let notAliases: Set<String> = clauses.union(["for", "lock", "use", "force", "ignore", "partition", "on", "using", "natural", "left", "right",
                                                     "inner", "cross", "offset", "fetch", "tablesample", "as"])
        if p < toks.count {
            let named = toks[p].wordLower == "as" ? p + 1 : p
            if named < toks.count, let alias = toks[named].name, !notAliases.contains(toks[named].wordLower ?? "") { called = alias; p = named + 1 }
        }
        if p < toks.count {
            if toks[p] == .sym(",") { return no("query reads from several tables") }
            if toks[p] == .sym("(") { return no("unsupported table reference") }
            guard let w = toks[p].wordLower else { return no("unsupported syntax after the table name") }
            if !clauses.contains(w) { return no("unsupported clause (\(w.uppercased()))") }
        }

        var columns: [String]?
        var star = false
        var names: [String] = []
        for item in items {
            func qualifierOK(_ q: Tok) -> Bool { q.name?.lowercased() == called.lowercased() }
            switch item.count {
            case 1 where item[0] == .sym("*"): star = true
            case 1:
                guard let n = item[0].name else { return no("selects expressions") }
                names.append(n)
            case 3 where item[1] == .sym("."):
                guard qualifierOK(item[0]) else { return no("selects columns of another table") }
                if item[2] == .sym("*") { star = true }
                else if let n = item[2].name { names.append(n) }
                else { return no("selects expressions") }
            default:
                if item.contains(where: { $0.wordLower == "as" }) { return no("selects aliased columns or expressions") }
                return no("selects expressions or aliased columns")
            }
        }
        if star {
            if !names.isEmpty || items.count > 1 { return no("mixes * with other columns") }
        } else { columns = names }
        return .success(SingleTableSelect(database: db, table: table, columns: columns))
    }
}

// MARK: - Editable table resolution

struct EditableTable: Equatable {
    var database: String
    var table: String
    /// Table column metadata, aligned with the result columns.
    var columns: [ColumnInfo]
    var keyColumns: [String]

    var qualifiedName: String { database.sqlIdent + "." + table.sqlIdent }
    var keyIndexes: [Int] {
        keyColumns.compactMap { k in columns.firstIndex { $0.name.caseInsensitiveCompare(k) == .orderedSame } }
    }

    /// PRIMARY KEY, else the smallest unique index whose columns are all NOT NULL.
    static func chooseKey(columns: [ColumnInfo], indexes: [IndexInfo]) -> [String]? {
        func nonNull(_ idx: IndexInfo) -> Bool {
            !idx.columns.isEmpty && idx.columns.allSatisfy { n in
                guard let c = columns.first(where: { $0.name.caseInsensitiveCompare(n) == .orderedSame }) else { return false }
                return !c.nullable
            }
        }
        if let pk = indexes.first(where: { $0.name == "PRIMARY" && $0.unique }), !pk.columns.contains("(expression)") { return pk.columns }
        let candidates = indexes.filter { $0.unique && nonNull($0) }
        return candidates.min { $0.columns.count < $1.columns.count }?.columns
    }

    static func resolve(select: SingleTableSelect, defaultDatabase: String?, resultColumns: [String],
                        tableColumns: [ColumnInfo], indexes: [IndexInfo]) -> Result<EditableTable, EditRejection> {
        guard let db = select.database ?? defaultDatabase, !db.isEmpty else { return .failure(EditRejection("no database selected")) }
        guard !tableColumns.isEmpty else { return .failure(EditRejection("table `\(select.table)` not found")) }
        guard let key = chooseKey(columns: tableColumns, indexes: indexes) else {
            return .failure(EditRejection("table has no primary key or NOT NULL unique key"))
        }
        var aligned: [ColumnInfo] = []
        for name in resultColumns {
            guard let c = tableColumns.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
                return .failure(EditRejection("column `\(name)` is not a plain table column"))
            }
            aligned.append(c)
        }
        let present = Set(resultColumns.map { $0.lowercased() })
        if let missing = key.first(where: { !present.contains($0.lowercased()) }) {
            return .failure(EditRejection("key column `\(missing)` is not selected"))
        }
        return .success(EditableTable(database: db, table: select.table, columns: aligned, keyColumns: key))
    }

    /// Looks up metadata (in `schema` when given, which asks the server once per table) and decides whether `sql`'s result
    /// is editable.
    static func analyze(sql: String, resultColumns: [String], defaultDatabase: String?,
                        connection: DatabaseConnection, schema: SchemaCache = SchemaCache()) async -> Result<EditableTable, EditRejection> {
        if connection.config.kind == .clickhouse { return .failure(.clickHouse) }
        if connection.config.readOnly { return .failure(EditRejection("the connection is read-only")) }
        switch SingleTableSelect.parse(sql) {
        case .failure(let e): return .failure(e)
        case .success(let sel):
            if let cols = sel.columns {
                let lower = Set(cols.map { $0.lowercased() })
                if lower.count != cols.count { return .failure(EditRejection("duplicate columns selected")) }
            }
            guard let db = sel.database ?? defaultDatabase, !db.isEmpty else { return .failure(EditRejection("no database selected")) }
            do {
                let cached = schema.cachedDetails(of: sel.table, in: db) != nil
                func resolved(_ t: TableDetails) -> Result<EditableTable, EditRejection> {
                    resolve(select: sel, defaultDatabase: defaultDatabase, resultColumns: resultColumns, tableColumns: t.columns, indexes: t.indexes)
                }
                let known = resolved(try await schema.details(of: sel.table, in: db, from: connection))
                // The table may have changed since it was remembered.
                guard cached, case .failure = known else { return known }
                return resolved(try await schema.details(of: sel.table, in: db, from: connection, fresh: true))
            } catch {
                return .failure(EditRejection("could not read table metadata (\(error.localizedDescription))"))
            }
        }
    }
}

// MARK: - SQL literals

enum SQLLiteral {
    private static let numericTypes: Set<String> = ["tinyint", "smallint", "mediumint", "int", "integer", "bigint", "decimal", "numeric",
                                                    "dec", "fixed", "float", "double", "real", "bit", "year", "bool", "boolean"]
    private static let binaryTypes: Set<String> = ["binary", "varbinary", "tinyblob", "blob", "mediumblob", "longblob",
                                                   "geometry", "point", "linestring", "polygon", "multipoint", "multilinestring",
                                                   "multipolygon", "geometrycollection", "geomcollection"]

    private static func base(_ type: String) -> String {
        String(type.lowercased().drop { $0 == " " }.prefix { $0.isLetter })
    }
    static func isNumeric(type: String) -> Bool { numericTypes.contains(base(type)) }
    static func isBinary(type: String) -> Bool { binaryTypes.contains(base(type)) }

    /// Single-quoted string with `\` and `'` (plus NUL) escaped, valid under MySQL's default sql_mode.
    static func quoted(_ s: String) -> String {
        var out = "'"
        out.reserveCapacity(s.utf8.count + 2)
        for ch in s.unicodeScalars {
            switch ch {
            case "\\": out += "\\\\"
            case "'": out += "\\'"
            case "\0": out += "\\0"
            default: out.unicodeScalars.append(ch)
            }
        }
        return out + "'"
    }

    /// Literal for a (non-NULL) value of the given column type.
    static func value(_ v: String, type: String) -> String {
        if isNumeric(type: type), NumberText.isNumber(v) { return v }
        if isBinary(type: type), ResultExport.isHexLiteral(v) { return v }
        return quoted(v)
    }

    static func value(_ v: String?, type: String) -> String { v.map { value($0, type: type) } ?? "NULL" }

    static func literal(_ e: CellEdit, type: String) -> String {
        switch e {
        case .null: return "NULL"
        case .defaultValue: return "DEFAULT"
        case .text(let s): return value(s, type: type)
        }
    }
}

// MARK: - Pending changes

enum CellEdit: Equatable {
    case null, defaultValue, text(String)
}

enum CellDisplay: Equatable {
    case value(String?)
    case defaultValue
    case blank          // unset cell of a new row (column omitted from the INSERT)
}

struct EditStatement: Equatable {
    enum Kind: String { case update, insert, delete }
    var kind: Kind
    var sql: String
    var expectedAffected = 1
}

struct PendingChangeModel {
    let table: EditableTable
    private(set) var rows: [[String?]]
    private(set) var edits: [Int: [Int: CellEdit]] = [:]
    private(set) var newRows: [[CellEdit?]] = []
    private(set) var deleted: Set<Int> = []

    init(table: EditableTable, rows: [[String?]]) { self.table = table; self.rows = rows }

    var rowCount: Int { rows.count + newRows.count }
    func isNew(_ row: Int) -> Bool { row >= rows.count }
    func isDeleted(_ row: Int) -> Bool { deleted.contains(row) }
    var hasChanges: Bool { !edits.isEmpty || !newRows.isEmpty || !deleted.isEmpty }
    var changeCount: Int { edits.count + newRows.count + deleted.count }

    func original(row: Int, col: Int) -> String? {
        row < rows.count && col < rows[row].count ? rows[row][col] : nil
    }

    func edit(row: Int, col: Int) -> CellEdit? {
        isNew(row) ? newRows[row - rows.count][col] : edits[row]?[col]
    }

    func isModified(row: Int, col: Int) -> Bool { !isNew(row) && edits[row]?[col] != nil }

    func display(row: Int, col: Int) -> CellDisplay {
        if isNew(row) {
            switch newRows[row - rows.count][col] {
            case nil: return .blank
            case .null?: return .value(nil)
            case .defaultValue?: return .defaultValue
            case .text(let s)?: return .value(s)
            }
        }
        switch edits[row]?[col] {
        case nil: return .value(original(row: row, col: col))
        case .null?: return .value(nil)
        case .defaultValue?: return .defaultValue
        case .text(let s)?: return .value(s)
        }
    }

    /// Set a cell. Edits that restore the original value are dropped. Deleted rows are not editable.
    mutating func set(row: Int, col: Int, to e: CellEdit) {
        guard row >= 0, row < rowCount, col >= 0, col < table.columns.count, !isDeleted(row) else { return }
        if isNew(row) {
            if case .text(let s) = e, s.isEmpty, SQLLiteral.isNumeric(type: table.columns[col].type) {
                newRows[row - rows.count][col] = nil; return
            }
            newRows[row - rows.count][col] = e
            return
        }
        let orig = original(row: row, col: col)
        let same: Bool
        switch e {
        case .null: same = orig == nil
        case .text(let s): same = orig == s
        case .defaultValue: same = false
        }
        if same { edits[row]?[col] = nil; if edits[row]?.isEmpty == true { edits[row] = nil } }
        else { edits[row, default: [:]][col] = e }
    }

    /// Appends a blank new row and returns its index.
    @discardableResult
    mutating func addRow() -> Int {
        newRows.append(Array(repeating: nil, count: table.columns.count))
        return rows.count + newRows.count - 1
    }

    /// New rows disappear; existing rows are marked (or unmarked when all of them are already marked).
    /// Returns true when row indices shifted (a new row was removed).
    @discardableResult
    mutating func delete(rows indexes: [Int]) -> Bool {
        let valid = indexes.filter { $0 >= 0 && $0 < rowCount }
        let existing = valid.filter { !isNew($0) }
        let unmark = !existing.isEmpty && existing.allSatisfy { deleted.contains($0) }
        for r in existing { if unmark { deleted.remove(r) } else { deleted.insert(r) } }
        let fresh = valid.filter { isNew($0) }.sorted(by: >)
        for r in fresh { newRows.remove(at: r - rows.count) }
        return !fresh.isEmpty
    }

    mutating func revert(row: Int) {
        if isNew(row) { newRows.remove(at: row - rows.count) }
        else { edits[row] = nil; deleted.remove(row) }
    }

    mutating func revertAll() { edits = [:]; newRows = []; deleted = [] }

    // MARK: Statements

    private func whereClause(for row: Int) -> String {
        let parts = table.keyIndexes.map { k -> String in
            let name = table.columns[k].name.sqlIdent
            guard let v = rows[row][k] else { return "\(name) IS NULL" }
            return "\(name) = \(SQLLiteral.value(v, type: table.columns[k].type))"
        }
        return parts.joined(separator: " AND ")
    }

    /// Deletes first, then updates, then inserts.
    func statements() -> [EditStatement] {
        var out: [EditStatement] = []
        let q = table.qualifiedName
        for r in deleted.sorted() {
            out.append(EditStatement(kind: .delete, sql: "DELETE FROM \(q) WHERE \(whereClause(for: r)) LIMIT 1"))
        }
        for r in edits.keys.sorted() where !deleted.contains(r) {
            guard let cols = edits[r], !cols.isEmpty else { continue }
            let sets = cols.keys.sorted().map { c in
                "\(table.columns[c].name.sqlIdent) = \(SQLLiteral.literal(cols[c]!, type: table.columns[c].type))"
            }
            out.append(EditStatement(kind: .update, sql: "UPDATE \(q) SET \(sets.joined(separator: ", ")) WHERE \(whereClause(for: r)) LIMIT 1"))
        }
        for nr in newRows {
            let set = nr.enumerated().compactMap { (i, e) in e.map { (i, $0) } }
            let cols = set.map { table.columns[$0.0].name.sqlIdent }.joined(separator: ", ")
            let vals = set.map { SQLLiteral.literal($0.1, type: table.columns[$0.0].type) }.joined(separator: ", ")
            out.append(EditStatement(kind: .insert, sql: "INSERT INTO \(q) (\(cols)) VALUES (\(vals))"))
        }
        return out
    }

    /// The exact script a submit would run.
    func previewScript() -> String {
        (["START TRANSACTION"] + statements().map(\.sql) + ["COMMIT"]).map { $0 + ";" }.joined(separator: "\n")
    }
}

// MARK: - Submission

struct SubmitReport: Equatable {
    var statements: Int
    var affected: Int
    var warnings: [String]
}

enum TableEditExecutor {
    /// Runs the statements as one unit on `conn`; undoes them and throws on the first error.
    ///
    /// In a session with a transaction open (or with `keepOpen`, in manual commit mode) they run after a savepoint and stay
    /// uncommitted: `START TRANSACTION` would commit the user's own work. Otherwise they get a transaction of their own.
    static func submit(_ statements: [EditStatement], on conn: DatabaseConnection, keepOpen: Bool = false) async throws -> SubmitReport {
        if conn.config.readOnly { throw DatabaseError.message("Connection \"\(conn.config.name)\" is read-only; refusing to submit changes.") }
        if conn.config.kind != .mysql { throw DatabaseError.message(EditRejection.clickHouse.reason) }
        guard !statements.isEmpty else { return SubmitReport(statements: 0, affected: 0, warnings: []) }
        let joins = keepOpen || conn.inTransaction
        _ = try await conn.execute(joins ? "SAVEPOINT \(savepoint)" : "START TRANSACTION", maxRows: 1)

        /// Undoes this submit and says what became of the changes.
        func undo() async -> String {
            guard joins else {
                _ = try? await conn.execute("ROLLBACK", maxRows: 1)
                return "All changes were rolled back."
            }
            let undone = (try? await conn.execute("ROLLBACK TO SAVEPOINT \(savepoint)", maxRows: 1)) != nil
            return undone ? "These changes were rolled back; your transaction is still open."
                          : "The server also rolled back your open transaction."
        }

        var report = SubmitReport(statements: statements.count, affected: 0, warnings: [])
        for (i, s) in statements.enumerated() {
            do {
                let r = try await conn.execute(s.sql, maxRows: 1)
                let n = r.affectedRows ?? 0
                report.affected += n
                if n != s.expectedAffected {
                    let what = s.kind == .insert ? "INSERT" : s.kind.rawValue.uppercased()
                    report.warnings.append("\(what) #\(i + 1) affected \(n) row\(n == 1 ? "" : "s") instead of \(s.expectedAffected)"
                        + (s.kind == .insert ? "" : " (the row may have changed or been deleted underneath, or the value was unchanged)"))
                }
            } catch {
                if DatabaseClient.isConnectionLost(error) { throw error }
                let outcome = await undo()
                throw DatabaseError.message("Statement \(i + 1) of \(statements.count) failed: \(error.localizedDescription)\n\(s.sql)\n\(outcome)")
            }
        }
        do { _ = try await conn.execute(joins ? "RELEASE SAVEPOINT \(savepoint)" : "COMMIT", maxRows: 1) }
        catch {
            // Without an answer nobody knows whether the commit arrived.
            if DatabaseClient.isConnectionLost(error) {
                throw DatabaseError.message("Connection closed while committing. Reload the rows to see whether the changes were saved.")
            }
            let outcome = await undo()
            throw DatabaseError.message("Commit failed: \(error.localizedDescription). \(outcome)")
        }
        return report
    }
    private static let savepoint = "moka_submit"
}
