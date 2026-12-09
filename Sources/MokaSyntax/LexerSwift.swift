import Foundation
import MokaCore

// Swift lexer.
//  - `.swiftCode`: code. `st.sub` = open-paren depth inside the current interpolation.
//  - `.swiftString`: `st.sub` low nibble = raw `#` count (max 15), bit 4 = multi-line.
//  - `.swiftComment`: `st.sub` = nesting depth of `/* */`.
// Strings and comments are entered with `st.push()` (the code state to return to); an interpolation
// `\( … )` pushes the string state and starts a fresh code context, popped by its closing `)`.

private let swDeclWords: [[UInt16]] = ["class", "struct", "enum", "protocol", "extension", "typealias", "associatedtype"].map { Array($0.utf16) }

extension Lexer {
    func lexSwiftCode() {
        var prevDot = false
        var last: UInt8 = 0   // 1 func, 2 type declaration keyword
        while i < n {
            let c = p[i]
            if isSpace(c) { i += 1; continue }
            let pd = prevDot, lw = last
            prevDot = false; last = 0
            switch c {
            case 47: // /
                let d = at(i + 1)
                if d == 47 { emit(i, n, .comment); i = n; return }
                if d == 42 {
                    let s = i
                    st.push(); st.mode = .swiftComment; st.sub = 1
                    scanSwiftComment(s, from: i + 2)
                    return
                }
                i += 1
            case 34, 35: // " or #
                var q = i
                while at(q) == 35 { q += 1 }
                if at(q) == 34 {
                    let hashes = min(q - i, 15)
                    let ml = at(q + 1) == 34 && at(q + 2) == 34
                    let s = i
                    st.push(); st.mode = .swiftString; st.sub = UInt8(hashes) | (ml ? 16 : 0)
                    i = ml ? q + 3 : q + 1
                    scanSwiftString(s)
                    return
                }
                if c == 35 && isIdStart(at(i + 1)) {   // #if, #available, #selector …
                    let e = scanIdent(i + 1)
                    emit(i, e, .keyword); i = e
                } else { i += 1 }
            case 64: // @attribute
                if isIdStart(at(i + 1)) { let e = scanIdent(i + 1); emit(i, e, .annotation); i = e } else { i += 1 }
            case 96: // `escaped identifier`
                var j = i + 1
                while j < n && p[j] != 96 { j += 1 }
                i = j < n ? j + 1 : n
            case 36: i += 1   // $0, $wrapped
            case 40: st.sub = st.sub &+ 1; i += 1
            case 41:
                if st.sub == 0 && st.stack != 0 {   // end of string interpolation
                    emit(i, i + 1, .escape); i += 1
                    st.pop(default: .swiftCode)
                    return
                }
                if st.sub > 0 { st.sub -= 1 }
                i += 1
            case 46: // .
                i += 1
                if isIdStart(at(i)) { prevDot = true }
            default:
                if isDigit(c) {
                    let j = scanNumber(i); emit(i, j, .number); i = j
                } else if isIdStart(c) {
                    let s = i
                    let e = scanIdent(i)
                    i = e
                    swiftWord(s, e, afterDot: pd, last: lw, &last)
                } else { i += 1 }
            }
        }
    }

    private func swiftWord(_ s: Int, _ e: Int, afterDot: Bool, last lw: UInt8, _ last: inout UInt8) {
        let callNext = at(skipSpaces(e)) == 40
        if afterDot {
            if callNext { emit(s, e, .function) } else if isUpperStart(s) { emit(s, e, .type) }
            return
        }
        if let k = tables.kw.lookup(p, s, e) {
            emit(s, e, k)
            if k == .keyword {
                if e - s == 4 && has(s, u16("func")) { last = 1 }
                else if swDeclWords.contains(where: { $0.count == e - s && has(s, $0) }) { last = 2 }
            }
            return
        }
        if let k = tables.kw2.lookup(p, s, e) {
            // Contextual words that are also ordinary identifiers: only a keyword when used as a modifier.
            let nx = at(skipSpaces(e))
            if nx == 46 || nx == 40 || nx == 58 || nx == 61 || nx == 44 || nx == 41 || nx == 0 || nx == 63 { return }
            emit(s, e, k)
            return
        }
        if lw == 1 { emit(s, e, .function) }
        else if lw == 2 || isUpperStart(s) { emit(s, e, .type) }
        else if callNext { emit(s, e, .function) }
    }

    /// Continues a string (the opening delimiter is already consumed when `s` < `i`).
    func scanSwiftString(_ start: Int) {
        var s = start
        let hashes = Int(st.sub & 15), ml = st.sub & 16 != 0
        var j = i
        while j < n {
            let c = p[j]
            if c == 92 {
                var k = j + 1, h = 0
                while h < hashes && at(k) == 35 { k += 1; h += 1 }
                if h == hashes {
                    if at(k) == 40 {   // interpolation
                        emit(s, j, .string); emit(j, k + 1, .escape)
                        i = k + 1
                        st.push(); st.mode = .swiftCode; st.sub = 0
                        return
                    }
                    var e = min(n, k + 1)
                    if at(k) == 117 && at(k + 1) == 123 {   // \u{…}
                        e = k + 2
                        while e < n && p[e] != 125 { e += 1 }
                        e = min(n, e + 1)
                    }
                    emit(s, j, .string); emit(j, e, .escape)
                    s = e; j = e
                    continue
                }
                j += 1
                continue
            }
            if c == 34 {
                var k = j + 1
                if ml {
                    if at(j + 1) == 34 && at(j + 2) == 34 { k = j + 3 } else { j += 1; continue }
                }
                var h = 0
                while h < hashes && at(k) == 35 { k += 1; h += 1 }
                if h == hashes {
                    emit(s, k, .string); i = k
                    st.pop(default: .swiftCode)
                    return
                }
            }
            j += 1
        }
        emit(s, n, .string)
        i = n
        if !ml { st.pop(default: .swiftCode) }   // unterminated single-line string ends with the line
    }

    func lexSwiftString() { scanSwiftString(i) }

    /// Nested block comment. `from` is where scanning resumes; `st.sub` carries the depth.
    func scanSwiftComment(_ start: Int, from: Int) {
        var depth = Int(st.sub)
        var j = from
        while j < n {
            if p[j] == 47 && at(j + 1) == 42 { depth += 1; j += 2; continue }
            if p[j] == 42 && at(j + 1) == 47 {
                depth -= 1; j += 2
                if depth == 0 {
                    emit(start, j, .comment); i = j
                    st.pop(default: .swiftCode)
                    return
                }
                continue
            }
            j += 1
        }
        emit(start, n, .comment)
        i = n
        st.sub = UInt8(min(depth, 255))
    }

    func lexSwiftComment() { scanSwiftComment(i, from: i) }
}
