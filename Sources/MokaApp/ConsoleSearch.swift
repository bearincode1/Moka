import AppKit
import MokaCore
import MokaDatabase

/// Saved consoles in Search Everywhere (double Shift).
enum ConsoleSearch {
    typealias Entry = (ConsoleFile, connectionName: String)

    /// Empty query: the five most recently edited. Otherwise fuzzy name matches (same scorer as files) first,
    /// then consoles whose SQL contains the query.
    static func rankConsoles(_ q: String, consoles: [Entry], limit: Int) -> [Entry] {
        let query = q.trimmingCharacters(in: .whitespaces)
        if query.isEmpty {
            return Array(consoles.sorted { $0.0.modified > $1.0.modified }.prefix(min(limit, 5)))
        }
        let compact = query.replacingOccurrences(of: " ", with: "")
        var named: [(Entry, Int)] = []
        var rest: [Entry] = []
        for c in consoles {
            if let s = Fuzzy.score(compact, c.0.name) {
                named.append((c, s * 3 + (c.0.name.lowercased().hasPrefix(compact.lowercased()) ? 500 : 0)))
            } else {
                rest.append(c)
            }
        }
        named.sort { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.0.modified > $1.0.0.modified }
        let content = rest.filter { c in
            ((try? String(contentsOf: c.0.url, encoding: .utf8)) ?? "").localizedCaseInsensitiveContains(query)
        }.sorted { $0.0.modified > $1.0.modified }
        return Array((named.map(\.0) + content).prefix(limit))
    }

    /// A source of consoles (the project's or the global store) and how to open one of its consoles.
    struct Source {
        var store: ConnectionStore
        var open: @MainActor (ConsoleFile) -> Void
    }

    struct Hit: Sendable {
        var file: ConsoleFile
        var connectionName: String
        var database: String?
        var source: Int
    }

    /// Lists and ranks consoles off the main actor (disk reads); checks for cancellation between sources.
    nonisolated static func search(_ q: String, stores: [ConnectionStore], limit: Int) async -> [Hit] {
        var entries: [Entry] = []
        var info: [URL: (Int, String?)] = [:]
        for (i, store) in stores.enumerated() {
            if Task.isCancelled { return [] }
            let connections = store.connections
            let names = Dictionary(connections.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
            let dbs = Dictionary(connections.map { ($0.id, $0.database) }, uniquingKeysWith: { a, _ in a })
            for (id, list) in store.consoleFiles.allConsoles(connections: connections.map(\.id)) {
                for f in list {
                    entries.append((f, names[id] ?? ""))
                    info[f.url] = (i, f.database ?? (dbs[id] ?? nil).flatMap { $0.isEmpty ? nil : $0 })
                }
            }
        }
        if Task.isCancelled { return [] }
        return rankConsoles(q, consoles: entries, limit: limit).map { f, conn in
            Hit(file: f, connectionName: conn, database: info[f.url]?.1, source: info[f.url]?.0 ?? 0)
        }
    }

    @MainActor
    static func items(_ q: String, sources: [Source], limit: Int) async -> [PaletteItem] {
        let hits = await search(q, stores: sources.map(\.store), limit: limit)
        return hits.map { h in
            let subtitle = h.database.map { "\(h.connectionName) · \($0)" } ?? h.connectionName
            let open = sources[h.source].open
            return PaletteItem(title: h.file.name, subtitle: subtitle, icon: "cylinder.split.1x2") { open(h.file) }
        }
    }

    /// The standalone window's palette: consoles of that window's store only.
    @MainActor
    static func showPalette(over controller: DatabaseWindowController, palette: PaletteController) {
        let source = Source(store: controller.store) { [weak controller] f in controller?.openConsole(f) }
        palette.show(over: controller.window, title: "Consoles", placeholder: "Type to search consoles") { q in
            await items(q, sources: [source], limit: 30)
        }
    }
}
