import Foundation

/// The server's plan for a statement, in words.
enum ExplainPlan {
    static func canExplain(_ sql: String) -> Bool {
        ["select", "with", "insert", "update", "delete", "replace", "table"].contains(SQLText.firstKeyword(sql) ?? "")
    }
    static func statement(for sql: String) -> String { "EXPLAIN " + sql }

    /// What the access types of MySQL mean, from the slowest to the fastest.
    private static let access: [String: String] = [
        "all": "Full table scan", "index": "Full index scan", "range": "Index range", "index_subquery": "Index lookup in a subquery",
        "unique_subquery": "Unique lookup in a subquery", "index_merge": "Several indexes merged", "ref_or_null": "Index lookup, or NULL",
        "fulltext": "Full-text index", "ref": "Index lookup", "eq_ref": "Unique lookup, one row each", "const": "One row by its key",
        "system": "The only row", "null": "No table",
    ]

    /// MySQL's EXPLAIN table with readable columns; any other answer as it came (ClickHouse gives a text tree).
    static func readable(_ r: QueryResult) -> QueryResult {
        let names = r.columns.map { $0.lowercased() }
        guard let type = names.firstIndex(of: "type"), let table = names.firstIndex(of: "table"), names.contains("select_type") else { return r }
        func value(_ row: [String?], _ name: String) -> String? { names.firstIndex(of: name).flatMap { $0 < row.count ? row[$0] : nil } }
        var out = QueryResult(columns: ["Step", "Table", "How It Is Read", "Index", "Possible Indexes", "Rows to Read", "Rows Kept", "Notes"],
                              columnTypes: ["int", "varchar", "varchar", "varchar", "varchar", "bigint", "varchar", "varchar"], elapsed: r.elapsed)
        out.rows = r.rows.map { row in
            let kind = value(row, "select_type") ?? "", how = (row[type] ?? "null").lowercased()
            let table = [row[table], kind == "SIMPLE" || kind.isEmpty ? nil : "(\(kind.lowercased()))"].compactMap { $0 }.joined(separator: " ")
            let kept = value(row, "filtered").flatMap(Double.init).map { String(format: $0 == $0.rounded() ? "%.0f%%" : "%.2f%%", $0) }
            // A plan has no NULLs to tell apart: what the server leaves out is left empty.
            return [value(row, "id"), table, access[how] ?? row[type], value(row, "key"), value(row, "possible_keys"), value(row, "rows"), kept, value(row, "extra")].map { $0 ?? "" }
        }
        return out
    }
}
