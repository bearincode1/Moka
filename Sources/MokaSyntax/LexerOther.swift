import Foundation
import MokaCore

extension Lexer {
    // MARK: Python

    func lexPython() {
        var last: UInt8 = 0   // 1 def, 2 class, 3 '.'
        var firstNonSpace = true
        while i < n {
            let c = p[i]
            if isSpace(c) { i += 1; continue }
            let wasFirst = firstNonSpace
            firstNonSpace = false
            switch c {
            case 35: emit(i, n, .comment); i = n
            case 34, 39:
                startPyString(i, i); if st.mode == .pyTriple { return }
            case 64:
                if wasFirst && isIdStart(at(i + 1)) {
                    var j = scanIdent(i + 1)
                    while at(j) == 46 && isIdStart(at(j + 1)) { j = scanIdent(j + 1) }
                    emit(i, j, .annotation); i = j
                } else { i += 1 }
            default:
                if isDigit(c) || (c == 46 && isDigit(at(i + 1))) {
                    let j = scanNumber(i); emit(i, j, .number); i = j; last = 0
                } else if isIdStart(c) {
                    let s = i
                    let e = scanIdent(i)
                    // string prefix?
                    if e - s <= 2 && (at(e) == 34 || at(e) == 39) && isPyPrefix(s, e) {
                        i = e
                        startPyString(s, e); if st.mode == .pyTriple { return }
                        continue
                    }
                    i = e
                    if last == 3 { last = 0; if at(skipSpaces(e)) == 40 { emit(s, e, .function) }; continue }
                    if let k = tables.kw.lookup(p, s, e) {
                        emit(s, e, k)
                        if k == .keyword {
                            if e - s == 3 && has(s, u16("def")) { last = 1 }
                            else if e - s == 5 && has(s, u16("class")) { last = 2 }
                            else { last = 0 }
                        } else { last = 0 }
                    } else {
                        if last == 1 { emit(s, e, .function) }
                        else if last == 2 { emit(s, e, .type) }
                        else if at(skipSpaces(e)) == 40 { emit(s, e, .function) }
                        else if isUpperWord(s, e) { emit(s, e, .constant) }
                        else if isUpperStart(s) { emit(s, e, .type) }
                        last = 0
                    }
                } else {
                    i += 1
                    last = c == 46 ? 3 : 0
                }
            }
        }
    }

    func isPyPrefix(_ s: Int, _ e: Int) -> Bool {
        var k = s
        while k < e {
            switch p[k] | 32 { case 114, 98, 117, 102: break; default: return false }
            k += 1
        }
        return true
    }

    /// `ts` token start, `q` index of the opening quote... i points at start of quote after prefix.
    func startPyString(_ ts: Int, _ qi: Int) {
        var qpos = qi
        if p[qpos] != 34 && p[qpos] != 39 { qpos = i }
        let q = p[qpos]
        if at(qpos + 1) == q && at(qpos + 2) == q {
            st.push(); st.mode = .pyTriple; st.sub = q == 34 ? 0 : 1
            i = qpos + 3
            scanPyTriple(ts)
        } else {
            let r = scanQuoted(qpos, q)
            emit(ts, r.end, .string); i = r.end
        }
    }

    func lexPyTriple(_ s: Int) { scanPyTriple(s) }

    func scanPyTriple(_ s: Int) {
        let q: UInt16 = (st.sub & 15) == 0 ? 34 : 39
        while i < n {
            let c = p[i]
            if c == 92 { i += 2; continue }
            if c == q && at(i + 1) == q && at(i + 2) == q {
                i += 3; emit(s, i, .string); st.pop(default: .py); return
            }
            i += 1
        }
        i = n
        emit(s, n, .string)
    }

    // MARK: YAML

