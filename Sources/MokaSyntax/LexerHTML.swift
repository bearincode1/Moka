import Foundation
import MokaCore

private let kScript = u16("script"), kStyle = u16("style"), kPhp = u16("<?php"), kXml = u16("<?xml")
private let kCommentOpen = u16("<!--")
private let tmplTerm: [[UInt16]] = [u16("--}}"), u16("#}"), u16("-->")]

extension Lexer {
    var hasTmpl: Bool { lang == .blade || lang == .twig }

    /// Detects the start of an embedded-language section at k. 0 = none.
    func embedKind(_ k: Int, allowAt: Bool) -> UInt8 {
        let c = p[k]
        if c == 60 {
            if (lang == .php || lang == .blade) && at(k + 1) == 63 {
                if hasFold(k, kXml) { return 0 }
                if hasFold(k, kPhp) && !isIdChar(at(k + 5)) { return 1 }
                if at(k + 2) == 61 { return 2 }
                return 3
            }
        } else if c == 123 {
            let d = at(k + 1)
            if lang == .blade {
                if d == 123 { return (at(k + 2) == 45 && at(k + 3) == 45) ? 4 : 5 }
                if d == 33 && at(k + 2) == 33 { return 6 }
            } else if lang == .twig {
                if d == 35 { return 10 }
                if d == 123 { return 11 }
                if d == 37 { return 12 }
            }
        } else if c == 64 && allowAt && lang == .blade {
            let d = at(k + 1)
            if (k == 0 || (!isIdChar(p[k - 1]) && p[k - 1] != 64)) && isIdStart(d) && d < 128 { return 9 }
        }
        return 0
    }

    func enterEmbedded(_ k: Int, _ kind: UInt8) {
        switch kind {
        case 1, 2, 3:
            let len = kind == 1 ? 5 : (kind == 2 ? 3 : 2)
            emit(k, k + len, .tag); i = k + len
            st.push(); st.mode = .php; st.sub = 0
        case 4:
            i = k; st.push(); st.mode = .tmplComment; st.sub = 0
            lexTmplComment(skip: 4)
        case 5, 6:
            let len = kind == 5 ? 2 : 3
            emit(k, k + len, .tag); i = k + len
            st.push(); st.mode = .php; st.sub = kind == 5 ? 1 : 2
        case 9:
            let j = scanIdent(k + 1)
            emit(k, j, .keyword); i = j
            let isPhp = j - k - 1 == 3 && p[k + 1] == 112 && p[k + 2] == 104 && p[k + 3] == 112
            let after = skipSpaces(j)
            if isPhp && at(after) != 40 {
                st.push(); st.mode = .php; st.sub = 3
            } else if at(j) == 40 {
                inlineParens(j)
            }
        case 10:
            i = k; st.push(); st.mode = .tmplComment; st.sub = 1
            lexTmplComment(skip: 2)
        case 11, 12:
            emit(k, k + 2, .tag); i = k + 2
            st.push(); st.mode = .twig; st.sub = kind == 11 ? 0 : 1
        default: i = k + 1
        }
    }

    /// Lexes the content of `( ... )` starting at `open` as PHP (same line only).
    func inlineParens(_ open: Int) {
        var depth = 0, j = open
        var q: UInt16 = 0
        while j < n {
            let c = p[j]
            if q != 0 {
                if c == 92 { j += 1 } else if c == q { q = 0 }
            } else if c == 39 || c == 34 { q = c }
            else if c == 40 { depth += 1 }
            else if c == 41 { depth -= 1; if depth == 0 { break } }
            j += 1
        }
        guard j < n, depth == 0 else { return }
        let saved = st, savedN = n
        st = LState(mode: .php); st.sub = 1
        n = j; i = open + 1
        run()
        st = saved; n = savedN; i = j
    }

    func lexTmplComment(skip: Int) {
        let term = tmplTerm[Int(st.sub & 15) < 3 ? Int(st.sub & 15) : 2]
        let s = i
        var j = i + skip
        while j < n {
            if p[j] == term[0] && has(j, term) {
                emit(s, j + term.count, .comment); i = j + term.count
                st.pop(default: .html)
                return
            }
            j += 1
        }
        emit(s, n, .comment); i = n
    }

