import Foundation

/// The values a statement leaves open: `:name`, and `?` on servers that have no `?` operator.
enum QueryParameters {
    /// Where the parameters are in the text, in order; a `?` has the name "1", "2", …
    private static func places(_ sql: String, questionMarks: Bool) -> [(name: String, range: Range<String.Index>)] {
        // A routine's body may hold labels, and nothing in it is filled in by a client.
        guard SQLText.firstKeyword(sql) != "create", sql.contains(":") || sql.contains("?"), let tokens = SQLText.tokens(sql) else { return [] }
        var code = ""   // the text with everything that is not code blanked out, character by character
        code.reserveCapacity(sql.count)
        for t in tokens {
            switch t.kind {
            case .string, .quotedIdent, .comment: code += String(repeating: "\u{1}", count: t.text.count)
            default: code += t.text
            }
        }
        guard code.count == sql.count else { return [] }
        let chars = Array(code)
        var found: [(String, Range<Int>)] = []
        func isName(_ c: Character) -> Bool { c == "_" || (c.isASCII && (c.isLetter || c.isNumber)) }
        var i = 0, marks = 0
        while i < chars.count {
            if chars[i] == "?", questionMarks {
                marks += 1
                found.append((String(marks), i..<i + 1))
            } else if chars[i] == ":", i + 1 < chars.count, chars[i + 1].isLetter || chars[i + 1] == "_", isName(chars[i + 1]),
                      // Not a cast (`a::Int`), nor a typed name (`{a:Int}`).
                      i == 0 || !(isName(chars[i - 1]) || chars[i - 1] == ":" || chars[i - 1] == "\u{1}") {
                var end = i + 1
                while end < chars.count, isName(chars[end]) { end += 1 }
                found.append((String(chars[i + 1..<end]), i..<end))
                i = end
                continue
            }
            i += 1
        }
        return found.map { name, r in (name, sql.index(sql.startIndex, offsetBy: r.lowerBound)..<sql.index(sql.startIndex, offsetBy: r.upperBound)) }
    }

    /// The parameters of some statements, each once, in the order they appear.
    static func names(in statements: [String], questionMarks: Bool) -> [String] {
        var out: [String] = []
        for s in statements { for p in places(s, questionMarks: questionMarks) where !out.contains(p.name) { out.append(p.name) } }
        return out
    }

    /// The statement with its parameters filled in.
    static func fill(_ sql: String, with values: [String: String], questionMarks: Bool) -> String {
        var out = sql
        for p in places(sql, questionMarks: questionMarks).reversed() { if let v = values[p.name] { out.replaceSubrange(p.range, with: literal(v)) } }
        return out
    }

    /// Numbers, NULL, TRUE, FALSE and text already in quotes are used as they are; anything else becomes a text value. So what
    /// is typed is always one value and never another piece of the statement.
    static func literal(_ typed: String) -> String {
        let s = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if ["null", "true", "false"].contains(s.lowercased()) || ResultExport.isHexLiteral(s) { return s }
        if NumberText.isNumber(s) { return s }
        if let first = s.first, first == "'" || first == "\"", let tokens = SQLText.tokens(s), tokens.count == 1 { return s }
        return SQLLiteral.quoted(typed)
    }
}
