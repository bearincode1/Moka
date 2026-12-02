import Foundation
import IDEmCore

private let kScriptEnd = u16("</script"), kStyleEnd = u16("</style")

extension Lexer {
    /// Handles `</script` / `</style` and template/php embedding in script and style bodies. Returns true if mode changed.
    func embeddedCheck(_ c: UInt16, css: Bool) -> Bool {
        if c == 60 {
            if hasFold(i, css ? kStyleEnd : kScriptEnd) { st.mode = .html; st.sub = 0; return true }
            let ek = embedKind(i, allowAt: false)
            if ek != 0 { enterEmbedded(i, ek); return true }
        } else if c == 123 && hasTmpl {
            let ek = embedKind(i, allowAt: false)
            if ek != 0 { enterEmbedded(i, ek); return true }
        }
        return false
    }

    // MARK: JavaScript / TypeScript / JSON

    func lexJS() {
        if st.mode == .template { scanTemplate(i); return }
        let emb = st.sub & 1 != 0
        let json = lang == .json
        var prevValue = false
        var last: UInt8 = 0   // 1 '.', 2 function kw, 3 class-ish kw
        while i < n {
            let c = p[i]
            if isSpace(c) { i += 1; continue }
            if emb && (c == 60 || c == 123) && embeddedCheck(c, css: false) { return }
            switch c {
            case 47: // /
                let d = at(i + 1)
                if d == 47 { emit(i, n, .comment); i = n }
                else if d == 42 {
                    let doc = at(i + 2) == 42 && at(i + 3) != 47
                    st.push(); st.mode = doc ? .docComment : .blockComment; st.sub = 0
                    lexBlock(doc: doc, skip: 2); return
                } else if !prevValue && !(i > 0 && p[i - 1] == 60), let e = scanRegex(i) {
                    emit(i, e, .string); i = e; prevValue = true
                } else { i += 1; prevValue = false }
            case 34, 39:
                let r = scanQuoted(i, c)
                if json {
                    let nx = skipSpaces(r.end)
                    emit(i, r.end, at(nx) == 58 ? .attribute : .string)
                } else { emit(i, r.end, .string) }
                i = r.end; prevValue = true; last = 0
            case 96:
                if json { i += 1; continue }
                st.push(); st.mode = .template; st.sub = 0
                let s = i; i += 1
                scanTemplate(s); return
            case 125: // }
                if st.stack != 0 && st.topMode == .template {
                    if st.sub >> 4 == 0 {
                        st.pop(default: .js)
                        let s = i; i += 1
                        scanTemplateFrom(s); return
                    }
                    st.sub -= 16
                }
                i += 1; prevValue = true
            case 123: // {
                if st.stack != 0 && st.topMode == .template && st.sub >> 4 < 15 { st.sub += 16 }
                i += 1; prevValue = false
            case 41, 93: i += 1; prevValue = true
            case 64: // decorator
                if isIdStart(at(i + 1)) {
                    var j = scanIdent(i + 1)
                    while at(j) == 46 && isIdStart(at(j + 1)) { j = scanIdent(j + 1) }
                    emit(i, j, .annotation); i = j
                } else { i += 1 }
            default:
                if isDigit(c) || (c == 46 && isDigit(at(i + 1))) {
                    let j = scanNumber(i); emit(i, j, .number); i = j; prevValue = true; last = 0
                } else if isIdStart(c) || c == 36 {
                    var j = i + 1
                    while j < n && (isIdChar(p[j]) || p[j] == 36) { j += 1 }
                    let s = i
                    i = j
                    let nc = at(skipSpaces(j))
                    if last == 1 {
                        if nc == 40 { emit(s, j, .function) }
                        prevValue = true; last = 0
                    } else if let k = jsTable.lookup(p, s, j) {
                        emit(s, j, k)
                        if k == .keyword {
                            let len = j - s
                            if len == 8 && has(s, u16("function")) { last = 2 }
                            else if has(s, u16("class")) || has(s, u16("extends")) || has(s, u16("new")) || has(s, u16("interface")) || has(s, u16("implements")) || has(s, u16("enum")) { last = 3 }
                            else { last = 0 }
                            prevValue = (len == 4 && has(s, u16("this"))) || (len == 5 && has(s, u16("super")))
                        } else { last = 0; prevValue = true }
                    } else {
                        if last == 2 { emit(s, j, .function) }
                        else if last == 3 { emit(s, j, .type) }
                        else if nc == 40 { emit(s, j, .function) }
                        else if isUpperWord(s, j) { emit(s, j, .constant) }
                        else if isUpperStart(s) { emit(s, j, .type) }
                        last = 0; prevValue = true
                    }
                } else {
                    i += 1
                    prevValue = false
                    if c == 46 { last = 1 }
                    else if c == 61 || c == 44 || c == 40 || c == 58 || c == 59 || c == 33 || c == 38 || c == 124 || c == 63 || c == 60 || c == 62 { last = 0 }
                }
            }
            if last == 1 && c != 46 { last = 0 }
        }
    }

