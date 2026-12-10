import Foundation

/// Built-in SQL formatter for MySQL and ClickHouse scripts.
///
/// Keywords are uppercased; identifiers, strings, comments and quoted names are untouched. Each main clause
/// starts its own line, lists are one item per line, subqueries are indented one more level and short
/// parenthesised groups stay on one line. The result only depends on the token stream (plus whether a line
/// comment sat on the same line as the token before it), so formatting is idempotent.
public enum SQLFormatter {
    /// Formats every statement of `sql`. Returns nil when tokenizing fails (unclosed string, quoted name or
    /// block comment) or when the parentheses are unbalanced.
    public static func format(_ sql: String) -> String? {
        guard let tokens = SQLText.tokens(sql) else { return nil }
        var statements: [[SQLFormatterItem]] = []
        var ended: [Bool] = []
        var current: [SQLFormatterItem] = []
        var ws = false, nl = false
        for t in tokens {
            switch t.kind {
            case .whitespace:
                ws = true
                if t.text.unicodeScalars.contains(where: { $0 == "\n" || $0 == "\r" }) { nl = true }
            case .semicolon:
                statements.append(current); ended.append(true)
                current = []; ws = false; nl = false
            default:
                current.append(SQLFormatterItem(tok: t, ws: ws, nl: nl))
                ws = false; nl = false
            }
        }
        if !current.isEmpty { statements.append(current); ended.append(false) }

        var parts: [String] = []
        for (k, items) in statements.enumerated() where !items.isEmpty {
            guard let f = StatementFormatter(items) else { return nil }
            var text = f.run()
            if ended[k] {
                // A `;` after a trailing line comment would end up inside the comment.
                text += (items.last?.isLineComment == true ? "\n;" : ";")
            }
            parts.append(text)
        }
        return parts.joined(separator: "\n\n")
    }
}

struct SQLFormatterItem {
    let tok: SQLToken
    let ws: Bool   // whitespace before it in the source
    let nl: Bool   // a line break before it in the source
    var kind: SQLToken.Kind { tok.kind }
    var text: String { tok.text }
    var lower: String { tok.text.lowercased() }
    var isLineComment: Bool { kind == .comment && !tok.text.hasPrefix("/*") }
    func isOp(_ s: String) -> Bool { kind == .op && tok.text == s }
}

private enum Clause { case none, select, from, join, on, whereC, groupBy, orderBy, having, set, values, with, insert, update, limit, settings, format }

private let keywordSet: Set<String> = [
    "select", "from", "where", "group", "by", "having", "order", "limit", "offset", "union", "all", "distinct", "as", "on",
    "and", "or", "not", "in", "is", "null", "like", "ilike", "between", "case", "when", "then", "else", "end", "asc", "desc",
    "join", "exists", "any", "interval", "true", "false", "insert", "into", "values", "update", "set", "delete", "with",
    "prewhere", "final", "settings", "format", "using", "except", "intersect", "over", "partition", "regexp", "rlike",
    "xor", "div", "mod", "recursive",
]
/// Keywords that are really function names when directly followed by `(`.
private let functionLike: Set<String> = ["any", "all", "format", "interval", "mod", "div"]
private let joinModifiers: Set<String> = ["inner", "left", "right", "full", "outer", "cross", "natural", "any", "all", "semi", "anti", "asof", "global", "array"]
private let clauseWords: Set<String> = ["from", "where", "prewhere", "group", "order", "having", "limit", "union", "except", "intersect",
                                        "join", "settings", "format", "final", "as", "and", "or", "on", "using", "into", "offset"]
private let spacedOps: Set<String> = ["=", "<", ">", "<=", ">=", "<>", "!=", "==", "+", "-", "*", "/", "%", "||", "&&", "<=>", "->", "->>", ":=", "|", "&", "^", "<<", ">>"]

private final class StatementFormatter {
    let items: [SQLFormatterItem]
    var matching: [Int: Int] = [:]
    var raw: Set<Int> = []
    var verbatim: Set<Int> = []   // SETTINGS / FORMAT bodies keep their source spacing
    var startsWithUpdate = false
    var p = 0
    var last: Int?

    var lines: [String] = []
    var cur = ""
    var curIndent = 0
    var pending: Int?

    init?(_ items: [SQLFormatterItem]) {
        self.items = items
        var stack: [Int] = []
        for (i, it) in items.enumerated() {
            if it.kind == .lparen { stack.append(i) }
            else if it.kind == .rparen {
                guard let o = stack.popLast() else { return nil }
                matching[o] = i
            }
        }
        if !stack.isEmpty { return nil }
        if let f = items.first(where: { $0.kind != .comment }), f.kind == .word, f.lower == "update" { startsWithUpdate = true }
    }

