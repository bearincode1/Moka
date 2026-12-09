import Foundation

/// Maps visible cells back to query records. A page bounds the number of native table columns
/// needed when a large result is transposed.
struct ResultPresentation {
    static let pageSize = 64
    var transposed = false
    var page = 0
    private(set) var matches: [Int]?
    private(set) var recordCount = 0

    mutating func update(count: Int, filter: String, matchesRow: (Int, String) -> Bool) {
        let term = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        matches = term.isEmpty ? nil : (0..<count).filter { matchesRow($0, term) }
        recordCount = matches?.count ?? count
        page = min(max(0, page), max(0, recordCount - 1) / Self.pageSize)
    }

    var pageStart: Int { page * Self.pageSize }
    var pageCount: Int { min(Self.pageSize, max(0, recordCount - pageStart)) }

    func record(at index: Int) -> Int? {
        guard (0..<recordCount).contains(index) else { return nil }
        return matches?[index] ?? index
    }

    func cell(row: Int, column: Int, fields: Int) -> (record: Int, field: Int)? {
        let field = transposed ? row : column
        guard (0..<fields).contains(field), !transposed || (0..<pageCount).contains(column),
              let record = record(at: transposed ? pageStart + column : row) else { return nil }
        return (record, field)
    }
}
