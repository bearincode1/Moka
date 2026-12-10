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
    public static func segments(_ sql: String) -> [Segment] {
        let u = Array(sql.utf16)
        let n = u.count
        var result: [Segment] = []
        var segStart = 0
        var contentStart = -1
        var contentEnd = -1
        var i = 0

        func isSpace(_ c: UInt16) -> Bool { c == 32 || c == 9 || c == 10 || c == 13 || c == 12 }
        func flush(delimiterAt d: Int?) {
            let full = NSRange(location: segStart, length: (d.map { $0 + 1 } ?? n) - segStart)
            if contentStart >= 0 {
                result.append(Segment(range: NSRange(location: contentStart, length: contentEnd - contentStart), fullRange: full, hasContent: true))
            } else {
                // Trimmed empty range
                var s = segStart; var e = d ?? n
                while s < e && isSpace(u[s]) { s += 1 }
                while e > s && isSpace(u[e - 1]) { e -= 1 }
                result.append(Segment(range: NSRange(location: s, length: e - s), fullRange: full, hasContent: false))
            }
            segStart = (d ?? n - 1) + 1
            contentStart = -1; contentEnd = -1
        }
        func mark(_ from: Int, _ to: Int) { // to exclusive
            if contentStart < 0 { contentStart = from }
            contentEnd = to
        }

        while i < n {
            let c = u[i]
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
                i += 2
                while i + 1 < n && !(u[i] == ch("*") && u[i + 1] == ch("/")) { i += 1 }
                i = min(i + 2, n)
                // Comments inside a statement extend it, but don't start one.
                if contentStart >= 0 { contentEnd = i } else { _ = s }
            case ch(";"):
                flush(delimiterAt: i)
                i += 1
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
        let ns = sql as NSString
        let segs = segments(sql)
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

    /// Words (lowercased) outside strings, quoted identifiers and comments.
    public static func keywords(_ sql: String) -> [String] {
        let u = Array(sql.utf16)
        var words: [String] = []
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
            } else if (c == ch("-") && i + 1 < n && u[i + 1] == ch("-")) || c == ch("#") {
                while i < n && u[i] != 10 { i += 1 }
            } else if c == ch("/") && i + 1 < n && u[i + 1] == ch("*") {
                i += 2
                while i + 1 < n && !(u[i] == ch("*") && u[i + 1] == ch("/")) { i += 1 }
                i += 2
            } else if isWord(c) {
                let s = i
                while i < n && isWord(u[i]) { i += 1 }
                words.append(String(decoding: u[s..<i], as: UTF16.self).lowercased())
            } else { i += 1 }
        }
        return words
    }

    public static func firstKeyword(_ sql: String) -> String? { keywords(sql).first }

    public enum Kind: Equatable, Sendable { case read, write, other }

    private static let readKeywords: Set<String> = ["select", "show", "describe", "desc", "explain", "with", "use", "exists"]
    private static let mutating: Set<String> = ["insert", "update", "delete", "replace", "drop", "alter", "truncate", "create",
                                                "rename", "grant", "revoke", "optimize", "kill", "attach", "detach", "system"]

    /// Classification used by the read-only guard.
    public static func kind(of sql: String) -> Kind {
        let words = keywords(sql)
        guard let first = words.first else { return .other }
        guard readKeywords.contains(first) else { return .write }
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

    /// UPDATE/DELETE without WHERE (also ClickHouse `ALTER TABLE ... UPDATE|DELETE`).
    public static func isUnsafeWrite(_ sql: String) -> Bool {
        let w = keywords(sql)
        guard let first = w.first else { return false }
        let hasWhere = w.contains("where")
        switch first {
        case "update", "delete": return !hasWhere
        case "alter": return (w.contains("update") || w.contains("delete")) && !hasWhere && w.contains("table")
        default: return false
        }
    }

    /// Best-effort table name referenced by a statement (FROM / INTO / UPDATE).
    public static func tableName(in sql: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: #"(?i)\b(?:from|into|update)\s+((?:`[^`]+`|[\w$]+)(?:\.(?:`[^`]+`|[\w$]+))?)"#),
              let m = re.firstMatch(in: sql, range: NSRange(location: 0, length: (sql as NSString).length)) else { return nil }
        let raw = (sql as NSString).substring(with: m.range(at: 1)).replacingOccurrences(of: "`", with: "")
        return raw.split(separator: ".").last.map(String.init)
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
    /// Quoting rules match `segments`: `'…'`, `"…"`, `` `…` ``, `--` (followed by a space or the end), `#` and `/* */`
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
            } else if (c == ch("-") && i + 1 < n && u[i + 1] == ch("-") && (i + 2 >= n || isSpace(u[i + 2]))) || c == ch("#") {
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
