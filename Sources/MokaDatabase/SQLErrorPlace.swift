import Foundation

/// Where in a statement the server says an error is, from the words of its message.
enum SQLErrorPlace {
    /// The UTF-16 range in `statement`, or nil when the message names no place in it.
    static func range(of message: String, in statement: String) -> NSRange? {
        syntaxMySQL(message, statement) ?? positionClickHouse(message, statement) ?? named(message, statement)
    }

    /// MySQL: "… syntax to use near 'FRM users' at line 2". The text runs to the end of the statement, or to 80 characters.
    private static func syntaxMySQL(_ message: String, _ statement: String) -> NSRange? {
        guard let m = match(#"near '(.*)' at line (\d+)"#, in: message, options: [.dotMatchesLineSeparators]), let line = Int(m[2]) else { return nil }
        let ns = statement as NSString
        var start = 0
        for _ in 1..<max(line, 1) {
            let r = ns.range(of: "\n", range: NSRange(location: start, length: ns.length - start))
            guard r.location != NSNotFound else { break }
            start = r.upperBound
        }
        let near = m[1]
        guard !near.isEmpty else { return lastWord(of: ns) }
        // The rest of the statement is what the server could not read: found from its end, a word that repeats does not mislead.
        let rest = NSRange(location: start, length: ns.length - start)
        var r = ns.range(of: near, options: ns.hasSuffix(near) ? .backwards : [], range: rest)
        if r.location == NSNotFound {
            // The server may have been sent more than was typed (a LIMIT, the value of a parameter): the first word is enough.
            let word = near.prefix { !$0.isWhitespace && !",;()".contains($0) }
            r = word.isEmpty ? r : ns.range(of: String(word), range: rest)
        }
        guard r.location != NSNotFound else { return nil }
        return firstWord(of: ns, from: r.location)
    }

    /// ClickHouse: "Syntax error: failed at position 10 ('FRM') (line 1, col 10)". The position counts bytes from 1.
    private static func positionClickHouse(_ message: String, _ statement: String) -> NSRange? {
        guard let m = match(#"failed at position (\d+)(?: \((end of query)\))?"#, in: message), let position = Int(m[1]) else { return nil }
        let ns = statement as NSString
        let bytes = Array(statement.utf8)
        guard position >= 1, position <= bytes.count, m[2].isEmpty else { return lastWord(of: ns) }
        let before = String(decoding: bytes[..<(position - 1)], as: UTF8.self)
        return firstWord(of: ns, from: min((before as NSString).length, ns.length))
    }

    /// "Unknown column 'u.nme' in 'field list'", "Table 'shop.usres' doesn't exist", "Unknown expression identifier `nme`".
    private static func named(_ message: String, _ statement: String) -> NSRange? {
        let patterns = [
            #"(?:Unknown column|Column|Unknown table|Table|Unknown database|Not unique table/alias:|FUNCTION|PROCEDURE)\s+['`]([^'`]+)['`]"#,
            #"(?:FUNCTION|PROCEDURE)\s+([\w.$]+) does not exist"#,
            #"identifier\s+['`]([^'`]+)['`]"#,
            #"Missing columns:\s+'([^']+)'"#,
            #"(?:Table|Database)\s+([\w.$`]+) does(?: not|n't) exist"#,
            #"[Ff]unction(?: with name)?\s+['`]([^'`]+)['`]"#,
        ]
        for p in patterns {
            guard let name = match(p, in: message)?[1].replacingOccurrences(of: "`", with: ""), !name.isEmpty else { continue }
            let parts = name.components(separatedBy: ".")
            // As the statement writes it: the whole name, or its last part (the server adds the schema).
            let clause = match(#"in '?(where|on|order|having|group) (?:clause|statement)"#, in: message)?[1]
            for from in 0..<parts.count { if let r = find(Array(parts[from...]), in: statement, after: clause) { return r } }
        }
        return nil
    }

    /// The first place where the parts of a name follow each other, not counting strings and comments: in the clause the
    /// message speaks of, and by itself rather than after a table's name, when there is such a place.
    private static func find(_ parts: [String], in statement: String, after clause: String?) -> NSRange? {
        guard let tokens = SQLText.tokens(statement) else { return nil }
        var words: [(text: String, range: NSRange)] = []
        var at = 0
        for t in tokens {
            let length = (t.text as NSString).length
            defer { at += length }
            switch t.kind {
            case .whitespace, .comment, .string: continue
            default: words.append((t.text.hasPrefix("`") ? t.text.replacingOccurrences(of: "`", with: "") : t.text, NSRange(location: at, length: length)))
            }
        }
        let wanted = Array(parts.map { [$0] }.joined(separator: ["."]))
        guard !wanted.isEmpty, words.count >= wanted.count else { return nil }
        let places = (0...(words.count - wanted.count)).filter { i in
            zip(words[i...], wanted).allSatisfy { $0.text.caseInsensitiveCompare($1) == .orderedSame }
        }
        let start = clause.flatMap { c in words.firstIndex { $0.text.caseInsensitiveCompare(c) == .orderedSame } } ?? 0
        let alone = places.filter { $0 == 0 || words[$0 - 1].text != "." }
        guard let i = alone.first(where: { $0 >= start }) ?? places.first(where: { $0 >= start }) ?? alone.first ?? places.first else { return nil }
        return NSUnionRange(words[i].range, words[i + wanted.count - 1].range)
    }

    private static func firstWord(of ns: NSString, from: Int) -> NSRange? {
        var s = from
        while s < ns.length, ns.character(at: s) <= 32 { s += 1 }
        guard s < ns.length else { return lastWord(of: ns) }
        var e = s
        while e < ns.length, SQLCompleter.isIdentChar(ns.character(at: e)) { e += 1 }
        return NSRange(location: s, length: max(1, e - s))
    }

    /// For "the statement ended too soon".
    private static func lastWord(of ns: NSString) -> NSRange? {
        var e = ns.length
        while e > 0, ns.character(at: e - 1) <= 32 { e -= 1 }
        guard e > 0 else { return nil }
        var s = e
        while s > 0, SQLCompleter.isIdentChar(ns.character(at: s - 1)) { s -= 1 }
        return NSRange(location: min(s, e - 1), length: max(1, e - s))
    }

    private static func match(_ pattern: String, in s: String, options: NSRegularExpression.Options = []) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: options),
              let m = re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) else { return nil }
        return (0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? "" : (s as NSString).substring(with: m.range(at: $0)) }
    }
}
