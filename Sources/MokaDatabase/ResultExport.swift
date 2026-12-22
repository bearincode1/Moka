import Foundation

/// Exports (a subset of) a query result to text formats.
public enum ResultExport {
    /// The rows to write. `bytes`: long binary values as a full `0x…` literal instead of their placeholder.
    private static func rowsToExport(_ r: QueryResult, _ idx: [Int]?, bytes: Bool = true) -> [[String?]] {
        let picked = idx.map { $0.filter { $0 >= 0 && $0 < r.rows.count } }
        guard bytes, !r.blobs.isEmpty else { return picked.map { $0.map { r.rows[$0] } } ?? r.rows }
        return (picked ?? Array(r.rows.indices)).map { i in
            guard let blobs = r.blobs[i] else { return r.rows[i] }
            var row = r.rows[i]
            for (col, data) in blobs where row.indices.contains(col) { row[col] = hexLiteral(data) }
            return row
        }
    }

    /// `0x…` with two upper-case digits per byte.
    static func hexLiteral(_ data: Data) -> String {
        let digits = Array("0123456789ABCDEF".utf8)
        var out = [UInt8]("0x".utf8)
        out.reserveCapacity(2 + data.count * 2)
        for b in data { out.append(digits[Int(b >> 4)]); out.append(digits[Int(b & 15)]) }
        return String(decoding: out, as: UTF8.self)
    }

    /// True for `0x` followed by whole bytes: how binary values are shown and how MySQL takes them.
    static func isHexLiteral(_ s: String) -> Bool {
        let u = s.utf8
        guard u.count >= 4, u.count.isMultiple(of: 2), s.hasPrefix("0x") else { return false }
        return u.dropFirst(2).allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 70) || ($0 >= 97 && $0 <= 102) }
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
        let body = rowsToExport(r, rows, bytes: false).map { row in r.columns.indices.map { cell($0 < row.count ? row[$0] : nil) } }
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

    private static func looksNumeric(_ s: String) -> Bool { NumberText.isNumber(s, strict: true) }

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
        let types = r.columns.indices.map { $0 < r.columnTypes.count ? r.columnTypes[$0] : "" }
        let numeric = types.map(isNumericType), binary = types.map(SQLLiteral.isBinary(type:))
        let picked = (rows ?? Array(r.rows.indices)).filter { r.rows.indices.contains($0) }
        return zip(picked, rowsToExport(r, picked)).map { index, row in
            let vals = row.enumerated().map { (i, v) -> String in
                if let keyword = r.sqlKeywords[index]?[i] { return keyword }
                guard let v else { return "NULL" }
                // Binary values go as hex literals: quoted, the server would store the characters "0x…".
                if i < binary.count, binary[i], isHexLiteral(v) { return v }
                return (i < numeric.count && numeric[i] && looksNumeric(v)) ? v : v.sqlLiteral
            }.joined(separator: ", ")
            return "INSERT INTO \(table.sqlIdent) (\(cols)) VALUES (\(vals));"
        }.joined(separator: "\n")
    }
}

/// Whether a text is a number that can go unquoted into SQL or JSON. Asked for every exported cell, so it reads bytes.
enum NumberText {
    /// `strict`: as JSON writes numbers, so no plus sign, no leading zeros and digits on both sides of the point.
    static func isNumber(_ s: String, strict: Bool = false) -> Bool {
        var it = s.utf8.makeIterator()
        var c = it.next()
        func isDigit(_ b: UInt8?) -> Bool { b.map { $0 >= 48 && $0 <= 57 } ?? false }
        func digits() -> Int { var n = 0; while isDigit(c) { n += 1; c = it.next() }; return n }
        if c == 45 || (c == 43 && !strict) { c = it.next() }
        let startsWithZero = c == 48
        let whole = digits()
        if strict, whole == 0 || (startsWithZero && whole > 1) { return false }
        if c == 46 {
            c = it.next()
            let part = digits()
            if part == 0, strict || whole == 0 { return false }
        } else if whole == 0 { return false }
        if c == 101 || c == 69 {
            c = it.next()
            if c == 45 || c == 43 { c = it.next() }
            if digits() == 0 { return false }
        }
        return c == nil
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