    func scanRegex(_ k: Int) -> Int? {
        var j = k + 1
        var inClass = false
        while j < n {
            let c = p[j]
            if c == 92 { j += 2; continue }
            if c == 91 { inClass = true }
            else if c == 93 { inClass = false }
            else if c == 47 && !inClass {
                if j == k + 1 { return nil }
                j += 1
                while j < n && isIdChar(p[j]) { j += 1 }
                return j
            }
            j += 1
        }
        return nil
    }

    func scanTemplate(_ s: Int) { scanTemplateFrom(s) }

    /// Continues a template literal from `s` (token start); i points at the first unscanned char.
    func scanTemplateFrom(_ s0: Int) {
        var s = s0
        if st.mode != .template { st.push(); st.mode = .template; st.sub = 0 }
        while i < n {
            let c = p[i]
            if c == 92 {
                emit(s, i, .string)
                let e = min(n, i + 2)
                emit(i, e, .escape); i = e; s = e; continue
            }
            if c == 96 { i += 1; emit(s, i, .string); st.pop(default: .js); return }
            if c == 36 && at(i + 1) == 123 {
                emit(s, i + 2, .string)
                i += 2
                st.push(); st.mode = .js; st.sub = 0
                return
            }
            i += 1
        }
        emit(s, n, .string)
    }

    // MARK: CSS / SCSS

