import AppKit
import UniformTypeIdentifiers

/// Rows of a text file on their way into a table.
struct CSVImport {
    var rows: [[String]]
    /// The first line has the names of the columns.
    var hasHeader: Bool
    /// An empty text value means NULL, where the column allows it.
    var emptyIsNull = true

    /// Reads the text; the first line is taken for names when it names columns of the table.
    init(text: String, columns: [ColumnInfo]) {
        rows = DelimitedText.parse(text, separator: DelimitedText.separator(of: text)).filter { $0 != [""] }
        let known = Set(columns.map { $0.name.lowercased() })
        hasHeader = rows.first.map { line in line.contains { known.contains(Self.name($0)) } } ?? false
    }

    private static func name(_ s: String) -> String { s.trimmingCharacters(in: .whitespaces).lowercased() }

    /// UTF-8 or UTF-16, as spreadsheets write them, else Latin 1.
    static func read(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]), let s = String(data: data, encoding: .utf16) { return s }
        let bare = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data
        return String(data: bare, encoding: .utf8) ?? String(data: bare, encoding: .isoLatin1) ?? ""
    }

    var dataRows: ArraySlice<[String]> { hasHeader ? rows.dropFirst() : rows[...] }

    /// Which place in a line goes to which column: by name with a header, by position without one.
    func mapping(_ columns: [ColumnInfo]) -> [(place: Int, column: ColumnInfo)] {
        guard hasHeader, let header = rows.first else {
            return Array(zip(0..<(rows.first?.count ?? 0), columns.filter { !$0.isGenerated }).map { (place: $0, column: $1) })
        }
        var used = Set<String>()
        return header.enumerated().compactMap { i, h in
            guard let c = columns.first(where: { $0.name.lowercased() == Self.name(h) }), !c.isGenerated, used.insert(c.name).inserted else { return nil }
            return (i, c)
        }
    }
    /// Names in the file that the table does not have.
    func unknown(_ columns: [ColumnInfo]) -> [String] {
        guard hasHeader, let header = rows.first else { return [] }
        let known = Set(columns.map { $0.name.lowercased() })
        return header.filter { !known.contains(Self.name($0)) }
    }

    private func literal(_ v: String?, _ c: ColumnInfo) -> String {
        guard let v, v != "\\N" else { return c.nullable ? "NULL" : "DEFAULT" }
        if v.isEmpty {
            let isText = ["char", "text", "string", "enum", "set"].contains { c.type.lowercased().contains($0) }
            if !isText || emptyIsNull { if c.nullable { return "NULL" }; if !isText { return "DEFAULT" } }
        }
        return SQLLiteral.value(v, type: c.type)
    }

    /// INSERT statements of some hundred rows each, with the numbers of the rows they hold (from 1).
    func statements(into table: TableSource, columns: [ColumnInfo], batch: Int = 500, bytes: Int = 500_000) -> [(rows: ClosedRange<Int>, sql: String)] {
        let map = mapping(columns)
        guard !map.isEmpty else { return [] }
        let head = "INSERT INTO \(table.sqlName) (\(map.map { $0.column.name.sqlIdent }.joined(separator: ", "))) VALUES\n"
        var out: [(ClosedRange<Int>, String)] = []
        var values: [String] = [], size = 0, first = 1, n = 0
        func flush() {
            guard !values.isEmpty else { return }
            out.append((first...n, head + values.joined(separator: ",\n")))
            values = []; size = 0; first = n + 1
        }
        for row in dataRows {
            n += 1
            let line = "(" + map.map { literal($0.place < row.count ? row[$0.place] : nil, $0.column) }.joined(separator: ", ") + ")"
            values.append(line)
            size += line.utf8.count
            if values.count >= batch || size >= bytes { flush() }
        }
        flush()
        return out
    }

    // MARK: Asking

    @MainActor
    static func chooseFile(for table: String, in window: NSWindow?) async -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Import into \(table)"
        panel.message = "Choose a CSV or TSV file. Its rows are added to “\(table)”."
        panel.allowedContentTypes = [.commaSeparatedText, .tabSeparatedText, .plainText]
        let answer = if let window { await panel.beginSheetModal(for: window) } else { panel.runModal() }
        return answer == .OK ? panel.url : nil
    }
}
