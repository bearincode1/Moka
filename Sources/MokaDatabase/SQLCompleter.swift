import Foundation
import MokaCore

public enum SQLCompleter {
    public static let keywords: [String] = [
        "SELECT", "FROM", "WHERE", "GROUP BY", "ORDER BY", "HAVING", "LIMIT", "OFFSET", "JOIN", "INNER JOIN", "LEFT JOIN",
        "RIGHT JOIN", "CROSS JOIN", "ON", "USING", "AS", "AND", "OR", "NOT", "IN", "IS NULL", "IS NOT NULL", "LIKE", "BETWEEN",
        "EXISTS", "DISTINCT", "UNION", "UNION ALL", "CASE", "WHEN", "THEN", "ELSE", "END", "INSERT INTO", "VALUES", "UPDATE", "SET",
        "DELETE FROM", "CREATE TABLE", "ALTER TABLE", "DROP TABLE", "TRUNCATE TABLE", "SHOW TABLES", "SHOW DATABASES",
        "SHOW CREATE TABLE", "DESCRIBE", "EXPLAIN", "USE", "WITH", "COUNT", "SUM", "AVG", "MIN", "MAX", "COALESCE", "IFNULL",
        "NULL", "TRUE", "FALSE", "ASC", "DESC", "PRIMARY KEY", "FORMAT", "FINAL", "PREWHERE", "ARRAY JOIN", "SAMPLE",
        "NOW()", "CURDATE()", "DATE_FORMAT", "CONCAT", "SUBSTRING", "LENGTH", "UPPER", "LOWER", "TRIM", "CAST",
    ]

    /// A table a statement names, and the name it goes by there.
    struct Reference: Equatable { var database: String?; var table: String; var alias: String? }

    /// After these comes a table; a comma continues the list only after FROM.
    private static let beforeTable: Set<String> = ["from", "join", "straight_join", "into", "update", "table", "describe", "desc", "truncate"]
    /// Words that follow a table and are not its alias, or must be quoted as a name.
    private static let reserved: Set<String> = [
        "where", "join", "inner", "left", "right", "cross", "on", "group", "order", "limit", "set", "values", "using", "union", "having",
        "final", "prewhere", "format", "as", "natural", "full", "outer", "select", "from", "by", "and", "or", "not", "in", "is", "like",
        "between", "exists", "distinct", "case", "when", "then", "else", "end", "insert", "into", "update", "delete", "create", "alter",
        "drop", "table", "index", "key", "keys", "primary", "foreign", "references", "default", "null", "true", "false", "desc", "asc",
        "describe", "explain", "use", "with", "show", "force", "ignore", "partition", "window", "for", "lock", "read", "write", "column",
        "condition", "range", "rows", "rank", "groups", "function", "procedure", "trigger", "schema", "database", "databases", "add", "all",
        "analyze", "both", "call", "change", "check", "collate", "constraint", "convert", "cube", "current_date", "cursor", "div", "dual",
        "each", "empty", "except", "exit", "fetch", "grant", "grouping", "if", "interval", "leading", "leave", "loop", "match", "mod",
        "option", "optionally", "out", "over", "purge", "recursive", "release", "rename", "repeat", "replace", "require", "return", "revoke",
        "row", "row_number", "separator", "signal", "spatial", "sql", "starting", "system", "terminated", "to", "trailing", "undo", "unique",
        "unlock", "unsigned", "usage", "varying", "virtual", "while", "xor", "straight_join", "offset", "sample", "array"]

