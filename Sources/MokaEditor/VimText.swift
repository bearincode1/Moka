import Foundation

/// Places in a text the way Vim counts them: all are UTF-16 offsets, and lines end before their line break.
struct VimText {
    let s: NSString
    var length: Int { s.length }
    func char(_ i: Int) -> UInt16 { i >= 0 && i < s.length ? s.character(at: i) : 0 }

    // MARK: Lines

    func isBreak(_ i: Int) -> Bool { let c = char(i); return c == 10 || c == 13 && char(i + 1) == 10 }
    func lineStart(_ i: Int) -> Int { var i = min(i, length); while i > 0, char(i - 1) != 10 { i -= 1 }; return i }
    func lineEnd(_ i: Int) -> Int { var i = min(i, length); while i < length, !isBreak(i) { i += 1 }; return i }
    /// Where the next line starts, or the end of the text.
    func nextLine(_ i: Int) -> Int { let e = lineEnd(i); return e >= length ? length : e + (char(e) == 13 ? 2 : 1) }
    func firstNonBlank(_ i: Int) -> Int { var k = lineStart(i); while isBlank(char(k)) { k += 1 }; return k }
    /// On a character of its line, as the caret is in normal mode.
    func onCharacter(_ i: Int) -> Int {
        let i = min(max(0, i), length), start = lineStart(i), end = lineEnd(start)
        if i < end { return s.rangeOfComposedCharacterSequence(at: i).location }
        return end > start ? before(end) : start
    }
    func before(_ i: Int) -> Int { i <= 0 ? 0 : s.rangeOfComposedCharacterSequence(at: i - 1).location }
    func after(_ i: Int) -> Int { i >= length ? length : NSMaxRange(s.rangeOfComposedCharacterSequence(at: i)) }

    // MARK: Words

    func isBlank(_ c: UInt16) -> Bool { c == 32 || c == 9 }
    /// 0 space, 1 of a word, 2 other signs.
    func kind(_ i: Int, _ big: Bool) -> Int {
        let c = char(i)
        if i < 0 || i >= length || isBlank(c) || c == 10 || c == 13 { return 0 }
        if big || c == 95 || c >= 128 || (48...57).contains(c) || (65...90).contains(c) || (97...122).contains(c) { return 1 }
        return 2
    }
    private func isEmptyLine(_ i: Int) -> Bool { i < length && isBreak(i) && (i == 0 || char(i - 1) == 10) }

    func wordForward(_ i: Int, _ big: Bool) -> Int {
        var k = i
        let c = kind(k, big)
        if c == 0 { if k < length { k += 1 } } else { while k < length, kind(k, big) == c { k += 1 } }
        while k < length, kind(k, big) == 0, !isEmptyLine(k) { k += 1 }
        return k
    }
    func wordEnd(_ i: Int, _ big: Bool) -> Int {
        var k = i + 1
        while k < length, kind(k, big) == 0 { k += 1 }
        while k + 1 < length, kind(k + 1, big) == kind(k, big) { k += 1 }
        return min(k, max(0, length - 1))
    }
    func wordBack(_ i: Int, _ big: Bool) -> Int {
        var k = i - 1
        while k > 0, kind(k, big) == 0, !isEmptyLine(k) { k -= 1 }
        while k > 0, kind(k, big) != 0, kind(k - 1, big) == kind(k, big) { k -= 1 }
        return max(0, k)
    }
    func wordEndBack(_ i: Int, _ big: Bool) -> Int {
        var k = i
        let c = kind(k, big)
        while k > 0, c != 0, kind(k, big) == c { k -= 1 }
        while k > 0, kind(k, big) == 0, !isEmptyLine(k) { k -= 1 }
        return k
    }
    func paragraph(_ i: Int, forward: Bool) -> Int {
        var k = lineStart(i)
        func empty(_ l: Int) -> Bool { lineEnd(l) == l }
        if forward {
            while k < length, empty(k) { k = nextLine(k) }
            while k < length, !empty(k) { k = nextLine(k) }
            return k >= length ? length : k
        }
        while k > 0, empty(k) { k = lineStart(k - 1) }
        while k > 0, !empty(k) { k = lineStart(k - 1) }
        return k
    }

    // MARK: Pairs

    private static let open: [UInt16: UInt16] = [40: 41, 91: 93, 123: 125], close: [UInt16: UInt16] = [41: 40, 93: 91, 125: 123]

    func matching(_ i: Int) -> Int? {
        let end = lineEnd(i)
        var k = i
        while k < end, Self.open[char(k)] == nil, Self.close[char(k)] == nil { k += 1 }
        guard k < end else { return nil }
        let c = char(k)
        if let other = Self.open[c] { return balance(k, 1, c, other) }
        return balance(k, -1, c, Self.close[c]!)
    }
    private func balance(_ i: Int, _ step: Int, _ same: UInt16, _ other: UInt16) -> Int? {
        var depth = 0, k = i
        while k >= 0, k < length {
            let c = char(k)
            if c == same { depth += 1 } else if c == other { depth -= 1; if depth == 0 { return k } }
            k += step
        }
        return nil
    }

    // MARK: Text objects