    func lexYAML() {
        var ind = 0
        while ind < n && p[ind] == 32 { ind += 1 }
        i = ind
        if ind >= n { return }
        if p[ind] == 35 { emit(ind, n, .comment); i = n; return }
        if ind == 0 && (has(0, u16("---")) || has(0, u16("..."))) { emit(0, 3, .keyword); i = 3 }
        // list markers
        var lineIndent = ind
        while at(i) == 45 && (at(i + 1) == 32 || i + 1 >= n) {
            i += 1; i = skipSpaces(i); lineIndent = i
        }
        var expectValue = false
        while i < n {
            let c = p[i]
            if isSpace(c) { i += 1; continue }
            if c == 35 && (i == 0 || isSpace(p[i - 1])) { emit(i, n, .comment); i = n; return }
            if c == 34 || c == 39 {
                let r = scanQuoted(i, c)
                let nx = skipSpaces(r.end)
                emit(i, r.end, (at(nx) == 58 && !expectValue) ? .attribute : .string)
                i = r.end; continue
            }
            if (c == 124 || c == 62) && expectValue {
                var j = i + 1
                while j < n && (p[j] == 45 || p[j] == 43 || isDigit(p[j])) { j += 1 }
                if skipSpaces(j) >= n || p[skipSpaces(j)] == 35 {
                    emit(i, j, .operator)
                    st.mode = .yamlBlock; st.sub = UInt8(min(lineIndent, 255))
                    i = n; return
                }
            }
            if c == 38 || c == 42 || c == 33 {
                var j = i + 1
                while j < n && !isSpace(p[j]) && p[j] != 44 && p[j] != 93 && p[j] != 125 { j += 1 }
                emit(i, j, c == 33 ? .type : .variable); i = j; continue
            }
            if isDigit(c) || ((c == 45 || c == 43) && isDigit(at(i + 1))) {
                var j = i + 1
                while j < n && !isSpace(p[j]) && p[j] != 44 && p[j] != 93 && p[j] != 125 && p[j] != 35 { j += 1 }
                if expectValue || !lineHasKey(i) { emit(i, j, isNumeric(i, j) ? .number : .plain) }
                else { emit(i, j, .attribute) }
                i = j; continue
            }
            // plain scalar / key
            var j = i
            while j < n {
                let x = p[j]
                if x == 58 && (j + 1 >= n || isSpace(p[j + 1])) { break }
                if x == 35 && j > i && isSpace(p[j - 1]) { break }
                if !expectValue && (x == 44 || x == 93 || x == 125) && j > i { break }
                j += 1
            }
            var e = j
            while e > i && isSpace(p[e - 1]) { e -= 1 }
            if j < n && p[j] == 58 && !expectValue {
                emit(i, e, .attribute); i = j + 1; expectValue = true; continue
            }
            if e > i {
                if tableWord(i, e) { emit(i, e, .constant) }
            }
            i = max(j, i + 1)
            if j < n && (p[j] == 44 || p[j] == 93 || p[j] == 125) { continue }
        }
    }

    func tableWord(_ s: Int, _ e: Int) -> Bool {
        let l = e - s
        if l == 4 { return has(s, u16("true")) || has(s, u16("null")) || has(s, u16("True")) || has(s, u16("TRUE")) }
        if l == 5 { return has(s, u16("false")) || has(s, u16("False")) || has(s, u16("FALSE")) }
        if l == 1 { return p[s] == 126 }
        return false
    }

    func isNumeric(_ s: Int, _ e: Int) -> Bool {
        var k = s
        if p[k] == 45 || p[k] == 43 { k += 1 }
        var any = false
        while k < e { let c = p[k]; if isDigit(c) { any = true } else if c != 46 && c != 95 { return false }; k += 1 }
        return any
    }

    func lineHasKey(_ k: Int) -> Bool {
        var j = k
        while j < n { if p[j] == 58 && (j + 1 >= n || isSpace(p[j + 1])) { return true }; j += 1 }
        return false
    }

    func lexYAMLBlock() {
        var ind = 0
        while ind < n && p[ind] == 32 { ind += 1 }
        if ind >= n { i = n; return }   // blank line stays in block
        if ind > Int(st.sub) { emit(0, n, .string); i = n; return }
        st.mode = .yaml; st.sub = 0
    }

    // MARK: Markdown

    func lexMarkdown() {
        var ind = 0
        while ind < n && p[ind] == 32 { ind += 1 }
        if ind >= n { i = n; return }
        let c = p[ind]
        if c == 35 {
            var j = ind
            while j < n && p[j] == 35 { j += 1 }
            if j - ind <= 6 && (j >= n || p[j] == 32) { emit(ind, n, .heading); i = n; return }
        }
        if (c == 96 || c == 126) && at(ind + 1) == c && at(ind + 2) == c {
            emit(ind, n, .keyword); st.mode = .mdFence; st.sub = c == 96 ? 0 : 1
            st.label = [c]
            i = n; return
        }
        if c == 62 { emit(ind, ind + 1, .comment); i = ind + 1 }
        else if (c == 45 || c == 42 || c == 43) && (at(ind + 1) == 32) {
            emit(ind, ind + 1, .keyword); i = ind + 1
        } else if isDigit(c) {
            var j = ind
            while j < n && isDigit(p[j]) { j += 1 }
            if (at(j) == 46 || at(j) == 41) && at(j + 1) == 32 { emit(ind, j + 1, .keyword); i = j + 1 }
        } else if (c == 45 || c == 42 || c == 95) && at(ind + 1) == c && at(ind + 2) == c {
            var j = ind; while j < n && (p[j] == c || p[j] == 32) { j += 1 }
            if j >= n { emit(ind, n, .keyword); i = n; return }
        }
        if i < ind { i = ind }
        mdInline()
    }

