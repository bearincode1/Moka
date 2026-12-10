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
            if s.rangeOfCharacter(from: CharacterSet(charactersIn: ",\"\n\r")) != nil {
                return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }
            return s
        }
        var lines: [String] = []
        if header { lines.append(r.columns.map { esc($0) }.joined(separator: ",")) }
        for row in rowsToExport(r, rows) { lines.append(row.map(esc).joined(separator: ",")) }
        return lines.joined(separator: "\n")
    }

    /// Aligned plain-text table in a Markdown fence. Cells are cut at 60 characters, line breaks show as ⏎.
    public static func textTable(_ r: QueryResult, rows: [Int]? = nil, header: Bool = true) -> String {
        guard !r.columns.isEmpty else { return "" }
        func cell(_ s: String?) -> String {
            guard let s else { return "NULL" }
            let flat = s.replacingOccurrences(of: "\r\n", with: "⏎").replacingOccurrences(of: "\n", with: "⏎")
                .replacingOccurrences(of: "\r", with: "⏎")
            return flat.count > 60 ? String(flat.prefix(59)) + "…" : flat
        }
        let head = r.columns.map { cell($0) }
        let body = rowsToExport(r, rows).map { row in r.columns.indices.map { cell($0 < row.count ? row[$0] : nil) } }
        let widths = r.columns.indices.map { i in ([head[i].count] + body.map { $0[i].count }).max() ?? 0 }
        func line(_ cells: [String]) -> String {
            let padded = cells.enumerated().map { i, c in c + String(repeating: " ", count: widths[i] - c.count) }
            return padded.joined(separator: " | ").replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        }
        var lines = ["```"]
        if header {
            lines.append(line(head))
            let last = widths.count - 1
            lines.append(widths.enumerated().map { i, w in
                String(repeating: "-", count: w + (i > 0 ? 1 : 0) + (i < last ? 1 : 0))
            }.joined(separator: "+"))
        }
        lines += body.map(line)
        lines.append("```")
        return lines.joined(separator: "\n")
    }

    static func isNumericType(_ t: String) -> Bool {
        let l = t.lowercased()
        if l.contains("char") || l.contains("text") || l.contains("string") || l.contains("date") || l.contains("time") { return false }
        return ["int", "decimal", "numeric", "float", "double", "real", "serial", "bit", "year"].contains { l.contains($0) }
    }

    private static func looksNumeric(_ s: String) -> Bool {
        s.range(of: #"^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?$"#, options: .regularExpression) != nil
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

/// Every format results can be copied or exported as.
public enum ResultFormat: String, CaseIterable {
    case tsv, csv, json, insert = "sql", textTable = "txt", xlsx

    public var title: String {
        switch self {
        case .tsv: return "TSV"
        case .csv: return "CSV"
        case .json: return "JSON"
        case .insert: return "SQL INSERT"
        case .textTable: return "Text table"
        case .xlsx: return "Excel"
        }
    }

    /// False for formats that are files only.
    public var isClipboard: Bool { self != .xlsx }

    /// Text for this format. `.xlsx` is binary: callers use `XLSXWriter`.
    public func encode(_ r: QueryResult, records: [Int]? = nil, table: String, header: Bool = true) -> String {
        switch self {
        case .tsv: return ResultExport.tsv(r, rows: records, header: header)
        case .csv: return ResultExport.csv(r, rows: records, header: header)
        case .json: return ResultExport.json(r, rows: records)
        case .insert: return ResultExport.insertSQL(r, table: table, rows: records)
        case .textTable: return ResultExport.textTable(r, rows: records, header: header)
        case .xlsx: preconditionFailure("xlsx is binary; use XLSXWriter")
        }
    }
}

/// The copy format and header choice the user last picked, kept across launches.
public struct CopyPreference {
    static let formatKey = "moka.db.copyFormat"
    static let headerKey = "moka.db.copyHeader"
    /// Posted when the copy format changes, so every grid's popup can follow.
    public static let changed = Notification.Name("moka.db.copyFormatChanged")

    public static var format: ResultFormat {
        get { UserDefaults.standard.string(forKey: formatKey).flatMap(ResultFormat.init(rawValue:)).flatMap { $0.isClipboard ? $0 : nil } ?? .tsv }
        set {
            guard newValue.isClipboard else { return }
            UserDefaults.standard.set(newValue.rawValue, forKey: formatKey)
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }

    public static var includeHeader: Bool {
        get { UserDefaults.standard.bool(forKey: headerKey) }
        set { UserDefaults.standard.set(newValue, forKey: headerKey) }
    }
}
