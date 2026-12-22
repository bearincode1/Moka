import Foundation

@inline(__always) private func ch(_ c: Unicode.Scalar) -> UInt16 { UInt16(c.value) }

/// Statement splitting, statement-under-cursor detection and statement classification.
public enum SQLText {
    /// One statement segment: UTF-16 range in the source (without the trailing `;`, trimmed),
    /// and the full segment range including the `;` delimiter.
    public struct Segment: Equatable, Sendable {
        public var range: NSRange       // trimmed statement
        public var fullRange: NSRange   // from previous delimiter end through delimiter (inclusive)
        public var hasContent: Bool     // false for empty / comment-only segments
    }

    /// Scan `sql` into segments. Respects '...', "...", `...`, comments (-- , #, /* */) and backslash escapes.
    ///
    /// The body of a procedure, function, trigger or event is one statement: the `;` between its BEGIN and END do not end it.
    /// `DELIMITER //` lines, which only clients know, change what ends a statement and are left out.
    public static func segments(_ sql: String) -> [Segment] {
        let u = Array(sql.utf16)
        let n = u.count
        var result: [Segment] = []
        var segStart = 0
        var contentStart = -1
        var contentEnd = -1
        var i = 0

        var delimiter: [UInt16] = [ch(";")]
        // How deep in the BEGIN … END (or CASE … END) of a routine the scan is.
        var firstWord: String?, isRoutine = false, depth = 0, lastWord = ""

        func isSpace(_ c: UInt16) -> Bool { c == 32 || c == 9 || c == 10 || c == 13 || c == 12 }
        func isWord(_ c: UInt16) -> Bool { (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36 || c > 127 }
        func note(_ word: String) {
            defer { lastWord = word }
            if firstWord == nil { firstWord = word }
            guard firstWord == "create" || firstWord == "alter" else { return }
            if depth == 0, ["procedure", "function", "trigger", "event"].contains(word) { isRoutine = true }
            guard isRoutine else { return }
            // IF, LOOP, WHILE and REPEAT also end with END, but always say of what: they are not counted either way.
            if lastWord == "end" {
                if !["if", "loop", "while", "repeat"].contains(word) { depth = max(0, depth - 1) }
                if word == "case" || word == "end" { return }
            }
            if word == "begin" || (word == "case" && depth > 0) { depth += 1 }
        }
        /// An END right before the delimiter closes a block too.
        func closeBlock() { if isRoutine, lastWord == "end" { depth = max(0, depth - 1); lastWord = "" } }
        func startsLine(_ at: Int) -> Bool {
            var j = at
            while j > 0, u[j - 1] != 10, u[j - 1] != 13 { if !isSpace(u[j - 1]) { return false }; j -= 1 }
            return true
        }
        /// The delimiter a `DELIMITER xx` line at `at` sets, and where the line ends.
        func directive(at: Int) -> (delimiter: [UInt16], end: Int)? {
            let word = Array("delimiter".utf16)
            guard contentStart < 0, at + word.count < n, isSpace(u[at + word.count]), u[at + word.count] != 10,
                  zip(u[at..<(at + word.count)], word).allSatisfy({ $0 | 32 == $1 }), startsLine(at) else { return nil }
            var end = at + word.count
            while end < n, u[end] != 10 { end += 1 }
            let rest = u[(at + word.count)..<end].drop(while: isSpace).prefix { !isSpace($0) }
            return rest.isEmpty ? nil : (Array(rest), end)
        }
        func flush(delimiterAt d: Int?, length: Int = 1) {
            defer { firstWord = nil; isRoutine = false; depth = 0; lastWord = "" }
            let full = NSRange(location: segStart, length: (d.map { min(n, $0 + length) } ?? n) - segStart)
            if contentStart >= 0 {
                result.append(Segment(range: NSRange(location: contentStart, length: contentEnd - contentStart), fullRange: full, hasContent: true))
            } else {
                // Trimmed empty range
                var s = segStart; var e = d ?? n
                while s < e && isSpace(u[s]) { s += 1 }
                while e > s && isSpace(u[e - 1]) { e -= 1 }
                result.append(Segment(range: NSRange(location: s, length: e - s), fullRange: full, hasContent: false))
            }
            segStart = d.map { min(n, $0 + length) } ?? n
            contentStart = -1; contentEnd = -1
        }
        func mark(_ from: Int, _ to: Int) { // to exclusive
            if contentStart < 0 { contentStart = from }
            contentEnd = to
        }

        while i < n {
            let c = u[i]
            if c | 32 == ch("d"), let line = directive(at: i) {
                flush(delimiterAt: i, length: line.end - i)
                delimiter = line.delimiter
                i = line.end
                continue
            }
            if c == delimiter[0], i + delimiter.count <= n, Array(u[i..<(i + delimiter.count)]) == delimiter {
                closeBlock()
                if depth == 0 || delimiter != [ch(";")] {
                    flush(delimiterAt: i, length: delimiter.count)
                    i += delimiter.count
                    continue
                }
            }
            switch c {
            case ch("'"), ch("\""), ch("`"):
                let q = c; let s = i; i += 1
                while i < n {
                    if u[i] == ch("\\") && q != ch("`") { i += 2; continue }
                    if u[i] == q {
                        if i + 1 < n && u[i + 1] == q { i += 2; continue }
                        break
                    }
                    i += 1
                }
                i = min(i + 1, n)
                mark(s, i)
            case ch("-") where i + 1 < n && u[i + 1] == ch("-") && (i + 2 >= n || isSpace(u[i + 2])):
                while i < n && u[i] != 10 { i += 1 }
            case ch("#"):
                while i < n && u[i] != 10 { i += 1 }
            case ch("/") where i + 1 < n && u[i + 1] == ch("*"):
                let s = i
                // `/*!40014 SET … */` is code for MySQL, so it can be a statement of its own (dumps are full of them).
                let executable = isExecutableComment(u, at: i)
                i += 2
                while i + 1 < n && !(u[i] == ch("*") && u[i + 1] == ch("/")) { i += 1 }
                i = min(i + 2, n)
                // Other comments inside a statement extend it, but don't start one.
                if executable { mark(s, i) } else if contentStart >= 0 { contentEnd = i }
            case _ where isWord(c):
                let s = i
                // A delimiter such as `$$` may follow a word without a space.
                while i < n, isWord(u[i]), i == s || u[i] != delimiter[0] || !u[i...].starts(with: delimiter) { i += 1 }
                mark(s, i)
                note(String(decoding: u[s..<i], as: UTF16.self).lowercased())
            default:
                if !isSpace(c) { mark(i, i + 1) }
                i += 1
            }
        }
        // Trailing segment (no delimiter).
        if segStart < n || result.isEmpty { flush(delimiterAt: nil) }
        return result
    }

    /// Split a script into non-empty statements (trimmed, without delimiter).
    public static func split(_ sql: String) -> [String] {
        let ns = sql as NSString
        return segments(sql).filter(\.hasContent).map { ns.substring(with: $0.range) }
    }

    /// The statement under the cursor (UTF-16 offset). After a `;` at end of line the previous statement wins.
    public static func statement(at offset: Int, in sql: String) -> String? {
        statementRange(at: offset, in: sql).map { (sql as NSString).substring(with: $0) }
    }

    /// The trimmed UTF-16 range of the statement under the cursor (see `statement(at:in:)`).
    public static func statementRange(at offset: Int, in sql: String) -> NSRange? {
        statementRange(at: offset, in: sql, segments: segments(sql))
    }

    /// The same, for a script whose segments are known.
    static func statementRange(at offset: Int, in sql: String, segments segs: [Segment]) -> NSRange? {
        let ns = sql as NSString
        guard !segs.isEmpty else { return nil }
        let off = max(0, min(offset, ns.length))
        var idx = segs.count - 1
        for (k, s) in segs.enumerated() {
            let end = s.fullRange.location + s.fullRange.length
            if off < end || k == segs.count - 1 { idx = k; break }
            if off == end {
                // Cursor immediately after `;`: previous statement if the rest of the line is blank.
                var j = off; var blank = true
                while j < ns.length {
                    let ch = ns.character(at: j)
                    if ch == 10 { break }
                    if ch != 32 && ch != 9 && ch != 13 { blank = false; break }
                    j += 1
                }
                idx = blank ? k : k + 1
                break
            }
        }
        // Cursor on a blank line before the next statement: stay with the previous one.
        if idx > 0, segs[idx].hasContent, off < segs[idx].range.location,
           let prev = segs[..<idx].last(where: \.hasContent) {
            let line = ns.lineRange(for: NSRange(location: off, length: 0))
            if ns.substring(with: line).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return prev.range }
        }
        if segs[idx].hasContent { return segs[idx].range }
        // Empty segment: nearest previous with content, else next.
        if let p = segs[..<idx].last(where: \.hasContent) { return p.range }
        if let nx = segs[idx...].first(where: \.hasContent) { return nx.range }
        return nil
    }