    func run() -> String {
        sequence(base: 0, expr: false)
        flushLine()
        return lines.joined(separator: "\n")
    }

    // MARK: Writer

    var hasContent: Bool { cur.count > curIndent }

    func flushLine() {
        if hasContent {
            var s = cur
            while s.last == " " || s.last == "\t" { s.removeLast() }
            lines.append(s)
        }
        cur = ""
    }

    func breakTo(_ indent: Int) { pending = indent }

    func put(_ s: String, space: Bool) {
        if let ind = pending {
            flushLine()
            cur = String(repeating: " ", count: ind)
            curIndent = ind
            pending = nil
        } else if hasContent && space {
            cur += " "
        }
        cur += s
    }

    func putComment(_ idx: Int) {
        let it = items[idx]
        if it.isLineComment {
            if !it.nl && last != nil && hasContent {
                cur += " " + it.text
                if pending == nil { pending = curIndent }
            } else {
                let ind = pending ?? curIndent
                pending = ind
                put(it.text, space: false)
                pending = ind
            }
        } else if it.nl && last != nil && hasContent {
            breakTo(pending ?? curIndent)
            put(it.text, space: false)
        } else {
            put(it.text, space: needsSpace(last, idx))
        }
        // `last` deliberately keeps the previous code token so spacing ignores comments.
    }

    // MARK: Tokens

    func isKeyword(_ i: Int) -> Bool {
        let it = items[i]
        guard it.kind == .word else { return false }
        let lw = it.lower
        guard keywordSet.contains(lw), !raw.contains(i) else { return false }
        if i > 0, items[i - 1].isOp(".") { return false }
        if !inKeywordPosition(i, lw) { return false }
        if i + 1 < items.count {
            let nx = items[i + 1]
            if nx.isOp("="), !["end", "null", "true", "false"].contains(lw) { return false }
            if nx.kind == .lparen, functionLike.contains(lw) {
                if lw == "any" || lw == "all" {
                    if i > 0, items[i - 1].kind == .op { return true }
                    return false
                }
                return false
            }
        }
        return true
    }

    /// True when item `i` ends an operand (identifier, literal, `)`): what a trailing clause keyword follows.
    func endsOperand(_ i: Int) -> Bool {
        let it = items[i]
        switch it.kind {
        case .quotedIdent, .string, .number, .rparen: return true
        case .word: return !isKeyword(i) || ["final", "null", "true", "false", "end"].contains(it.lower)
        default: return false
        }
    }

    func isFirstToken(_ i: Int) -> Bool { items[..<i].allSatisfy { $0.kind == .comment } }

    /// Words that are often column names are only keywords where a clause keyword can stand; otherwise they
    /// keep the case they were written in.
    func inKeywordPosition(_ i: Int, _ lw: String) -> Bool {
        let prev: SQLFormatterItem? = i > 0 ? items[i - 1] : nil
        let next: SQLFormatterItem? = i + 1 < items.count ? items[i + 1] : nil
        switch lw {
        case "partition": return next?.kind == .word && next?.lower == "by"
        case "over": return next?.kind == .lparen
        case "offset": return next?.kind == .number
        case "recursive": return prev?.kind == .word && prev?.lower == "with"
        case "mod", "div":
            guard i > 0, endsOperand(i - 1), let n = next else { return false }
            return [.word, .number, .string, .quotedIdent].contains(n.kind)
        case "values":
            guard let n = next, n.kind == .lparen, let pv = prev else { return false }
            return pv.kind == .rparen || pv.kind == .quotedIdent || (pv.kind == .word && !isKeyword(i - 1))
        case "delete", "update": return isFirstToken(i)
        case "set":
            guard startsWithUpdate, i > 0, endsOperand(i - 1), let n = next else { return false }
            return n.kind == .word || n.kind == .quotedIdent
        case "final":
            guard i > 0, endsOperand(i - 1) else { return false }
            guard let n = next else { return true }
            switch n.kind {
            case .comment, .semicolon, .rparen: return true
            case .word: return clauseWords.contains(n.lower) && n.lower != "as" && n.lower != "and" && n.lower != "or" && n.lower != "on"
            default: return false
            }
        case "settings", "format":
            guard i > 0, endsOperand(i - 1), let n = next else { return false }
            return n.kind == .word && !clauseWords.contains(n.lower)
        default: return true
        }
    }

    func text(_ i: Int) -> String {
        isKeyword(i) ? items[i].text.uppercased() : items[i].text
    }