    func lexCSS() {
        let emb = st.sub & 1 != 0
        var inValue = false
        var atStmt = true
        var selCtx = false
        while i < n {
            let c = p[i]
            if isSpace(c) { i += 1; continue }
            if emb && (c == 60 || c == 123) && embeddedCheck(c, css: true) { return }
            let depth = Int(st.sub >> 4)
            if atStmt && c != 125 && c != 59 && !(c == 47 && (at(i + 1) == 42 || at(i + 1) == 47)) {
                atStmt = false
                if depth == 0 { selCtx = true }
                else {
                    var j = i; selCtx = false
                    while j < n {
                        let x = p[j]
                        if x == 123 { selCtx = true; break }
                        if x == 59 || x == 125 { break }
                        j += 1
                    }
                }
            }
            switch c {
            case 47:
                if at(i + 1) == 42 {
                    st.push(); st.mode = .blockComment; st.sub = 0
                    lexBlock(doc: false, skip: 2); return
                }
                if at(i + 1) == 47 && !(i > 0 && p[i - 1] == 58) { emit(i, n, .comment); i = n } else { i += 1 }
            case 34, 39:
                let r = scanQuoted(i, c); emit(i, r.end, .string); i = r.end
            case 123:
                if depth < 15 { st.sub += 16 }
                atStmt = true; inValue = false; i += 1
            case 125:
                if depth > 0 { st.sub -= 16 }
                atStmt = true; inValue = false; i += 1
            case 59: atStmt = true; inValue = false; i += 1
            case 58:
                if !selCtx && !inValue { inValue = true; i += 1 }
                else if selCtx {
                    var j = i + 1
                    if at(j) == 58 { j += 1 }
                    let e = scanCssIdent(j)
                    emit(i, e, .keyword); i = max(e, i + 1)
                } else { i += 1 }
            case 64:
                let e = scanCssIdent(i + 1)
                emit(i, e, .keyword); i = max(e, i + 1)
            case 35:
                if inValue {
                    var j = i + 1
                    while j < n && isIdChar(p[j]) { j += 1 }
                    emit(i, j, .number); i = j
                } else {
                    let e = scanCssIdent(i + 1); emit(i, e, .constant); i = max(e, i + 1)
                }
            case 46:
                if isDigit(at(i + 1)) && inValue { let e = cssNumber(i); emit(i, e, .number); i = e }
                else if !inValue && selCtx { let e = scanCssIdent(i + 1); emit(i, e, .type); i = max(e, i + 1) }
                else { i += 1 }
            case 36:
                let e = scanCssIdent(i + 1); emit(i, e, .variable); i = max(e, i + 1)
            case 33:
                let e = scanIdent(i + 1); emit(i, e, .keyword); i = max(e, i + 1)
            case 91:
                var j = i
                while j < n && p[j] != 93 { j += 1 }
                j = min(n, j + 1)
                emit(i, j, .attribute); i = j
            default:
                if isDigit(c) || (c == 45 && (isDigit(at(i + 1)) || (at(i + 1) == 46 && isDigit(at(i + 2))))) {
                    let e = cssNumber(i); emit(i, e, .number); i = e
                } else if c == 45 && at(i + 1) == 45 {
                    let e = scanCssIdent(i); emit(i, e, .variable); i = e
                } else if isIdStart(c) || c == 45 {
                    let e = scanCssIdent(i)
                    let s = i
                    i = max(e, i + 1)
                    if inValue {
                        if at(e) == 40 {
                            emit(s, e, .function)
                            if e - s == 3 && has(s, u16("url")) && at(e + 1) != 34 && at(e + 1) != 39 {
                                var j = e + 1
                                while j < n && p[j] != 41 { j += 1 }
                                emit(e + 1, j, .string); i = j
                            }
                        }
                    } else if selCtx { emit(s, e, .tag) }
                    else { emit(s, e, .attribute) }
                } else { i += 1 }
            }
        }
    }

    func scanCssIdent(_ k: Int) -> Int {
        var j = k
        while j < n && (isIdChar(p[j]) || p[j] == 45) { j += 1 }
        return j
    }

    func cssNumber(_ k: Int) -> Int {
        var j = k
        if p[j] == 45 { j += 1 }
        while j < n && (isDigit(p[j]) || p[j] == 46) { j += 1 }
        while j < n && ((p[j] >= 97 && p[j] <= 122) || (p[j] >= 65 && p[j] <= 90) || p[j] == 37) { j += 1 }
        return j
    }

    // MARK: SQL

    func lexSQL() {
        while i < n {
            let c = p[i]
            if isSpace(c) { i += 1; continue }
            switch c {
            case 45:
                if at(i + 1) == 45 { emit(i, n, .comment); i = n } else { i += 1 }
            case 35:
                emit(i, n, .comment); i = n
            case 47:
                if at(i + 1) == 42 {
                    st.push(); st.mode = .blockComment; st.sub = 0
                    lexBlock(doc: false, skip: 2); return
                }
                i += 1
            case 39, 34:
                let r = scanQuoted(i, c); emit(i, r.end, .string); i = r.end
            case 96:
                let r = scanQuoted(i, 96); emit(i, r.end, .variable); i = r.end
            case 64, 58:
                let e = scanIdent(i + 1)
                if e > i + 1 { emit(i, e, .variable); i = e } else { i += 1 }
            default:
                if isDigit(c) { let e = scanNumber(i); emit(i, e, .number); i = e }
                else if isIdStart(c) {
                    let e = scanIdent(i)
                    if let k = tables.kw.lookup(p, i, e) { emit(i, e, k) }
                    else if at(skipSpaces(e)) == 40 { emit(i, e, .function) }
                    i = e
                } else { i += 1 }
            }
        }
    }
}