    /// True when the `/*` at `i` opens a comment the server runs: `/*! … */`, `/*!50000 … */` or MariaDB's `/*M! … */`.
    private static func isExecutableComment(_ u: [UInt16], at i: Int) -> Bool {
        guard i + 2 < u.count else { return false }
        return u[i + 2] == ch("!") || (u[i + 2] == ch("M") && i + 3 < u.count && u[i + 3] == ch("!"))
    }

    /// Words (lowercased) outside strings, quoted identifiers and comments. The text of an executable comment counts as code.
    public static func keywords(_ sql: String) -> [String] { words(sql, topLevelOnly: false) }

    /// Like `keywords`; with `topLevelOnly`, words inside parentheses (subqueries, function arguments) are left out.
    static func words(_ sql: String, topLevelOnly: Bool) -> [String] {
        let u = Array(sql.utf16)
        var words: [String] = []
        var depth = 0
        var i = 0; let n = u.count
        func isWord(_ c: UInt16) -> Bool {
            (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c > 127
        }
        while i < n {
            let c = u[i]
            if c == ch("'") || c == ch("\"") || c == ch("`") {
                let q = c; i += 1
                while i < n {
                    if u[i] == ch("\\") && q != ch("`") { i += 2; continue }
                    if u[i] == q { if i + 1 < n && u[i + 1] == q { i += 2; continue }; break }
                    i += 1
                }
                i += 1
            } else if c == ch("#") || (c == ch("-") && i + 1 < n && u[i + 1] == ch("-") && (i + 2 >= n || u[i + 2] <= 32)) {
                // `--` only opens a comment before a space: `5--1` is arithmetic, and what follows still runs.
                while i < n && u[i] != 10 { i += 1 }
            } else if c == ch("/") && i + 1 < n && u[i + 1] == ch("*") {
                if isExecutableComment(u, at: i) {
                    i += u[i + 2] == ch("!") ? 3 : 4
                    while i < n && u[i] >= 48 && u[i] <= 57 { i += 1 }   // the version number
                    continue
                }
                i += 2
                while i + 1 < n && !(u[i] == ch("*") && u[i + 1] == ch("/")) { i += 1 }
                i += 2
            } else if isWord(c) {
                let s = i
                while i < n && isWord(u[i]) { i += 1 }
                if depth == 0 || !topLevelOnly { words.append(String(decoding: u[s..<i], as: UTF16.self).lowercased()) }
            } else {
                if c == ch("(") { depth += 1 } else if c == ch(")") { depth = max(0, depth - 1) }
                i += 1
            }
        }
        return words
    }

    public static func firstKeyword(_ sql: String) -> String? { keywords(sql).first }

    public enum Kind: Equatable, Sendable { case read, write, other }

    private static let readKeywords: Set<String> = ["select", "show", "describe", "desc", "explain", "with", "use", "exists"]
    private static let mutating: Set<String> = ["insert", "update", "delete", "replace", "drop", "alter", "truncate", "create",
                                                "rename", "grant", "revoke", "optimize", "kill", "attach", "detach", "system"]
    private static let explainKeywords: Set<String> = ["explain", "describe", "desc"]

    /// Classification used by the read-only guard.
    public static func kind(of sql: String) -> Kind {
        let words = keywords(sql)
        guard let first = words.first else { return .other }
        guard readKeywords.contains(first) else { return .write }
        // EXPLAIN only plans, but EXPLAIN ANALYZE runs the statement to time it.
        if explainKeywords.contains(first), words.dropFirst().first == "analyze",
           words.contains(where: { ["insert", "update", "delete", "replace"].contains($0) }) {
            return .write
        }
        // WITH may precede UPDATE/DELETE/INSERT; be conservative.
        if first == "with", words.contains(where: { mutating.contains($0) && $0 != "replace" && $0 != "create" }) {
            return .write
        }
        if let idx = words.firstIndex(of: "into"), idx + 1 < words.count, ["outfile", "dumpfile"].contains(words[idx + 1]) {
            return .write
        }
        return .read
    }

    public static func isReadOnly(_ sql: String) -> Bool { kind(of: sql) != .write }

    /// Why a statement should be confirmed before it runs, in a few words; nil when it needs no question.
    /// UPDATE/DELETE without a WHERE of their own (one inside a subquery does not count; also ClickHouse
    /// `ALTER TABLE … UPDATE|DELETE`), and the statements that throw data or objects away.
    public static func risk(of sql: String) -> String? {
        var w = words(sql, topLevelOnly: true)
        let analyzes = explainKeywords.contains(w.first ?? "")
        if analyzes, w.dropFirst().first != "analyze" { return nil }
        // The verb that counts comes after EXPLAIN ANALYZE, or after WITH and its (parenthesised) table expressions.
        if analyzes || w.first == "with" {
            guard let i = w.firstIndex(where: { ["select", "insert", "replace", "update", "delete"].contains($0) }) else { return nil }
            w.removeFirst(i)
        }
        guard let verb = w.first else { return nil }
        let hasWhere = w.contains("where")
        switch verb {
        case "update": return hasWhere ? nil : "No WHERE: changes every row"
        case "delete": return hasWhere ? nil : "No WHERE: deletes every row"
        case "truncate": return "Empties the table"
        case "drop": return w.dropFirst().first == "temporary" ? nil : "Drops the \(w.dropFirst().first ?? "object") for good"
        case "alter":
            // A ClickHouse mutation; `ON UPDATE` / `ON DELETE` belong to a column or a foreign key.
            let mutates = w.indices.contains { ["update", "delete"].contains(w[$0]) && $0 > 0 && w[$0 - 1] != "on" }
            if mutates, !hasWhere, w.contains("table") { return "No WHERE: changes every row" }
            if w.contains("truncate") { return "Empties a partition" }
            let keepsData: Set<String> = ["index", "key", "constraint", "foreign", "primary", "check", "default", "projection"]
            for (i, word) in w.enumerated() where word == "drop" && i + 1 < w.count && !keepsData.contains(w[i + 1]) {
                return "Drops a \(w[i + 1] == "partition" ? "partition" : "column") and its data"
            }
            return nil
        default: return nil
        }
    }

    /// Whether a statement creates, changes or removes tables, routines or schemas.
    static func changesSchema(_ sql: String) -> Bool { ["create", "alter", "drop", "rename"].contains(firstKeyword(sql) ?? "") }

    /// Whether a statement can answer with rows (a CALL may).
    static func mayReturnRows(_ sql: String) -> Bool {
        ["select", "with", "show", "describe", "desc", "explain", "call", "table", "values", "check", "analyze", "exists"].contains(firstKeyword(sql) ?? "")
    }

    /// Whether a statement should be confirmed before it runs (see `risk(of:)`).
    public static func isUnsafeWrite(_ sql: String) -> Bool { risk(of: sql) != nil }

    /// Best-effort table name a statement reads or writes (after its own FROM / INTO / UPDATE, not one inside parentheses).
    public static func tableName(in sql: String) -> String? {
        guard let all = tokens(sql) else { return nil }
        var depth = 0
        var code: [SQLToken] = []
        for t in all {
            switch t.kind {
            case .lparen: depth += 1
            case .rparen: depth -= 1
            case .whitespace, .comment: break
            default: if depth == 0 { code.append(t) }
            }
        }
        func name(_ t: SQLToken) -> String? {
            switch t.kind {
            case .word: return t.text
            case .quotedIdent: return String(t.text.dropFirst().dropLast()).replacingOccurrences(of: "``", with: "`")
            default: return nil
            }
        }
        guard let i = code.firstIndex(where: { $0.kind == .word && ["from", "into", "update"].contains($0.text.lowercased()) }),
              i + 1 < code.count, let first = name(code[i + 1]) else { return nil }
        if i + 3 < code.count, code[i + 2].text == ".", let second = name(code[i + 3]) { return second }
        return first
    }
}

/// One lexical token of a SQL script (see `SQLText.tokens`).
public struct SQLToken: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case word, quotedIdent, string, number, comment, op, comma, lparen, rparen, semicolon, whitespace
    }
    public var kind: Kind
    public var text: String
    public init(kind: Kind, text: String) { self.kind = kind; self.text = text }
}

