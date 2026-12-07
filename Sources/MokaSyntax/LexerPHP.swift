import Foundation
import MokaCore

private let kEndPhp = u16("@endphp")
private let kHeredoc = u16("<<<")

extension Lexer {
    /// PHP code. Flavour (st.sub & 15): 0 `?>`, 1 `}}`, 2 `!!}`, 3 `@endphp`.
    func lexPHP() {
        let flavor = st.sub & 15
        var last: UInt8 = 0   // 1 arrow, 2 function kw, 3 class-ish kw
        while i < n {
            let c = p[i]
            if isSpace(c) { i += 1; continue }
            switch c {
            case 63: // ?
                if flavor == 0 && at(i + 1) == 62 {
                    emit(i, i + 2, .tag); i += 2; st.pop(default: .html); return
                }
                if at(i + 1) == 45 && at(i + 2) == 62 { i += 3; last = 1; continue }
                i += 1
            case 125: // }
                if flavor == 1 && at(i + 1) == 125 {
                    emit(i, i + 2, .tag); i += 2; st.pop(default: .html); return
                }
                i += 1
            case 33: // !
                if flavor == 2 && at(i + 1) == 125 && at(i + 2) == 125 {
                    emit(i, i + 3, .tag); i += 3; st.pop(default: .html); return
                }
                i += 1
            case 64: // @
                if flavor == 3 && has(i, kEndPhp) {
                    emit(i, i + 7, .keyword); i += 7; st.pop(default: .html); return
                }
                i += 1
            case 35: // #
                if at(i + 1) == 91 { emit(i, i + 2, .annotation); i += 2; continue }
                phpLineComment()
            case 47: // /
                if at(i + 1) == 47 { phpLineComment() }
                else if at(i + 1) == 42 { startBlock(); return }
                else { i += 1 }
            case 36: // $
                var j = i + 1
                while j < n && p[j] == 36 { j += 1 }
                if j < n && isIdStart(p[j]) {
                    let e = scanIdent(j)
                    if e - j == 4 && p[j] == 116 && p[j + 1] == 104 && p[j + 2] == 105 && p[j + 3] == 115 { emit(i, e, .keyword) }
                    else { emit(i, e, .variable) }
                    i = e
                } else { i += 1 }
                last = 0
            case 39:
                st.push(); st.mode = .phpSQ; st.sub = 0
                let s = i; i += 1
                scanPhpSQ(s); return
            case 34:
                st.push(); st.mode = .phpDQ; st.sub = 0
                let s = i; i += 1
                scanPhpDQ(s); return
            case 96:
                let r = scanQuoted(i, 96); emit(i, r.end, .string); i = r.end
            case 60:
                if has(i, kHeredoc) && startHeredoc() { return }
                i += 1
            default:
                if isDigit(c) || (c == 46 && isDigit(at(i + 1))) {
                    let j = scanNumber(i); emit(i, j, .number); i = j; last = 0
                } else if isIdStart(c) || c == 92 {
                    last = phpWord(last)
                } else {
                    i += 1
                }
            }
        }
    }

    func phpLineComment() {
        let s = i
        let flavor = st.sub & 15
        var j = i
        while j < n {
            if flavor == 0 && p[j] == 63 && at(j + 1) == 62 { break }
            if flavor == 1 && p[j] == 125 && at(j + 1) == 125 { break }
            j += 1
        }
        emit(s, j, .comment); i = j
    }

    func startBlock() {
        let doc = at(i + 2) == 42 && at(i + 3) != 47
        let s = i
        st.push(); st.mode = doc ? .docComment : .blockComment; st.sub = 0
        i = s
        lexBlock(doc: doc, skip: 2)
    }

    /// Block comment body; pops to the code mode when `*/` is found.
    func lexBlock(doc: Bool, skip: Int = 0) {
        var s = i
        i += skip
        while i < n {
            let c = p[i]
            if c == 42 && at(i + 1) == 47 {
                i += 2; emit(s, i, .comment)
                st.pop(default: .html); return
            }
            if doc && c == 64 && isIdStart(at(i + 1)) {
                emit(s, i, .comment)
                let j = scanIdent(i + 1)
                emit(i, j, .annotation)
                i = j; s = j; continue
            }
            i += 1
        }
        emit(s, n, .comment)
    }