    func lexHTML() {
        let tm = hasTmpl
        while i < n {
            let c = p[i]
            if c == 60 {
                let ek = embedKind(i, allowAt: true)
                if ek != 0 { enterEmbedded(i, ek); return }
                if has(i, kCommentOpen) {
                    st.push(); st.mode = .tmplComment; st.sub = 2
                    lexTmplComment(skip: 4); return
                }
                let d = at(i + 1)
                if d == 33 {
                    var j = i + 2
                    while j < n && p[j] != 62 { j += 1 }
                    if j < n { j += 1 }
                    emit(i, j, .annotation); i = j; continue
                }
                if d == 63 {
                    var j = i + 2
                    while j < n && !(p[j] == 63 && at(j + 1) == 62) { j += 1 }
                    j = min(n, j + 2)
                    emit(i, j, .annotation); i = j; continue
                }
                if isIdStart(d) || (d == 47 && isIdStart(at(i + 2))) {
                    let closing = d == 47
                    var j = i + (closing ? 2 : 1)
                    let ns = j
                    while j < n {
                        let x = p[j]
                        if isIdChar(x) || x == 45 || x == 58 || x == 46 { j += 1 } else { break }
                    }
                    emit(i, j, .tag)
                    var flags: UInt8 = 0
                    if closing { flags = 4 }
                    else if lang != .xml {
                        if j - ns == 6 && hasFold(ns, kScript) { flags = 1 }
                        else if j - ns == 5 && hasFold(ns, kStyle) { flags = 2 }
                    }
                    st.mode = .tag; st.sub = flags; i = j
                    return
                }
                i += 1
            } else if c == 38 {
                var j = i + 1
                if at(j) == 35 { j += 1 }
                while j < n && isIdChar(p[j]) { j += 1 }
                if j < n && p[j] == 59 && j > i + 1 { emit(i, j + 1, .escape); i = j + 1 } else { i += 1 }
            } else if tm && (c == 123 || c == 64) {
                let ek = embedKind(i, allowAt: true)
                if ek != 0 { enterEmbedded(i, ek); return }
                i += 1
            } else {
                i += 1
            }
        }
    }

    func lexTag() {
        let flags = st.sub & 15
        while i < n {
            let c = p[i]
            if isSpace(c) { i += 1; continue }
            if c == 62 {
                emit(i, i + 1, .tag); i += 1
                if flags & 4 == 0 && flags & 1 != 0 { st.mode = .js; st.sub = 1 }
                else if flags & 4 == 0 && flags & 2 != 0 { st.mode = .css; st.sub = 1 }
                else { st.mode = .html; st.sub = 0 }
                return
            }
            if c == 47 && at(i + 1) == 62 { emit(i, i + 2, .tag); i += 2; st.mode = .html; st.sub = 0; return }
            if c == 34 || c == 39 {
                let s = i
                i += 1
                st.mode = c == 34 ? .attrDQ : .attrSQ
                lexAttr(c, s)
                return
            }
            if c == 61 { i += 1; continue }
            if c == 60 || c == 123 {
                let ek = embedKind(i, allowAt: false)
                if ek != 0 { enterEmbedded(i, ek); return }
            }
            let isVal = i > 0 && p[i - 1] == 61
            var j = i
            while j < n {
                let x = p[j]
                if isSpace(x) || (x == 61 && !isVal) || x == 62 || x == 34 || x == 39 || (x == 47 && at(j + 1) == 62) { break }
                if (x == 60 || x == 123) && j > i && embedKind(j, allowAt: false) != 0 { break }
                j += 1
            }
            if j == i { j = i + 1 }
            emit(i, j, isVal ? .string : .attribute)
            i = j
        }
    }

    func lexAttr(_ q: UInt16, _ s0: Int) {
        let s = s0
        while i < n {
            let c = p[i]
            if c == q { i += 1; emit(s, i, .string); st.mode = .tag; return }
            if c == 60 || c == 123 {
                let ek = embedKind(i, allowAt: false)
                if ek != 0 { emit(s, i, .string); enterEmbedded(i, ek); return }
            }
            i += 1
        }
        emit(s, n, .string)
    }

    func lexTwig() {
        let stmt = st.sub & 1 == 1
        var prev: UInt16 = 0
        while i < n {
            let c = p[i]
            if isSpace(c) { i += 1; continue }
            if (c == 125 && at(i + 1) == 125 && !stmt) || (c == 37 && at(i + 1) == 125 && stmt) {
                emit(i, i + 2, .tag); i += 2; st.pop(default: .html); return
            }
            if (c == 45 || c == 126) &&
                ((at(i + 1) == 125 && at(i + 2) == 125 && !stmt) || (at(i + 1) == 37 && at(i + 2) == 125 && stmt)) {
                emit(i, i + 3, .tag); i += 3; st.pop(default: .html); return
            }
            if c == 34 || c == 39 {
                let r = scanQuoted(i, c)
                emit(i, r.end, .string); i = r.end; prev = c; continue
            }
            if isDigit(c) {
                let j = scanNumber(i); emit(i, j, .number); i = j; prev = c; continue
            }
            if isIdStart(c) {
                let j = scanIdent(i)
                if let k = tables.kw.lookup(p, i, j) { emit(i, j, k) }
                else if prev == 124 || at(skipSpaces(j)) == 40 { emit(i, j, .function) }
                else if prev != 46 { emit(i, j, .variable) }
                i = j; prev = p[j - 1]; continue
            }
            prev = c; i += 1
        }
    }
}
