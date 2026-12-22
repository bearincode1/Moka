import Foundation

/// A table of a data source.
struct TableSource: Hashable, Codable {
    var connection: UUID
    var database: String
    var table: String
    var sqlName: String { database.sqlIdent + "." + table.sqlIdent }
}

/// What the table view asks the server: one page of a table, filtered and sorted there.
struct TableQuery: Equatable {
    var source: TableSource
    /// What follows WHERE and ORDER BY, as the user typed it.
    var condition = "" { didSet { if condition != oldValue { offset = 0 } } }
    var order = "" { didSet { if order != oldValue { offset = 0 } } }
    var pageSize = 500
    var offset = 0

    private var filter: String {
        let c = Self.clause(condition, after: "where"), o = Self.clause(order, after: "order by")
        // Each on lines of its own: a comment at the end of one must not swallow the next.
        return (c.isEmpty ? "" : "\nWHERE \(c)") + (o.isEmpty ? "" : "\nORDER BY \(o)")
    }
    /// Every row, for an export or a console.
    var allRows: String { "SELECT * FROM \(source.sqlName)" + filter }
    /// One page, and one row more that tells whether another page follows.
    var page: String { allRows + "\nLIMIT \(pageSize + 1)" + (offset > 0 ? " OFFSET \(offset)" : "") }
    var count: String {
        let c = Self.clause(condition, after: "where")
        return "SELECT COUNT(*) FROM \(source.sqlName)" + (c.isEmpty ? "" : "\nWHERE \(c)")
    }

    /// The text of a field without the keyword the user may have typed too, and without a `;` at its end.
    static func clause(_ text: String, after keyword: String) -> String {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix(";") { s = String(s.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        let pattern = "^" + keyword.replacingOccurrences(of: " ", with: "\\s+") + "\\b\\s*"
        if let r = s.range(of: pattern, options: [.regularExpression, .caseInsensitive]) { s.removeSubrange(r) }
        return s
    }

    /// Why the fields cannot be sent: they are only a condition and an order, never another statement.
    var problem: String? {
        for (name, text) in [("WHERE", Self.clause(condition, after: "where")), ("ORDER BY", Self.clause(order, after: "order by"))] where !text.isEmpty {
            guard let tokens = SQLText.tokens(text) else { return "The \(name) field has a quote or a comment that is not closed." }
            var depth = 0
            for t in tokens where t.text == "(" || t.text == ")" {
                depth += t.text == "(" ? 1 : -1
                if depth < 0 { break }
            }
            if depth != 0 { return "The parentheses in the \(name) field do not match." }
            if SQLText.split("SELECT 1 \(name)\n" + text).count != 1 || tokens.contains(where: { $0.text == ";" }) { return "The \(name) field holds more than one statement." }
        }
        return SQLText.isReadOnly(allRows) ? nil : "These fields can only read rows."
    }

    // MARK: Sort and filter from the grid

    /// The sort marks for an ORDER BY of plain columns; none when it is anything else.
    func sorts(columns: [String]) -> [GridSort] {
        let words = (SQLText.tokens(Self.clause(order, after: "order by")) ?? []).filter { $0.kind != .whitespace && $0.kind != .comment }
        var out: [GridSort] = []
        for part in words.split(whereSeparator: { $0.text == "," }) {
            let texts = part.map(\.text)
            guard let first = texts.first, texts.count <= 2 else { return [] }
            let name = first.hasPrefix("`") ? String(first.dropFirst().dropLast()).replacingOccurrences(of: "``", with: "`") : first
            guard let field = columns.firstIndex(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else { return [] }
            let direction = texts.count == 2 ? texts[1].lowercased() : "asc"
            guard direction == "asc" || direction == "desc" else { return [] }
            out.append(GridSort(field: field, ascending: direction == "asc"))
        }
        return out
    }

    static func order(_ sorts: [GridSort], columns: [String]) -> String {
        sorts.filter { columns.indices.contains($0.field) }.map { SQLCompleter.quoted(columns[$0.field]) + ($0.ascending ? "" : " DESC") }.joined(separator: ", ")
    }

    /// Adds "this column has this value" (or has not) to the condition.
    mutating func filter(column: String, value: String?, excludes: Bool) {
        let name = SQLCompleter.quoted(column)
        let new: String
        if let value {
            let literal = ResultExport.isHexLiteral(value) ? value : SQLLiteral.quoted(value)
            // NULL is neither equal nor different for a server, but a row without the value is one of the others.
            new = excludes ? "(\(name) <> \(literal) OR \(name) IS NULL)" : "\(name) = \(literal)"
        } else { new = "\(name) IS \(excludes ? "NOT " : "")NULL" }
        let old = Self.clause(condition, after: "where")
        let mixes = !Set(SQLText.words(old, topLevelOnly: true)).isDisjoint(with: ["or", "xor"]) || old.contains("||") || old.contains("--") || old.contains("#")
        condition = old.isEmpty ? new : (mixes ? "(\(old)\n)" : old) + " AND " + new
    }
}