    func mdInline() {
        while i < n {
            let c = p[i]
            switch c {
            case 92: i += 2
            case 96:
                var run = 1
                while at(i + run) == 96 { run += 1 }
                var j = i + run
                var close = -1
                while j < n {
                    if p[j] == 96 {
                        var r = 1
                        while at(j + r) == 96 { r += 1 }
                        if r == run { close = j + r; break }
                        j += r
                    } else { j += 1 }
                }
                if close > 0 { emit(i, close, .string); i = close } else { i += run }
            case 42, 95:
                var run = 1
                while at(i + run) == c { run += 1 }
                if run > 3 { i += run; continue }
                if c == 95 && i > 0 && isIdChar(p[i - 1]) { i += run; continue }
                var j = i + run
                var close = -1
                while j < n {
                    if p[j] == 92 { j += 2; continue }
                    if p[j] == c {
                        var r = 0
                        while at(j + r) == c { r += 1 }
                        if r >= run && !isSpace(p[j - 1]) && !(c == 95 && isIdChar(at(j + r))) { close = j + run; break }
                        j += r
                    } else { j += 1 }
                }
                if close > 0 && !isSpace(at(i + run)) { emit(i, close, .keyword); i = close } else { i += run }
            case 91, 33:
                let s = i
                var j = c == 33 ? i + 1 : i
                if at(j) != 91 { i += 1; continue }
                j += 1
                var depth = 1
                while j < n && depth > 0 { if p[j] == 91 { depth += 1 } else if p[j] == 93 { depth -= 1 }; j += 1 }
                if depth == 0 && (at(j) == 40 || at(j) == 91) {
                    let closer: UInt16 = at(j) == 40 ? 41 : 93
                    var m = j + 1
                    while m < n && p[m] != closer { m += 1 }
                    if m < n { emit(s, m + 1, .link); i = m + 1; continue }
                }
                i = s + 1
            case 60:
                var j = i + 1
                while j < n && p[j] != 62 && !isSpace(p[j]) { j += 1 }
                if at(j) == 62 && j > i + 1 && (has(i + 1, u16("http")) || has(i + 1, u16("mailto"))) { emit(i, j + 1, .link); i = j + 1 } else { i += 1 }
            case 104:
                if has(i, u16("http://")) || has(i, u16("https://")) {
                    var j = i
                    while j < n && !isSpace(p[j]) && p[j] != 41 && p[j] != 62 { j += 1 }
                    emit(i, j, .link); i = j
                } else { i += 1 }
            default: i += 1
            }
        }
    }

    func lexMDFence() {
        var ind = 0
        while ind < n && p[ind] == 32 { ind += 1 }
        let f = st.label.first ?? 96
        if at(ind) == f && at(ind + 1) == f && at(ind + 2) == f {
            emit(ind, n, .keyword); st.mode = .md; st.sub = 0; st.label = []; i = n; return
        }
        emit(0, n, .string); i = n
    }

    // MARK: Shell

    func lexShell() {
        var wordStart = true
        var cmdStart = true
        while i < n {
            let c = p[i]
            if isSpace(c) { i += 1; wordStart = true; continue }
            switch c {
            case 35:
                if wordStart { emit(i, n, .comment); i = n } else { i += 1 }
            case 39:
                let s = i; st.push(); st.mode = .shSQ; st.sub = 0; i += 1; scanShSQ(s); if st.mode == .shSQ { return }
            case 34:
                let s = i; st.push(); st.mode = .shDQ; st.sub = 0; i += 1; scanShDQ(s); if st.mode == .shDQ { return }
            case 36:
                if at(i + 1) == 123 {
                    var j = i + 2
                    while j < n && p[j] != 125 { j += 1 }
                    j = min(n, j + 1)
                    emit(i, j, .variable); i = j
                } else if isIdStart(at(i + 1)) {
                    let e = scanIdent(i + 1); emit(i, e, .variable); i = e
                } else if isDigit(at(i + 1)) || at(i + 1) == 63 || at(i + 1) == 64 || at(i + 1) == 33 {
                    emit(i, i + 2, .variable); i += 2
                } else { i += 1 }
            case 45:
                if wordStart && (isIdStart(at(i + 1)) || at(i + 1) == 45) {
                    var j = i + 1
                    while j < n && (isIdChar(p[j]) || p[j] == 45) { j += 1 }
                    emit(i, j, .attribute); i = j
                } else { i += 1 }
            case 124, 59, 38, 40:
                cmdStart = true; i += 1; wordStart = true; continue
            default:
                if isIdStart(c) {
                    let e = scanIdent(i)
                    if at(e) == 61 && cmdStart { emit(i, e, .variable) }
                    else if let k = tables.kw.lookup(p, i, e) { emit(i, e, k) }
                    i = e
                } else if isDigit(c) {
                    let e = scanNumber(i); emit(i, e, .number); i = e
                } else { i += 1 }
            }
            wordStart = false
            cmdStart = false
        }
    }

    func scanShSQ(_ s: Int) {
        while i < n {
            if p[i] == 39 { i += 1; emit(s, i, .string); st.pop(default: .sh); return }
            i += 1
        }
        emit(s, n, .string)
    }

    func scanShDQ(_ s0: Int) {
        var s = s0
        while i < n {
            let c = p[i]
            if c == 92 { i += 2; continue }
            if c == 34 { i += 1; emit(s, i, .string); st.pop(default: .sh); return }
            if c == 36 && (isIdStart(at(i + 1)) || at(i + 1) == 123) {
                emit(s, i, .string)
                var e: Int
                if at(i + 1) == 123 {
                    e = i + 2
                    while e < n && p[e] != 125 { e += 1 }
                    e = min(n, e + 1)
                } else { e = scanIdent(i + 1) }
                emit(i, e, .variable); i = e; s = e; continue
            }
            i += 1
        }
        i = n
        emit(s, n, .string)
    }
}