extension SQLText {
    /// Lossless token stream (concatenating every token's text gives back `sql`).
    /// Quoting rules match `segments`: `'…'`, `"…"`, `` `…` ``, `--` (always, even without a following space: ClickHouse), `#` and `/* */`
    /// comments, backslash escapes outside backticks and doubled quotes. Returns nil for an unclosed string,
    /// quoted name or block comment.
    public static func tokens(_ sql: String) -> [SQLToken]? {
        let u = Array(sql.utf16)
        let n = u.count
        var out: [SQLToken] = []
        var i = 0

        func isSpace(_ c: UInt16) -> Bool { c == 32 || c == 9 || c == 10 || c == 13 || c == 12 || c == 11 || c == 0xA0 }
        func isDigit(_ c: UInt16) -> Bool { c >= 48 && c <= 57 }
        func isLetter(_ c: UInt16) -> Bool { (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36 || c > 127 }
        func str(_ a: Int, _ b: Int) -> String { String(decoding: u[a..<b], as: UTF16.self) }
        func add(_ k: SQLToken.Kind, _ s: Int) { out.append(SQLToken(kind: k, text: str(s, i))) }

        let ops3: Set<String> = ["<=>", "->>"]
        let ops2: Set<String> = ["<=", ">=", "<>", "!=", "==", "||", "&&", "::", "->", ":=", "<<", ">>"]

        while i < n {
            let c = u[i]
            let s = i
            if isSpace(c) {
                while i < n && isSpace(u[i]) { i += 1 }
                add(.whitespace, s)
            } else if c == ch("'") || c == ch("\"") || c == ch("`") {
                i += 1
                var closed = false
                while i < n {
                    if u[i] == ch("\\") && c != ch("`") { i += 2; continue }
                    if u[i] == c {
                        if i + 1 < n && u[i + 1] == c { i += 2; continue }
                        i += 1; closed = true; break
                    }
                    i += 1
                }
                if !closed { return nil }
                add(c == ch("'") ? .string : .quotedIdent, s)
            } else if (c == ch("-") && i + 1 < n && u[i + 1] == ch("-")) || c == ch("#") {
                while i < n && u[i] != 10 && u[i] != 13 { i += 1 }
                add(.comment, s)
            } else if c == ch("/") && i + 1 < n && u[i + 1] == ch("*") {
                i += 2
                var closed = false
                while i + 1 < n {
                    if u[i] == ch("*") && u[i + 1] == ch("/") { i += 2; closed = true; break }
                    i += 1
                }
                if !closed { return nil }
                add(.comment, s)
            } else if c == ch("(") { i += 1; add(.lparen, s)
            } else if c == ch(")") { i += 1; add(.rparen, s)
            } else if c == ch(",") { i += 1; add(.comma, s)
            } else if c == ch(";") { i += 1; add(.semicolon, s)
            } else if isDigit(c) {
                while i < n {
                    let d = u[i]
                    if isDigit(d) || isLetter(d) { i += 1; continue }
                    if d == ch(".") && i + 1 < n && isDigit(u[i + 1]) { i += 1; continue }
                    if (d == ch("+") || d == ch("-")) && i + 1 < n && isDigit(u[i + 1]) && i > s + 1
                        && (u[i - 1] == ch("e") || u[i - 1] == ch("E")) && (isDigit(u[i - 2]) || u[i - 2] == ch(".")) { i += 1; continue }
                    break
                }
                add(.number, s)
            } else if isLetter(c) || c == ch("@") {
                while i < n && u[i] == ch("@") { i += 1 }
                while i < n && (isLetter(u[i]) || isDigit(u[i])) { i += 1 }
                if i == s + 1 && c == ch("@") { add(.op, s) } else { add(.word, s) }
            } else {
                i += 1
                if i + 1 < n, ops3.contains(str(s, i + 2)) { i += 2 }
                else if i < n, ops2.contains(str(s, i + 1)) { i += 1 }
                add(.op, s)
            }
        }
        return out
    }
}
