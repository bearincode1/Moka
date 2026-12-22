import Foundation

/// Conditions that join a table to those already in a statement: by foreign key, or, where no key says so, by the usual
/// names (`orders.user_id` and `users.id`).
enum SQLJoins {
    struct Table {
        /// The name the table goes by in the statement: its alias, or itself.
        var name: String
        var table: String
        var database: String?
        var columns: [String]
        /// Keys of this table and keys of others that point at it.
        var links: [ForeignKey] = []
    }
    struct Condition: Equatable { var text: String; var detail: String }

    /// What may follow `JOIN new ON`, the nearest table first.
    static func conditions(joining new: Table, to others: [Table]) -> [Condition] {
        var out: [Condition] = []
        func add(_ c: Condition) { if !out.contains(where: { $0.text == c.text }) { out.append(c) } }
        for other in others.reversed() {
            let keys = keyConditions(new, other)
            keys.forEach(add)
            if keys.isEmpty { nameConditions(new, other).forEach(add) }
        }
        return out
    }

    /// Tables one key away from those in the statement, with the condition that joins them.
    static func tables(linkedTo others: [Table]) -> [(table: String, database: String, condition: Condition)] {
        var out: [(table: String, database: String, condition: Condition)] = []
        for other in others.reversed() {
            for key in other.links {
                // The table at the other end; a key from a table to itself needs an alias, which is the user's to choose.
                let pointsAway = same(key.table, other.table) && sameDatabase(key.database, other.database)
                let (table, database) = pointsAway ? (key.referencedTable, key.referencedDatabase) : (key.table, key.database)
                guard !same(table, other.table), !others.contains(where: { same($0.table, table) }) else { continue }
                let new = Table(name: table, table: table, database: database, columns: [], links: [key])
                guard let c = keyConditions(new, other).first, !out.contains(where: { $0.condition == c }) else { continue }
                out.append((table, database, c))
            }
        }
        return out
    }

    private static func same(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }
    /// A table named without its schema is in the console's: that is not known here, so it counts as the same.
    private static func sameDatabase(_ a: String, _ b: String?) -> Bool { b.map { same(a, $0) } ?? true }

    private static func keyConditions(_ a: Table, _ b: Table) -> [Condition] {
        var seen = Set<ForeignKey>()
        return (a.links + b.links).filter { seen.insert($0).inserted }.compactMap { key in
            func ends(_ from: Table, _ to: Table) -> Bool {
                same(key.table, from.table) && sameDatabase(key.database, from.database)
                    && same(key.referencedTable, to.table) && sameDatabase(key.referencedDatabase, to.database)
            }
            let columns: [(String, String)]
            if ends(a, b) { columns = Array(zip(key.columns, key.referencedColumns)) }
            else if ends(b, a) { columns = Array(zip(key.referencedColumns, key.columns)) }
            else { return nil }
            return Condition(text: columns.map { equal(a.name, $0.0, b.name, $0.1) }.joined(separator: " AND "), detail: "foreign key")
        }
    }

    private static func nameConditions(_ a: Table, _ b: Table) -> [Condition] {
        func column(_ name: String, in t: Table) -> String? { t.columns.first { same($0, name) } }
        /// `from.user_id = to.id`, for a table "users" or "user".
        func points(_ from: Table, _ to: Table) -> (String, String)? {
            guard let id = column("id", in: to) else { return nil }
            for stem in singulars(of: to.table) {
                for name in [stem + "_id", stem + "id"] { if let c = column(name, in: from) { return (c, id) } }
            }
            return nil
        }
        if let (c, id) = points(a, b) { return [Condition(text: equal(a.name, c, b.name, id), detail: "by name")] }
        if let (c, id) = points(b, a) { return [Condition(text: equal(a.name, id, b.name, c), detail: "by name")] }
        return a.columns.filter { $0.lowercased().hasSuffix("id") && !same($0, "id") }.compactMap { name in
            column(name, in: b).map { Condition(text: equal(a.name, name, b.name, $0), detail: "same column") }
        }
    }

    private static func equal(_ a: String, _ x: String, _ b: String, _ y: String) -> String {
        "\(SQLCompleter.quoted(a)).\(SQLCompleter.quoted(x)) = \(SQLCompleter.quoted(b)).\(SQLCompleter.quoted(y))"
    }

    /// "categories" → "categories", "category"; "addresses" → "addresses", "addresse", "address".
    static func singulars(of table: String) -> [String] {
        let t = table.lowercased()
        var out = [t]
        if t.hasSuffix("ies") { out.append(t.dropLast(3) + "y") }
        if t.hasSuffix("s") { out.append(String(t.dropLast())) }
        if t.hasSuffix("es") { out.append(String(t.dropLast(2))) }
        return out
    }
}
