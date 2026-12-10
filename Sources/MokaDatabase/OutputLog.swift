import Foundation

public struct OutputEntry: Sendable {
    public enum Severity: Sendable { case info, warning, error }
    public var date: Date
    public var severity: Severity
    public var text: String
    public var statementSQL: String?
}

/// In-memory console output, newest last, capped at `limit` entries (oldest dropped).
public final class OutputLog {
    public static let limit = 1000
    public private(set) var entries: [OutputEntry] = []
    /// Entries appended since the last `clear` (trimmed ones included): `entries` holds the last `entries.count` of them.
    public private(set) var total = 0
    /// Bumped by `clear`, so a view knows its shown lines no longer belong to this log.
    public private(set) var generation = 0

    public init() {}

    public func clear() { entries.removeAll(); total = 0; generation += 1 }

    public func append(_ e: RunEvent, at date: Date = Date()) {
        switch e {
        case .started(_, let sql, let database):
            let oneLine = sql.split(whereSeparator: \.isNewline).joined(separator: " ")
            let prefix = (database?.isEmpty ?? true) ? "" : "[\(database!)] "
            add(date, .info, prefix + String(oneLine.prefix(120)), sql)
        case .finished(_, let r):
            let ms = Int((r.elapsed * 1000).rounded())
            if !r.columns.isEmpty {
                add(date, .info, "\(r.rows.count) rows retrieved in \(ms) ms" + (r.truncated ? " (truncated at LIMIT)" : ""))
            } else if let a = r.affectedRows {
                add(date, .info, "\(a) rows affected in \(ms) ms")
            } else {
                add(date, .info, "completed in \(ms) ms")
            }
            for w in r.warnings { add(date, .warning, w) }
        case .failed(_, let message):
            add(date, .error, message)
        case .info(let text):
            add(date, .info, text)
        }
    }

    private func add(_ date: Date, _ sev: OutputEntry.Severity, _ text: String, _ sql: String? = nil) {
        entries.append(OutputEntry(date: date, severity: sev, text: text, statementSQL: sql))
        total += 1
        if entries.count > Self.limit { entries.removeFirst(entries.count - Self.limit) }
    }
}
