import AppKit

// What the results grid works on, apart from drawing: which cells are selected, in what order the rows show, and how
// cells travel through the clipboard.

struct GridCellID: Hashable { var row: Int; var col: Int }

/// A rectangle of cells.
struct GridRange: Equatable {
    var rows: ClosedRange<Int>
    var cols: ClosedRange<Int>
    init(_ a: GridCellID, _ b: GridCellID) {
        rows = min(a.row, b.row)...max(a.row, b.row)
        cols = min(a.col, b.col)...max(a.col, b.col)
    }
    func contains(_ c: GridCellID) -> Bool { rows.contains(c.row) && cols.contains(c.col) }
}

/// The selected cells: rectangles, the last of which is the one the keyboard extends from `anchor` to `focus`.
struct GridSelection: Equatable {
    private(set) var ranges: [GridRange] = []
    private(set) var anchor: GridCellID?
    /// The cell the user is on.
    private(set) var focus: GridCellID?

    var isEmpty: Bool { ranges.isEmpty }
    func contains(_ c: GridCellID) -> Bool { ranges.contains { $0.contains(c) } }
    var rows: IndexSet { ranges.reduce(into: IndexSet()) { $0.insert(integersIn: $1.rows) } }
    var cols: IndexSet { ranges.reduce(into: IndexSet()) { $0.insert(integersIn: $1.cols) } }
    /// One cell and nothing else.
    var single: GridCellID? {
        guard ranges.count == 1, let r = ranges.first, r.rows.count == 1, r.cols.count == 1 else { return nil }
        return GridCellID(row: r.rows.lowerBound, col: r.cols.lowerBound)
    }

    mutating func clear() { self = GridSelection() }
    mutating func select(_ c: GridCellID) { ranges = [GridRange(c, c)]; anchor = c; focus = c }
    mutating func add(_ c: GridCellID) { ranges.append(GridRange(c, c)); anchor = c; focus = c }
    mutating func extend(to c: GridCellID) {
        guard let a = anchor, !ranges.isEmpty else { return select(c) }
        ranges[ranges.count - 1] = GridRange(a, c)
        focus = c
    }
    /// Whole rows, from the cell the selection started on.
    mutating func selectRows(_ from: Int, _ to: Int, lastCol: Int, adding: Bool = false) {
        let r = GridRange(GridCellID(row: from, col: 0), GridCellID(row: to, col: max(0, lastCol)))
        ranges = adding ? ranges + [r] : [r]
        anchor = GridCellID(row: from, col: 0)
        focus = GridCellID(row: to, col: 0)
    }
    mutating func selectColumns(_ from: Int, _ to: Int, lastRow: Int) {
        ranges = [GridRange(GridCellID(row: 0, col: from), GridCellID(row: max(0, lastRow), col: to))]
        anchor = GridCellID(row: 0, col: from)
        focus = GridCellID(row: 0, col: to)
    }
    mutating func selectRows(_ set: IndexSet, lastCol: Int) {
        clear()
        for r in set.rangeView { selectRows(r.lowerBound, r.upperBound - 1, lastCol: lastCol, adding: true) }
    }

    /// Moves the focus by some cells, staying inside the grid; `extending` grows the last rectangle instead.
    mutating func move(rows dr: Int, cols dc: Int, extending: Bool, in size: (rows: Int, cols: Int)) {
        guard size.rows > 0, size.cols > 0 else { return }
        let from = focus ?? GridCellID(row: 0, col: 0)
        let moved = focus == nil ? from : GridCellID(row: min(max(from.row + dr, 0), size.rows - 1), col: min(max(from.col + dc, 0), size.cols - 1))
        if extending { extend(to: moved) } else { select(moved) }
    }

    /// Tab order: right along the row, then the start of the next one (and back with `backwards`).
    mutating func step(backwards: Bool, in size: (rows: Int, cols: Int)) {
        guard size.rows > 0, size.cols > 0 else { return }
        guard let f = focus else { return select(GridCellID(row: 0, col: 0)) }
        let i = f.row * size.cols + f.col + (backwards ? -1 : 1)
        guard (0..<size.rows * size.cols).contains(i) else { return }
        select(GridCellID(row: i / size.cols, col: i % size.cols))
    }

