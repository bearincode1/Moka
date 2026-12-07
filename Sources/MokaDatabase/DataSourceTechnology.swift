import AppKit
import MokaCore

/// A database technology offered by the "New Data Source" chooser.
/// MariaDB is represented as kind `.mysql` (same driver) with the name "MariaDB".
public struct DataSourceTechnology: Hashable, Identifiable, Sendable {
    public let id: String
    public let name: String
    /// nil = not supported yet ("Coming later").
    public let kind: DatabaseKind?
    public let defaultPort: Int?
    public let defaultUser: String
    let symbol: String
    let colorHex: UInt32
    let glyphIsDark: Bool

    public var isAvailable: Bool { kind != nil }

    public static let mysql = DataSourceTechnology(id: "mysql", name: "MySQL", kind: .mysql, defaultPort: 3306, defaultUser: "root",
                                                   symbol: "cylinder.split.1x2.fill", colorHex: 0x4479A1, glyphIsDark: false)
    public static let mariadb = DataSourceTechnology(id: "mariadb", name: "MariaDB", kind: .mysql, defaultPort: 3306, defaultUser: "root",
                                                     symbol: "cylinder.split.1x2.fill", colorHex: 0x2E86AB, glyphIsDark: false)
    public static let clickhouse = DataSourceTechnology(id: "clickhouse", name: "ClickHouse", kind: .clickhouse, defaultPort: 8123, defaultUser: "default",
                                                        symbol: "chart.bar.fill", colorHex: 0xFFCC00, glyphIsDark: true)
    public static let postgresql = DataSourceTechnology(id: "postgresql", name: "PostgreSQL", kind: nil, defaultPort: 5432, defaultUser: "postgres",
                                                        symbol: "cylinder.fill", colorHex: 0x336791, glyphIsDark: false)
    public static let sqlite = DataSourceTechnology(id: "sqlite", name: "SQLite", kind: nil, defaultPort: nil, defaultUser: "",
                                                    symbol: "internaldrive.fill", colorHex: 0x0F80CC, glyphIsDark: false)
    public static let redis = DataSourceTechnology(id: "redis", name: "Redis", kind: nil, defaultPort: 6379, defaultUser: "",
                                                   symbol: "square.stack.3d.up.fill", colorHex: 0xDC382D, glyphIsDark: false)

    public static let available: [DataSourceTechnology] = [.mysql, .mariadb, .clickhouse]
    public static let comingLater: [DataSourceTechnology] = [.postgresql, .sqlite, .redis]
    public static var all: [DataSourceTechnology] { available + comingLater }

    /// Case-insensitive filter by name or id; an empty query returns everything.
    public static func filter(_ query: String) -> (available: [DataSourceTechnology], comingLater: [DataSourceTechnology]) {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        func match(_ t: DataSourceTechnology) -> Bool { q.isEmpty || t.name.lowercased().contains(q) || t.id.contains(q) }
        return (available.filter(match), comingLater.filter(match))
    }

    /// The technology used to label an existing connection of the given kind.
    public static func forKind(_ kind: DatabaseKind) -> DataSourceTechnology { kind == .mysql ? .mysql : .clickhouse }

    /// A fresh connection config prefilled for this technology (nil when not available yet).
    public func makeConfig() -> ConnectionConfig? {
        guard let kind else { return nil }
        return ConnectionConfig(name: name, kind: kind, host: "127.0.0.1", port: defaultPort ?? kind.defaultPort(tls: false), user: defaultUser)
    }

    /// Small coloured badge icon; `connected` adds a green dot.
    @MainActor
    func icon(size: CGFloat = 16, connected: Bool = false, enabled: Bool = true) -> NSImage {
        let color = ChromeTheme.hex(colorHex)
        let glyph: NSColor = glyphIsDark ? ChromeTheme.hex(0x1E1F22) : .white
        let sym = symbol
        let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let body = rect.insetBy(dx: 0.5, dy: 0.5)
            color.withAlphaComponent(enabled ? 1 : 0.45).setFill()
            NSBezierPath(roundedRect: body, xRadius: size * 0.25, yRadius: size * 0.25).fill()
            let cfg = NSImage.SymbolConfiguration(pointSize: size * 0.58, weight: .bold).applying(.init(paletteColors: [glyph]))
            if let g = NSImage(systemSymbolName: sym, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
                let gs = g.size
                g.draw(in: NSRect(x: rect.midX - gs.width / 2, y: rect.midY - gs.height / 2, width: gs.width, height: gs.height))
            }
            if connected {
                let d = size * 0.4
                let dot = NSRect(x: rect.maxX - d + 1, y: rect.minY - 1, width: d, height: d)
                NSColor.black.withAlphaComponent(0.35).setFill(); NSBezierPath(ovalIn: dot.insetBy(dx: -1, dy: -1)).fill()
                ChromeTheme.hex(0x4CAF50).setFill(); NSBezierPath(ovalIn: dot).fill()
            }
            return true
        }
        img.isTemplate = false
        return img
    }
}