    static func isIdentChar(_ c: unichar) -> Bool {
        (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36 || c > 127
    }

    /// A name as it is written in SQL: in backticks only when it must be.
    static func quoted(_ name: String) -> String {
        let plain = name.range(of: "^[A-Za-z_][A-Za-z0-9_$]*$", options: .regularExpression) != nil
        return plain && !reserved.contains(name.lowercased()) ? name : name.sqlIdent
    }

    private struct Word { var text: String; var isName: Bool }
    /// The words and signs of a statement, without comments and strings.
    private static func words(_ sql: String) -> [Word] {
        // Half-typed SQL often has an open quote; what comes before it still counts.
        var tokens = SQLText.tokens(sql)
        if tokens == nil {
            for q in ["`", "'", "\"", "/*"] {
                if let r = sql.range(of: q, options: .backwards), let t = SQLText.tokens(String(sql[..<r.lowerBound])) { tokens = t; break }
            }
        }
        return (tokens ?? []).compactMap { t in
            switch t.kind {
            case .whitespace, .comment: return nil
            case .word: return Word(text: t.text, isName: true)
            case .quotedIdent where t.text.hasPrefix("`"): return Word(text: String(t.text.dropFirst().dropLast()).replacingOccurrences(of: "``", with: "`"), isName: true)
            case .string, .quotedIdent: return Word(text: "''", isName: false)
            default: return Word(text: t.text, isName: false)
            }
        }
    }

    /// The tables of the statement at `cursor`, with their schemas and aliases.
    static func references(text: String, cursor: Int) -> [Reference] {
        references(in: words(SQLText.statement(at: cursor, in: text) ?? text))
    }

    private static func references(in words: [Word]) -> [Reference] {
        var out: [Reference] = []
        var i = 0
        while i < words.count {
            let w = words[i].text.lowercased()
            i += 1
            guard words[i - 1].isName, beforeTable.contains(w) else { continue }
            while i < words.count, words[i].isName, !(reserved.contains(words[i].text.lowercased()) && !["table", "into"].contains(w)) {
                var ref = Reference(database: nil, table: words[i].text, alias: nil)
                i += 1
                if i + 1 < words.count, words[i].text == ".", words[i + 1].isName { ref = Reference(database: ref.table, table: words[i + 1].text, alias: nil); i += 2 }
                else if i < words.count, words[i].text == "." { ref = Reference(database: ref.table, table: "", alias: nil); i += 1 }
                if i < words.count, words[i].text.lowercased() == "as" { i += 1 }
                if i < words.count, words[i].isName, !reserved.contains(words[i].text.lowercased()) { ref.alias = words[i].text; i += 1 }
                if !ref.table.isEmpty { out.append(ref) }
                guard w == "from", i < words.count, words[i].text == "," else { break }
                i += 1
            }
        }
        return out
    }

    /// Whether the list opens by itself after the character just typed: a name follows a dot, FROM or JOIN.
    static func opensByItself(text: String, cursor: Int) -> Bool {
        let ns = text as NSString
        guard cursor > 1, cursor <= ns.length else { return false }
        let last = ns.character(at: cursor - 1), before = ns.character(at: cursor - 2)
        guard !isInsideText(text, cursor) else { return false }
        if last == 46 { return (isIdentChar(before) && !startsNumber(ns, endingAt: cursor - 1)) || before == 96 }
        guard last == 32, isIdentChar(before) else { return false }
        var s = cursor - 1
        while s > 0, isIdentChar(ns.character(at: s - 1)) { s -= 1 }
        let word = ns.substring(with: NSRange(location: s, length: cursor - 1 - s)).lowercased()
        return beforeTable.subtracting(["desc"]).contains(word) || word == "use" || word == "on"
    }
    private static func startsNumber(_ ns: NSString, endingAt end: Int) -> Bool {
        var s = end
        while s > 0, isIdentChar(ns.character(at: s - 1)) { s -= 1 }
        return s < end && ns.character(at: s) >= 48 && ns.character(at: s) <= 57
    }

    /// Whether a table or a condition to join by comes next, for which the keys between tables are needed.
    static func joins(text: String, cursor: Int) -> Bool {
        let ns = text as NSString
        var start = max(0, min(cursor, ns.length))
        while start > 0, isIdentChar(ns.character(at: start - 1)) || ns.character(at: start - 1) == 96 { start -= 1 }
        let last = words(ns.substring(with: NSRange(location: max(0, start - 40), length: min(40, start)))).last
        return last.map { $0.isName && ["on", "join"].contains($0.text.lowercased()) } ?? false
    }

    /// The name in front of the dot before the cursor (`shop.or|` gives "shop").
    static func qualifier(text: String, cursor: Int) -> String? {
        let head = (text as NSString).substring(to: min(cursor, (text as NSString).length))
        guard let r = head.range(of: #"(`[^`]+`|[\p{L}\p{N}_$]+)\.`?[\p{L}\p{N}_$]*$"#, options: .regularExpression) else { return nil }
        let part = head[r]
        return part.hasPrefix("`") ? String(part.dropFirst().prefix { $0 != "`" }) : String(part.prefix { $0 != "." })
    }

    /// True inside a string or a comment, where there is nothing to complete.
    static func isInsideText(_ text: String, _ cursor: Int) -> Bool {
        let u = Array(text.utf16.prefix(cursor))
        var i = 0
        while i < u.count {
            let c = u[i]
            if c == 39 || c == 34 {
                i += 1
                while i < u.count, u[i] != c { i += u[i] == 92 ? 2 : 1 }
                if i >= u.count { return true }
            } else if c == 35 || (c == 45 && i + 1 < u.count && u[i + 1] == 45 && (i + 2 >= u.count || u[i + 2] <= 32)) {
                while i < u.count, u[i] != 10 { i += 1 }
                if i >= u.count { return true }
            } else if c == 47, i + 1 < u.count, u[i + 1] == 42 {
                i += 2
                while i + 1 < u.count, !(u[i] == 42 && u[i + 1] == 47) { i += 1 }
                if i + 1 >= u.count { return true }
                i += 1
            }
            i += 1
        }
        return false
    }

    /// Completion items and the UTF-16 range of the typed prefix to replace.
    public static func completions(text: String, cursor: Int, schema: SchemaCache, database: String?) -> (range: NSRange, items: [CompletionItem]) {
        let ns = text as NSString
        let cur = max(0, min(cursor, ns.length))
        var start = cur
        while start > 0, isIdentChar(ns.character(at: start - 1)) { start -= 1 }
        let range = NSRange(location: start, length: cur - start)
        guard !isInsideText(text, cur) else { return (range, []) }
        let lp = ns.substring(with: range).lowercased()
        // In an open backtick the name is written as it is, and the closing one is added when the editor has not.
        let inQuotes = start > 0 && ns.character(at: start - 1) == 96
        let closed = cur < ns.length && ns.character(at: cur) == 96
        func written(_ name: String) -> String {
            inQuotes ? name.replacingOccurrences(of: "`", with: "``") + (closed ? "" : "`") : quoted(name)
        }
        let nameStart = inQuotes ? start - 1 : start

        func matches(_ s: String) -> Bool { lp.isEmpty || s.lowercased().contains(lp) }
        func rank(_ s: String) -> String { s.lowercased().hasPrefix(lp) ? "0" : "1" }
        func tableItem(_ t: TableInfo, group: String) -> CompletionItem {
            CompletionItem(label: t.name, detail: t.kind.rawValue, insertText: written(t.name), kind: .class, sortText: group + rank(t.name) + t.name)
        }
        func databaseItem(_ d: String, group: String) -> CompletionItem {
            CompletionItem(label: d, detail: "schema", insertText: written(d), kind: .module, sortText: group + rank(d) + d)
        }

        let refs = references(text: text, cursor: cur)
        func columns(_ r: Reference) -> [ColumnInfo] {
            guard let db = r.database ?? database else { return [] }
            let known = schema.tables(in: db).first { $0.name.caseInsensitiveCompare(r.table) == .orderedSame }?.name ?? r.table
            return schema.columns(of: known, in: db)
        }

        // Qualified: <qualifier>.<prefix>
        if nameStart > 0, ns.character(at: nameStart - 1) == 46 {
            func name(endingAt end: Int) -> (String, Int)? {
                guard end > 0 else { return nil }
                var s = end
                if ns.character(at: end - 1) == 96 {
                    s = end - 1
                    while s > 0, ns.character(at: s - 1) != 96 { s -= 1 }
                    guard s > 0 else { return nil }
                    return (ns.substring(with: NSRange(location: s, length: end - 1 - s)), s - 1)
                }
                while s > 0, isIdentChar(ns.character(at: s - 1)) { s -= 1 }
                return s < end ? (ns.substring(with: NSRange(location: s, length: end - s)), s) : nil
            }
            guard let (qualifier, at) = name(endingAt: nameStart - 1) else { return (range, []) }
            func same(_ a: String?, _ b: String) -> Bool { a?.caseInsensitiveCompare(b) == .orderedSame }
            var items: [CompletionItem] = []
            // schema.table.column
            if at > 0, ns.character(at: at - 1) == 46, let (db, _) = name(endingAt: at - 1) {
                let known = schema.databases.first { same($0, db) } ?? db
                return (range, columns(Reference(database: known, table: qualifier, alias: nil)).filter { matches($0.name) }.map { columnItem($0, "0", written($0.name)) })
            }
            let ref = refs.first { same($0.alias, qualifier) } ?? refs.first { same($0.table, qualifier) } ?? Reference(database: nil, table: qualifier, alias: nil)
            items += columns(ref).enumerated().filter { matches($0.element.name) }.map { i, c in columnItem(c, "0" + rank(c.name) + String(format: "%04d", i), written(c.name)) }
            if let db = schema.databases.first(where: { same($0, qualifier) }) {
                items += schema.tables(in: db).filter { matches($0.name) }.map { tableItem($0, group: "1") }
            }
            return (range, items)
        }

        let before = words(ns.substring(with: SQLText.statementRange(at: cur, in: text).map { NSRange(location: min($0.location, nameStart), length: max(0, nameStart - $0.location)) }
            ?? NSRange(location: 0, length: nameStart)))
        let last = before.last?.text.lowercased() ?? ""
        let wantsTable = before.last?.isName == true && beforeTable.contains(last) || (last == "," && listsTables(before))

        var items: [CompletionItem] = []
        var seen = Set<String>()
        func add(_ it: CompletionItem) { if seen.insert(it.label + it.kind.rawValue + it.insertText).inserted { items.append(it) } }
        if last == "use" {
            schema.databases.filter(matches).forEach { add(databaseItem($0, group: "0")) }
            return (range, items)
        }
        if last == "on" || last == "join", !inQuotes {
            let known = references(in: before).map { r in
                SQLJoins.Table(name: r.alias ?? r.table, table: r.table, database: r.database ?? database, columns: columns(r).map(\.name),
                               links: (r.database ?? database).map { schema.links(of: r.table, in: $0) } ?? [])
            }
            if last == "on", known.count > 1, let new = known.last {
                for (i, c) in SQLJoins.conditions(joining: new, to: Array(known.dropLast())).enumerated() where matches(c.text) {
                    add(CompletionItem(label: c.text, detail: c.detail, insertText: c.text, kind: .snippet, sortText: "!" + String(format: "%03d", i)))
                }
            } else if last == "join", !restStartsWithOn(ns, cur) {
                for (i, link) in SQLJoins.tables(linkedTo: known).enumerated() where matches(link.table) {
                    let name = link.database.caseInsensitiveCompare(database ?? "") == .orderedSame ? quoted(link.table) : "\(quoted(link.database)).\(quoted(link.table))"
                    let text = "\(name) ON \(link.condition.text)"
                    add(CompletionItem(label: text, detail: link.condition.detail, insertText: text, kind: .snippet, sortText: "!" + String(format: "%03d", i)))
                }
            }
        }
        if !wantsTable {
            // The same name in two tables needs its table in front.
            var count: [String: Int] = [:]
            let all = refs.map { ($0, columns($0)) }
            for (_, cs) in all { for c in cs { count[c.name.lowercased(), default: 0] += 1 } }
            for (r, cs) in all {
                let from = r.alias ?? r.table
                for c in cs where matches(c.name) {
                    let plain = count[c.name.lowercased()] == 1 || inQuotes
                    add(CompletionItem(label: plain ? c.name : "\(from).\(c.name)", detail: "\(r.table): \(c.type)",
                                       insertText: plain ? written(c.name) : "\(quoted(from)).\(quoted(c.name))", kind: .field, sortText: "0" + rank(c.name) + c.name))
                }
            }
            for r in refs { if let a = r.alias, matches(a) { add(CompletionItem(label: a, detail: "alias of \(r.table)", insertText: written(a), kind: .variable, sortText: "1" + rank(a) + a)) } }
        }
        if let db = database { schema.tables(in: db).filter { matches($0.name) }.forEach { add(tableItem($0, group: wantsTable ? "0" : "2")) } }
        schema.databases.filter(matches).forEach { add(databaseItem($0, group: wantsTable ? "1" : "3")) }
        if !wantsTable, !inQuotes {
            for k in keywords where k.lowercased().hasPrefix(lp) { add(CompletionItem(label: k, kind: .keyword, sortText: "4" + k)) }
        }
        return (range, Array(items.prefix(2000)))
    }

    /// The ON is already there: only the table is missing.
    private static func restStartsWithOn(_ ns: NSString, _ cursor: Int) -> Bool {
        ns.substring(with: NSRange(location: cursor, length: min(200, ns.length - cursor))).range(of: #"^\s+(\S+\s+)?on\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func columnItem(_ c: ColumnInfo, _ sort: String, _ insert: String) -> CompletionItem {
        CompletionItem(label: c.name, detail: c.type + (c.key == "PRI" ? " · key" : ""), insertText: insert, kind: .field, sortText: sort)
    }

    /// Whether a comma at the end of `words` continues the tables after FROM.
    private static func listsTables(_ words: [Word]) -> Bool {
        var depth = 0
        for w in words.reversed() {
            if w.text == ")" { depth += 1 } else if w.text == "(" { if depth == 0 { return false }; depth -= 1 }
            guard depth == 0, w.isName else { continue }
            let l = w.text.lowercased()
            if l == "from" { return true }
            if ["select", "where", "on", "by", "set", "values", "having", "limit", "using"].contains(l) { return false }
        }
        return false
    }
}