    /// Drops what is outside a grid that got smaller.
    mutating func clip(to size: (rows: Int, cols: Int)) {
        guard size.rows > 0, size.cols > 0 else { return clear() }
        func inside(_ c: GridCellID) -> GridCellID { GridCellID(row: min(c.row, size.rows - 1), col: min(c.col, size.cols - 1)) }
        ranges = ranges.filter { $0.rows.lowerBound < size.rows && $0.cols.lowerBound < size.cols }.map {
            GridRange(GridCellID(row: $0.rows.lowerBound, col: $0.cols.lowerBound), inside(GridCellID(row: $0.rows.upperBound, col: $0.cols.upperBound)))
        }
        anchor = ranges.isEmpty ? nil : anchor.map(inside)
        focus = ranges.isEmpty ? nil : focus.map(inside)
    }
}

// MARK: - Order of the rows

struct GridSort: Equatable, Hashable, Sendable { var field: Int; var ascending: Bool }

/// Which records of a loaded result show, and in what order: the text filter, filters by value and the sort.
struct RowArrangement: Equatable, Sendable {
    struct ValueFilter: Equatable, Sendable { var field: Int; var value: String?; var excludes = false }
    var term = ""
    var values: [ValueFilter] = []
    var sort: [GridSort] = []

    /// Every record, as it came.
    var isNatural: Bool { trimmed.isEmpty && values.isEmpty && sort.isEmpty }
    var filters: Bool { !trimmed.isEmpty || !values.isEmpty }
    private var trimmed: String { term.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The records to show; nil when they are all there in their own order. Pure, so a big result is arranged off the main
    /// thread.
    func order(_ rows: [[String?]], isCancelled: () -> Bool = { false }) -> [Int]? {
        guard !isNatural else { return nil }
        let term = trimmed
        var out: [Int] = []
        out.reserveCapacity(rows.count)
        for (i, row) in rows.enumerated() {
            if i & 1023 == 0, isCancelled() { return [] }
            guard values.allSatisfy({ f in ((f.field < row.count ? row[f.field] : nil) == f.value) != f.excludes }) else { continue }
            guard term.isEmpty || row.contains(where: { ($0 ?? "NULL").range(of: term, options: .caseInsensitive) != nil }) else { continue }
            out.append(i)
        }
        guard !sort.isEmpty, !isCancelled() else { return out }
        let keys = sort.map { s in out.map { SortValue(s.field < rows[$0].count ? rows[$0][s.field] : nil) } }
        let places = Array(out.indices).sorted { a, b in
            for (k, s) in sort.enumerated() {
                switch SortValue.compare(keys[k][a], keys[k][b]) {
                case .orderedSame: continue
                case .orderedAscending: return s.ascending
                case .orderedDescending: return !s.ascending
                }
            }
            return a < b
        }
        return places.map { out[$0] }
    }
}

/// A value ready to compare: numbers by size, text as people sort it, NULL before everything (as MySQL does).
enum SortValue {
    case null, number(Double, String), text(String)

    init(_ s: String?) {
        guard let s else { self = .null; return }
        if let first = s.utf8.first, (first >= 48 && first <= 57) || first == 45 || first == 46, let d = Double(s), !s.hasPrefix("0x") { self = .number(d, s) }
        else { self = .text(s) }
    }

    static func compare(_ a: SortValue, _ b: SortValue) -> ComparisonResult {
        switch (a, b) {
        case (.null, .null): return .orderedSame
        case (.null, _): return .orderedAscending
        case (_, .null): return .orderedDescending
        case (.number(let x, let s), .number(let y, let t)):
            if x != y { return x < y ? .orderedAscending : .orderedDescending }
            // Past 2^53 different integers become the same double: their digits decide.
            guard abs(x) >= 9e15, s != t, !s.contains("."), !t.contains(".") else { return .orderedSame }
            let less = s.count != t.count ? s.count < t.count : s < t
            return less != (x < 0) ? .orderedAscending : .orderedDescending
        case (.number(_, let s), .text(let t)), (.text(let s), .number(_, let t)), (.text(let s), .text(let t)):
            return s.caseInsensitiveCompare(t)
        }
    }
}

/// Maps the rows on screen back to the records of the result.
struct ResultPresentation {
    /// The records to show, in order; nil for all of them as they came.
    private(set) var matches: [Int]?
    private(set) var recordCount = 0