    func isUnary(_ i: Int) -> Bool {
        let it = items[i]
        guard it.kind == .op, ["-", "+", "~"].contains(it.text) else { return false }
        guard i > 0 else { return true }
        let a = items[i - 1]
        switch a.kind {
        case .comma, .lparen: return true
        case .op: return a.text != "]"
        case .word: return isKeyword(i - 1) && !["end", "null", "true", "false"].contains(a.lower)
        default: return false
        }
    }

    func needsSpace(_ prev: Int?, _ cur: Int) -> Bool {
        guard let a = prev else { return false }
        let A = items[a], B = items[cur]
        if verbatim.contains(cur) { return B.ws }
        switch B.kind {
        case .comma, .rparen, .semicolon: return false
        default: break
        }
        if A.kind == .lparen { return false }
        if B.kind == .op {
            switch B.text {
            case "::", "]": return false
            case ".":
                switch A.kind {
                case .word, .quotedIdent, .rparen: return false
                case .op: return A.text != "]" ? true : false
                default: return true
                }
            default: break
            }
        }
        if A.kind == .op, B.kind == .op, A.text.hasSuffix("-"), B.text.hasPrefix("-") { return true }
        if A.kind == .word, B.kind == .string, !B.ws, !isKeyword(a) { return false }
        if A.kind == .op {
            if [".", "::", "["].contains(A.text) { return false }
            if isUnary(a) { return false }
        }
        if B.kind == .lparen {
            switch A.kind {
            case .word: return isKeyword(a) ? true : B.ws
            case .quotedIdent, .rparen: return B.ws
            default: return true
            }
        }
        if B.kind == .op, !spacedOps.contains(B.text) { return B.ws }
        if A.kind == .op, !spacedOps.contains(A.text) { return B.ws }
        return true
    }

    func adjacentWord(_ k: Int) -> String? {
        let i = p + k
        guard i < items.count, items[i].kind == .word else { return nil }
        return items[i].lower
    }

    // MARK: Groups

    func flatString(_ lp: Int, _ rp: Int) -> String {
        var s = "("
        var i = lp + 1
        while i <= rp {
            s += (needsSpace(i - 1, i) ? " " : "") + text(i)
            i += 1
        }
        return s
    }

    func group() {
        let lp = p
        let rp = matching[lp]!
        let sp = needsSpace(last, lp)
        var firstInner: Int?
        var j = lp + 1
        while j < rp { if items[j].kind != .comment { firstInner = j; break }; j += 1 }
        let isSub = firstInner.map { items[$0].kind == .word && ["select", "with"].contains(items[$0].lower) } ?? false
        if !isSub {
            var ok = true
            for i in lp..<rp where items[i].isLineComment || (items[i].kind == .word && items[i].lower == "select") { ok = false; break }
            if ok {
                let s = flatString(lp, rp)
                if s.count <= 60 {
                    put(s, space: sp)
                    last = rp
                    p = rp + 1
                    return
                }
            }
        }
        put("(", space: sp)
        last = lp
        let l = curIndent
        p = lp + 1
        breakTo(l + 4)
        sequence(base: l + 4, expr: !isSub)
        breakTo(l)
        put(")", space: false)
        last = rp
        p = rp + 1
    }

    /// Items of a SETTINGS / FORMAT body (up to the closing paren of this level) keep their source spacing.
    func markVerbatim(from start: Int, stopAtFormat: Bool) {
        var q = start, depth = 0
        while q < items.count {
            let it = items[q]
            if it.kind == .lparen { depth += 1 }
            if it.kind == .rparen { if depth == 0 { break }; depth -= 1 }
            if stopAtFormat, depth == 0, it.kind == .word, it.lower == "format", isKeyword(q) { break }
            verbatim.insert(q)
            q += 1
        }
    }

    // MARK: Sequence

