import Foundation

/// Exports (a subset of) a query result to text formats.
public enum ResultExport {
    private static func rowsToExport(_ r: QueryResult, _ idx: [Int]?) -> [[String?]] {
        guard let idx else { return r.rows }
        return idx.filter { $0 >= 0 && $0 < r.rows.count }.map { r.rows[$0] }
    }

    public static func tsv(_ r: QueryResult, rows: [Int]? = nil, header: Bool = true) -> String {
        func esc(_ s: String?) -> String {
            (s ?? "").replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        }
        var lines: [String] = []
        if header { lines.append(r.columns.map { esc($0) }.joined(separator: "\t")) }
        for row in rowsToExport(r, rows) { lines.append(row.map(esc).joined(separator: "\t")) }
        return lines.joined(separator: "\n")
    }

    public static func csv(_ r: QueryResult, rows: [Int]? = nil, header: Bool = true) -> String {
        func esc(_ s: String?) -> String {
            guard let s else { return "" }
            if s.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) {
                return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }
            return s
        }
        var lines: [String] = []
        if header { lines.append(r.columns.map { esc($0) }.joined(separator: ",")) }
        for row in rowsToExport(r, rows) { lines.append(row.map(esc).joined(separator: ",")) }
        return lines.joined(separator: "\n")
    }

    static func isNumericType(_ t: String) -> Bool {
        let l = t.lowercased()
        if l.contains("char") || l.contains("text") || l.contains("string") || l.contains("date") || l.contains("time") { return false }
        return ["int", "decimal", "numeric", "float", "double", "real", "serial", "bit", "year"].contains { l.contains($0) }
    }

    private static func looksNumeric(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        var seenDigit = false, seenDot = false
        for (i, ch) in s.enumerated() {
            if ch.isASCII, ch.isNumber { seenDigit = true }
            else if ch == "-" && i == 0 { continue }
            else if ch == "." && !seenDot { seenDot = true }
            else { return false }
        }
        return seenDigit
    }

    static func jsonString(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if u.value < 0x20 { out += String(format: "\\u%04x", u.value) } else { out.unicodeScalars.append(u) }
            }
        }
        return out + "\""
    }

    public static func json(_ r: QueryResult, rows: [Int]? = nil) -> String {
        let numeric = (0..<r.columns.count).map { $0 < r.columnTypes.count && isNumericType(r.columnTypes[$0]) }
        var objs: [String] = []
        for row in rowsToExport(r, rows) {
            var parts: [String] = []
            for (i, col) in r.columns.enumerated() {
                let v = i < row.count ? row[i] : nil
                let js: String
                if let v { js = (numeric[i] && looksNumeric(v)) ? v : jsonString(v) } else { js = "null" }
                parts.append("    \(jsonString(col)): \(js)")
            }
            objs.append("  {\n" + parts.joined(separator: ",\n") + "\n  }")
        }
        return objs.isEmpty ? "[]" : "[\n" + objs.joined(separator: ",\n") + "\n]"
    }

    public static func insertSQL(_ r: QueryResult, table: String, rows: [Int]? = nil) -> String {
        let cols = r.columns.map { $0.sqlIdent }.joined(separator: ", ")
        let numeric = (0..<r.columns.count).map { $0 < r.columnTypes.count && isNumericType(r.columnTypes[$0]) }
        return rowsToExport(r, rows).map { row in
            let vals = row.enumerated().map { (i, v) -> String in
                guard let v else { return "NULL" }
                return (i < numeric.count && numeric[i] && looksNumeric(v)) ? v : v.sqlLiteral
            }.joined(separator: ", ")
            return "INSERT INTO \(table.sqlIdent) (\(cols)) VALUES (\(vals));"
        }.joined(separator: "\n")
    }
}