    /// `added`: the records after the loaded ones (new rows), which always show, at the end.
    mutating func update(count: Int, order: [Int]?, added: Range<Int>? = nil) {
        matches = order.map { $0 + (added.map(Array.init) ?? []) }
        recordCount = matches?.count ?? count
    }

    func record(at index: Int) -> Int? {
        guard (0..<recordCount).contains(index) else { return nil }
        return matches?[index] ?? index
    }
    func index(of record: Int) -> Int? { matches.map { $0.firstIndex(of: record) } ?? (record < recordCount ? record : nil) }
}

// MARK: - Columns the user arranged

/// Widths, order and hidden columns of a result, by column. Kept for the next result with the same columns.
struct ColumnLayout: Codable, Equatable {
    var order: [String] = []
    var widths: [String: Double] = [:]
    var hidden: Set<String> = []
    var isDefault: Bool { order.isEmpty && widths.isEmpty && hidden.isEmpty }

    /// Names made unique, so `SELECT a.id, b.id` has two columns.
    static func ids(_ names: [String]) -> [String] {
        var seen: [String: Int] = [:]
        return names.map { n in
            let k = seen[n, default: 0]
            seen[n] = k + 1
            return k == 0 ? n : "\(n)#\(k + 1)"
        }
    }

    /// The fields to show, in order. Columns the layout does not know stay where the result has them.
    func fields(_ ids: [String]) -> [Int] {
        let index = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
        var out = order.compactMap { index[$0] }
        for i in ids.indices where !out.contains(i) {
            let before = out.lastIndex { $0 < i }
            out.insert(i, at: order.isEmpty ? out.count : before.map { $0 + 1 } ?? 0)
        }
        return out.filter { !hidden.contains(ids[$0]) }
    }
}

// MARK: - Clipboard

/// Cells on the clipboard. Beside the text for other programs, an exact copy keeps NULL apart from an empty string.
enum GridClipboard {
    static let type = NSPasteboard.PasteboardType("dev.moka.grid-cells")

    static func write(_ cells: [[String?]], text: String, to pb: NSPasteboard = .general) {
        pb.clearContents()
        pb.setString(text, forType: .string)
        if let data = try? JSONEncoder().encode(cells) { pb.setData(data, forType: type) }
    }

    static func read(_ pb: NSPasteboard = .general) -> [[String?]]? {
        if let data = pb.data(forType: type), let cells = try? JSONDecoder().decode([[String?]].self, from: data) { return cells }
        guard let text = pb.string(forType: .string), !text.isEmpty else { return nil }
        return DelimitedText.parse(text, separator: "\t")
    }
}

/// Reads CSV and TSV text: quoted fields, doubled quotes, line breaks inside quotes.
enum DelimitedText {
    static func parse(_ text: String, separator: Character) -> [[String]] {
        var rows: [[String]] = [], row: [String] = [], field = ""
        var quoted = false, wasQuoted = false
        var it = text.makeIterator()
        var pending: Character?
        func nextChar() -> Character? { if let p = pending { pending = nil; return p }; return it.next() }
        func endField() { row.append(field); field = ""; wasQuoted = false }
        while let c = nextChar() {
            if quoted {
                if c == "\"" {
                    if let n = nextChar() { if n == "\"" { field.append("\"") } else { quoted = false; pending = n } } else { quoted = false }
                } else { field.append(c) }
            } else if c == "\"", field.isEmpty, !wasQuoted { quoted = true; wasQuoted = true }
            else if c == separator { endField() }
            else if c.isNewline { endField(); rows.append(row); row = [] }
            else { field.append(c) }
        }
        if !field.isEmpty || !row.isEmpty || wasQuoted { endField(); rows.append(row) }
        return rows
    }

    /// The separator a file most likely uses, from its first line.
    static func separator(of text: String) -> Character {
        let line = text.prefix { !$0.isNewline }
        return [",", ";", "\t", "|"].max { a, b in line.filter { $0 == a }.count < line.filter { $0 == b }.count } ?? ","
    }
}