    /// Returns new `last` marker.
    func phpWord(_ last: UInt8) -> UInt8 {
        let s = i
        var j = i
        var qualified = false
        while j < n {
            let x = p[j]
            if isIdChar(x) { j += 1 }
            else if x == 92 && (isIdStart(at(j + 1)) || j == s) { qualified = true; j += 1 }
            else { break }
        }
        if j == s { i += 1; return 0 }
        i = j
        let nx = skipSpaces(j)
        let nc = at(nx)
        if qualified {
            if nc == 40 { emit(s, j, .function) } else { emit(s, j, .type) }
            return 0
        }
        if last == 1 {
            if nc == 40 { emit(s, j, .function) }
            return 0
        }
        if let k = tables.kw.lookup(p, s, j) {
            emit(s, j, k)
            if k == .keyword {
                let len = j - s
                if len == 8 && hasFold(s, u16("function")) { return 2 }
                if hasFold(s, u16("class")) || hasFold(s, u16("new")) || hasFold(s, u16("extends")) || hasFold(s, u16("implements")) || hasFold(s, u16("instanceof")) || hasFold(s, u16("interface")) || hasFold(s, u16("trait")) || hasFold(s, u16("enum")) || hasFold(s, u16("use")) || hasFold(s, u16("namespace")) { return 3 }
            }
            return 0
        }
        if last == 2 { emit(s, j, .function); return 0 }
        if last == 3 { emit(s, j, .type); return 3 }
        if nc == 40 { emit(s, j, .function) }
        else if nc == 58 && at(nx + 1) == 58 { emit(s, j, .type) }
        else if isUpperWord(s, j) { emit(s, j, .constant) }
        else if isUpperStart(s) { emit(s, j, .type) }
        return 0
    }

    func scanPhpSQ(_ s0: Int) {
        var j = i
        while j < n {
            let c = p[j]
            if c == 92 { j += 2; continue }
            if c == 39 { j += 1; i = min(j, n); emit(s0, i, .string); st.pop(default: .html); return }
            j += 1
        }
        emit(s0, n, .string); i = n
    }

    func scanPhpDQ(_ s0: Int) {
        var s = s0
        while i < n {
            let c = p[i]
            if c == 34 { i += 1; emit(s, i, .string); st.pop(default: .html); return }
            if c == 92 {
                emit(s, i, .string)
                let e = min(n, i + 2)
                emit(i, e, .escape)
                i = e; s = e; continue
            }
            if c == 36 && isIdStart(at(i + 1)) {
                emit(s, i, .string)
                let e = scanIdent(i + 1)
                emit(i, e, .variable)
                i = e; s = e; continue
            }
            i += 1
        }
        emit(s, n, .string)
    }

    /// At `<<<`. Returns true if a heredoc/nowdoc was started.
    func startHeredoc() -> Bool {
        var j = i + 3
        j = skipSpaces(j)
        var q: UInt16 = 0
        if at(j) == 39 || at(j) == 34 { q = at(j); j += 1 }
        let ls = j
        let le = scanIdent(j)
        if le == ls || !isIdStart(p[ls]) { return false }
        j = le
        if q != 0 { if at(j) != q { return false }; j += 1 }
        let label = Array(UnsafeBufferPointer(start: p + ls, count: le - ls))
        emit(i, n, .string)
        st.push()
        st.mode = q == 39 ? .nowdoc : .heredoc
        st.sub = 0
        st.label = label
        i = n
        return true
    }

    func lexHeredoc() {
        // closing label?
        let ws = skipSpaces(0)
        let L = st.label.count
        if n - ws >= L {
            var m = 0
            while m < L && p[ws + m] == st.label[m] { m += 1 }
            if m == L && !isIdChar(at(ws + L)) {
                emit(0, ws + L, .string)
                i = ws + L
                st.label = []
                st.pop(default: .html)
                return
            }
        }
        if st.mode == .nowdoc { emit(0, n, .string); i = n; return }
        var s = 0
        i = 0
        while i < n {
            let c = p[i]
            if c == 92 {
                emit(s, i, .string)
                let e = min(n, i + 2)
                emit(i, e, .escape); i = e; s = e; continue
            }
            if c == 36 && isIdStart(at(i + 1)) {
                emit(s, i, .string)
                let e = scanIdent(i + 1)
                emit(i, e, .variable); i = e; s = e; continue
            }
            i += 1
        }
        emit(s, n, .string)
    }
}