    /// What `iw`, `a(` … are around a place. `linewise` for paragraphs.
    func object(_ name: Character, around i: Int, all: Bool) -> (range: NSRange, linewise: Bool)? {
        func r(_ a: Int, _ b: Int) -> (NSRange, Bool)? { b >= a ? (NSRange(location: a, length: b - a), false) : nil }
        switch name {
        case "w", "W":
            let big = name == "W", start = lineStart(i), end = lineEnd(i), c = kind(i, big)
            var a = i, b = i
            while a > start, kind(a - 1, big) == c { a -= 1 }
            while b < end, kind(b, big) == c { b += 1 }
            guard all else { return r(a, b) }
            if c == 0 { let next = kind(b, big); while b < end, kind(b, big) == next { b += 1 }; return r(a, b) }
            let word = b
            while b < end, isBlank(char(b)) { b += 1 }
            if b == word { while a > start, isBlank(char(a - 1)) { a -= 1 } }
            return r(a, b)
        case "\"", "'", "`":
            let q = name.utf16.first!, end = lineEnd(i)
            var marks: [Int] = [], k = lineStart(i)
            while k < end { if char(k) == 92 { k += 2; continue }; if char(k) == q { marks.append(k) }; k += 1 }
            for p in stride(from: 0, to: marks.count - 1, by: 2) where marks[p + 1] >= i {
                var b = marks[p + 1] + 1
                if all { while b < end, isBlank(char(b)) { b += 1 } }
                return all ? r(marks[p], b) : r(marks[p] + 1, marks[p + 1])
            }
            return nil
        case "(", ")", "b", "[", "]", "{", "}", "B", "<", ">":
            let (o, c): (UInt16, UInt16) = "()b".contains(name) ? (40, 41) : "[]".contains(name) ? (91, 93) : "<>".contains(name) ? (60, 62) : (123, 125)
            var a = i
            if char(i) != o {
                var depth = 0
                a = char(i) == c ? i - 1 : i
                while a >= 0 { if char(a) == c { depth += 1 } else if char(a) == o { if depth == 0 { break }; depth -= 1 }; a -= 1 }
            }
            guard a >= 0, let b = balance(a, 1, o, c) else { return nil }
            if all { return r(a, b + 1) }
            // The lines between two braces, when they stand on lines of their own.
            if lineEnd(a + 1) == a + 1, a + 1 < b, firstNonBlank(b) == b, nextLine(a + 1) <= lineStart(b) { return r(nextLine(a + 1), lineStart(b)) }
            return r(a + 1, b)
        case "t": return tag(around: i, all: all).map { ($0, false) }
        case "p":
            func empty(_ l: Int) -> Bool { firstNonBlank(l) == lineEnd(l) }
            let blank = empty(lineStart(i))
            var a = lineStart(i), b = nextLine(i)
            while a > 0, empty(lineStart(a - 1)) == blank { a = lineStart(a - 1) }
            while b < length, empty(b) == blank { b = nextLine(b) }
            if all { let from = b; while b < length, empty(b) != blank { b = nextLine(b) }
                if b == from, !blank { while a > 0, empty(lineStart(a - 1)) { a = lineStart(a - 1) } } }
            return (NSRange(location: a, length: b - a), true)
        default: return nil
        }
    }

    private func tag(around i: Int, all: Bool) -> NSRange? {
        guard let re = try? NSRegularExpression(pattern: #"<(/?)([A-Za-z][\w:.-]*)(?:"[^"]*"|'[^']*'|[^'">])*?(/?)>"#) else { return nil }
        var open: [(name: String, range: NSRange)] = []
        for m in re.matches(in: s as String, range: NSRange(location: 0, length: length)) where m.range(at: 3).length == 0 {
            let name = s.substring(with: m.range(at: 2))
            if m.range(at: 1).length == 0 { open.append((name, m.range)); continue }
            guard let k = open.lastIndex(where: { $0.name == name }) else { continue }
            let start = open[k].range
            open.removeSubrange(k...)
            if start.location <= i, NSMaxRange(m.range) > i {
                return all ? NSUnionRange(start, m.range) : NSRange(location: NSMaxRange(start), length: m.range.location - NSMaxRange(start))
            }
        }
        return nil
    }

    // MARK: Patterns

    /// A Vim pattern ("magic", or `\v`) as one of NSRegularExpression.
    static func regex(_ pattern: String, ignoreCase: Bool = false) -> NSRegularExpression? {
        var out = "", very = false, ignore = ignoreCase, inSet = false
        var it = Array(pattern)[...]
        while let c = it.popFirst() {
            if inSet { out.append(c); if c == "]" { inSet = false } else if c == "\\", let n = it.popFirst() { out.append(n) }; continue }
            if c == "\\" {
                guard let n = it.popFirst() else { return nil }
                switch n {
                case "v": very = true
                case "c": ignore = true
                case "C": ignore = false
                case "<", ">": out += very ? "\\\(n)" : "\\b"
                case "(", ")", "|", "+", "?", "{", "}": out += very ? "\\\(n)" : String(n)
                case "=": out += "?"
                default: out += "\\\(n)"
                }
            } else if very, c == "<" || c == ">" { out += "\\b" }
            else if !very, "(){}|+?".contains(c) { out += "\\\(c)" }
            else { out.append(c); if c == "[" { inSet = true } }
        }
        return try? NSRegularExpression(pattern: out, options: ignore ? [.anchorsMatchLines, .caseInsensitive] : .anchorsMatchLines)
    }

    /// What `:s` writes for a match: `&` and `\0` are all of it, `\1` a group, `\r` a new line.
    static func replacement(_ template: String, for m: NSTextCheckingResult, in s: NSString) -> String {
        func group(_ n: Int) -> String { n < m.numberOfRanges && m.range(at: n).location != NSNotFound ? s.substring(with: m.range(at: n)) : "" }
        var out = "", it = Array(template)[...]
        while let c = it.popFirst() {
            if c == "&" { out += group(0); continue }
            guard c == "\\", let n = it.popFirst() else { out.append(c); continue }
            if let d = n.wholeNumberValue { out += group(d) } else { out += n == "r" || n == "n" ? "\n" : n == "t" ? "\t" : String(n) }
        }
        return out
    }
}