    func sequence(base: Int, expr: Bool) {
        var clause = Clause.none
        var first = true
        var startedUpdate = false
        var cases: [Int] = []
        var between = 0
        var multiValues = false

        func advance(_ n: Int) { last = p + n - 1; p += n }
        func start(_ s: String, _ c: Clause, consume n: Int, list: Bool) {
            breakTo(base)
            put(s, space: false)
            advance(n)
            clause = c
            if list { breakTo(base + 4) }
        }
        func plain() {
            put(text(p), space: needsSpace(last, p))
            last = p
            p += 1
        }

        while p < items.count {
            let it = items[p]
            switch it.kind {
            case .rparen:
                return
            case .lparen:
                group()
                first = false
            case .comment:
                putComment(p)
                p += 1
            case .comma:
                put(",", space: false)
                last = p
                p += 1
                first = false
                if expr { breakTo(base) }
                else {
                    switch clause {
                    case .select, .groupBy, .orderBy, .set: breakTo(base + 4)
                    case .with: breakTo(base)
                    case .values: if multiValues { breakTo(base + 4) }
                    default: break
                    }
                }
            case .word:
                let lw = it.lower
                let dotted = p > 0 && items[p - 1].isOp(".")
                if !expr && !dotted && (lw == "join" || joinModifiers.contains(lw)) {
                    var q = p
                    while q < items.count, items[q].kind == .word, joinModifiers.contains(items[q].lower) { q += 1 }
                    if q < items.count, items[q].kind == .word, items[q].lower == "join" {
                        start(items[p...q].map { $0.text.uppercased() }.joined(separator: " "), .join, consume: q - p + 1, list: false)
                        first = false
                        continue
                    }
                }
                let kw = isKeyword(p)
                if kw && !expr {
                    var handled = true
                    switch lw {
                    case "select":
                        breakTo(base); put("SELECT", space: false); advance(1); clause = .select
                        if let w = adjacentWord(0), w == "distinct" || w == "all" {
                            put(w.uppercased(), space: true); advance(1)
                        }
                        breakTo(base + 4)
                    case "from": start("FROM", .from, consume: 1, list: false)
                    case "where", "prewhere": start(lw.uppercased(), .whereC, consume: 1, list: false)
                    case "having": start("HAVING", .having, consume: 1, list: false)
                    case "group" where adjacentWord(1) == "by": start("GROUP BY", .groupBy, consume: 2, list: true)
                    case "order" where adjacentWord(1) == "by": start("ORDER BY", .orderBy, consume: 2, list: true)
                    case "limit": start("LIMIT", .limit, consume: 1, list: false)
                    case "union", "except", "intersect":
                        if lw != "union", p > 0, items[p - 1].isOp("*") || items[p - 1].isOp(".") { handled = false; break }
                        breakTo(base); put(lw.uppercased(), space: false); advance(1)
                        if let w = adjacentWord(0), w == "all" || w == "distinct" { put(w.uppercased(), space: true); advance(1) }
                        clause = .none
                        breakTo(base)
                    case "insert":
                        if adjacentWord(1) == "into" { start("INSERT INTO", .insert, consume: 2, list: false) }
                        else { start("INSERT", .insert, consume: 1, list: false) }
                    case "values":
                        var depth = 0, q = p + 1
                        multiValues = false
                        scan: while q < items.count {
                            let k = items[q]
                            switch k.kind {
                            case .lparen: depth += 1
                            case .rparen: depth -= 1; if depth < 0 { break scan }
                            case .comma where depth == 0: multiValues = true; break scan
                            case .word where depth == 0 && ["on", "settings", "format"].contains(k.lower): break scan
                            default: break
                            }
                            q += 1
                        }
                        start("VALUES", .values, consume: 1, list: false)
                        if multiValues { breakTo(base + 4) }
                    case "update" where first:
                        startedUpdate = true
                        start("UPDATE", .update, consume: 1, list: false)
                    case "set" where startedUpdate && clause == .update: start("SET", .set, consume: 1, list: true)
                    case "delete" where first:
                        if adjacentWord(1) == "from" { start("DELETE FROM", .from, consume: 2, list: false) }
                        else { start("DELETE", .none, consume: 1, list: false) }
                    case "with" where first: start("WITH", .with, consume: 1, list: false)
                    case "final" where (clause == .from || clause == .join) && last.map({ [.word, .quotedIdent, .rparen].contains(items[$0].kind) }) == true:
                        start("FINAL", .none, consume: 1, list: false)
                    case "settings" where p + 1 < items.count && items[p + 1].kind == .word && !clauseWords.contains(items[p + 1].lower):
                        start("SETTINGS", .settings, consume: 1, list: false)
                        markVerbatim(from: p, stopAtFormat: true)
                    case "format" where p + 1 < items.count && items[p + 1].kind == .word && !clauseWords.contains(items[p + 1].lower):
                        start("FORMAT", .format, consume: 1, list: false)
                        raw.insert(p)
                        markVerbatim(from: p, stopAtFormat: false)
                    case "on" where clause == .join:
                        clause = .on
                        handled = false
                    default: handled = false
                    }
                    if handled { first = false; continue }
                }
                if kw {
                    switch lw {
                    case "case":
                        plain()
                        cases.append(curIndent)
                        first = false
                        continue
                    case "when", "else":
                        if let c = cases.last { breakTo(c + 4) }
                    case "end":
                        if let c = cases.popLast() { breakTo(c) }
                    case "between": between += 1
                    case "and" where between > 0: between -= 1
                    case "and", "or":
                        if cases.isEmpty, [.whereC, .having, .on].contains(clause) { breakTo(base + 4) }
                    default: break
                    }
                }
                plain()
                first = false
            default:
                plain()
                first = false
            }
        }
    }
}
