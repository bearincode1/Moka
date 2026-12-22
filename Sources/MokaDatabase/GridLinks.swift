import AppKit
import UniformTypeIdentifiers

/// What both a console and the table view give their grids: following foreign keys, and exporting every row of a query.
@MainActor
enum GridLinks {
    /// Lets the grid follow the foreign keys of the one table it shows. `open` shows the rows of a table that meet a condition.
    static func connect(_ grid: ResultsGridView, to table: TableSource, service: DatabaseService, conn: DatabaseConnection,
                        open: @escaping (TableSource, String) -> Void) async {
        guard let details = try? await service.schema(for: table.connection).details(of: table.table, in: table.database, from: conn),
              !Task.isCancelled else { return }
        let names = grid.result.columns.map { $0.lowercased() }
        grid.foreignKey = { field in
            guard names.indices.contains(field) else { return nil }
            return details.foreignKeys.first { $0.columns.contains { $0.lowercased() == names[field] } }
        }
        grid.onFollow = { key, row in
            guard let condition = key.referencedRow(row) else { return NSSound.beep() }
            open(TableSource(connection: table.connection, database: key.referencedDatabase, table: key.referencedTable), condition)
        }
        // Finding who points here can be slow on a server with many tables: asked once, when first wanted.
        var known: [ForeignKey]?
        grid.referencingKeys = {
            if let known { return known }
            let keys = try await service.connection(for: table.connection).referencingKeys(of: table.table, in: table.database)
            known = keys
            return keys
        }
        grid.onFindReferences = { key, row in
            guard let condition = key.referencingRows(row) else { return NSSound.beep() }
            open(TableSource(connection: table.connection, database: key.database, table: key.table), condition)
        }
    }

    static func disconnect(_ grid: ResultsGridView) {
        grid.foreignKey = nil
        grid.onFollow = nil
        grid.referencingKeys = nil
        grid.onFindReferences = nil
    }

    /// Tests answer here, so no panel opens.
    static var fileForTesting: URL?

    /// Asks where to write every row of a query.
    static func exportFile(_ format: ResultFormat, name: String, in window: NSWindow?) async -> URL? {
        if let fileForTesting { return fileForTesting }
        let panel = NSSavePanel()
        panel.title = "Export All Rows"
        panel.message = "Runs the query again without a limit and saves every row."
        panel.allowedContentTypes = [UTType(filenameExtension: format.rawValue) ?? .plainText]
        panel.nameFieldStringValue = name + "." + format.rawValue
        let answer = if let window { await panel.beginSheetModal(for: window) } else { panel.runModal() }
        return answer == .OK ? panel.url : nil
    }

    /// Writes every row of `sql` to a file through a console's session, saying how far it is.
    static func export(_ sql: String, format: ResultFormat, table: String, to url: URL, session: ConsoleSession, database: String?,
                       on source: UUID, progress: @escaping (String) -> Void) async throws -> Int {
        let file = FullExport(format: format, table: table, to: url)
        let ticking = Task { @MainActor in
            while !Task.isCancelled {
                progress("Exporting… \(file.count) rows")
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
        defer { ticking.cancel() }
        try await session.export(sql, database: database, on: source, to: file)
        return file.count
    }
}
