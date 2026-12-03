import Foundation
import IDEmCore

@inline(__always) func isIdStart(_ c: UInt16) -> Bool {
    (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || c == 95 || c >= 128
}
@inline(__always) func isDigit(_ c: UInt16) -> Bool { c >= 48 && c <= 57 }
@inline(__always) func isIdChar(_ c: UInt16) -> Bool { isIdStart(c) || isDigit(c) }
@inline(__always) func isSpace(_ c: UInt16) -> Bool { c == 32 || c == 9 || c == 13 || c == 12 }

func u16(_ s: String) -> [UInt16] { Array(s.utf16) }

/// Line lexer. One instance per highlighter; `lex` processes one line given the start state.
final class Lexer {
    let lang: Language
    var p: UnsafePointer<UInt16>
    var n = 0
    var i = 0
    var st: LState
    var toks: [Tok] = []
    let initial: LState
    let tables: LangTables
    let jsTable: KindTable

    init(language: Language) {
        lang = language
        let m: Mode
        switch language {
        case .php, .blade, .twig, .html, .xml: m = .html
        case .css: m = .css
        case .javascript, .typescript, .json: m = .js
        case .python: m = .py
        case .swift: m = .swiftCode
        case .yaml: m = .yaml
        case .markdown: m = .md
        case .shell: m = .sh
        case .sql: m = .sql
        case .plain: m = .plain
        }
        initial = LState(mode: m)
        st = initial
        tables = LangTables.make(for: language)
        jsTable = (language == .javascript || language == .typescript || language == .json) ? tables.kw : LangTables.make(for: .javascript).kw
        p = UnsafePointer(bitPattern: 8)!
        toks.reserveCapacity(64)
    }

    func lex(_ base: UnsafePointer<UInt16>, count: Int, state: inout LState) -> [Tok] {
        p = base; n = count; i = 0; st = state
        toks.removeAll(keepingCapacity: true)
        run()
        state = st
        return toks.isEmpty ? [] : Array(toks)
    }

    func run() {
        while i < n {
            switch st.mode {
            case .plain: i = n
            case .html: lexHTML()
            case .tag: lexTag()
            case .attrDQ: lexAttr(34, i)
            case .attrSQ: lexAttr(39, i)
            case .tmplComment: lexTmplComment(skip: 0)
            case .js, .template: lexJS()
            case .css: lexCSS()
            case .php: lexPHP()
            case .phpDQ: scanPhpDQ(i)
            case .phpSQ: scanPhpSQ(i)
            case .heredoc, .nowdoc: lexHeredoc()
            case .blockComment: lexBlock(doc: false)
            case .docComment: lexBlock(doc: true)
            case .twig: lexTwig()
            case .py: lexPython()
            case .pyTriple: lexPyTriple(i)
            case .yaml: lexYAML()
            case .yamlBlock: lexYAMLBlock()
            case .md: lexMarkdown()
            case .mdFence: lexMDFence()
            case .sh: lexShell()
            case .shDQ: scanShDQ(i)
            case .shSQ: scanShSQ(i)
            case .sql: lexSQL()
            case .swiftCode: lexSwiftCode()
            case .swiftString: lexSwiftString()
            case .swiftComment: lexSwiftComment()
            }
        }
    }

    // MARK: helpers

    @inline(__always) func at(_ k: Int) -> UInt16 { k < n ? p[k] : 0 }

    @inline(__always) func emit(_ s: Int, _ e: Int, _ kind: TokenKind) {
        if e <= s { return }
        if let last = toks.last, last.k == kind, Int(last.s + last.l) == s {
            toks[toks.count - 1].l += Int32(e - s)
        } else {
            toks.append(Tok(s: Int32(s), l: Int32(e - s), k: kind))
        }
    }

    func has(_ k: Int, _ w: [UInt16]) -> Bool {
        if k + w.count > n { return false }
        var j = 0
        while j < w.count { if p[k + j] != w[j] { return false }; j += 1 }
        return true
    }
    func hasFold(_ k: Int, _ w: [UInt16]) -> Bool {
        if k + w.count > n { return false }
        var j = 0
        while j < w.count {
            var c = p[k + j]
            if c >= 65 && c <= 90 { c += 32 }
            if c != w[j] { return false }
            j += 1
        }
        return true
    }

    func skipSpaces(_ k: Int) -> Int {
        var j = k
        while j < n && (p[j] == 32 || p[j] == 9) { j += 1 }
        return j
    }

    func scanIdent(_ k: Int) -> Int {
        var j = k
        while j < n && isIdChar(p[j]) { j += 1 }
        return j
    }

    /// Scans a numeric literal starting at k (digit or '.' digit).
    func scanNumber(_ k: Int) -> Int {
        var j = k
        if p[j] == 48 && (at(j + 1) | 32 == 120 || at(j + 1) | 32 == 98 || at(j + 1) | 32 == 111) {
            j += 2
            while j < n, isIdChar(p[j]) { j += 1 }
            return j
        }
        while j < n, isDigit(p[j]) || p[j] == 95 { j += 1 }
        if j < n, p[j] == 46, isDigit(at(j + 1)) {
            j += 1
            while j < n, isDigit(p[j]) || p[j] == 95 { j += 1 }
        }
        if j < n, p[j] | 32 == 101 {
            var m = j + 1
            if at(m) == 43 || at(m) == 45 { m += 1 }
            if isDigit(at(m)) {
                j = m
                while j < n, isDigit(p[j]) { j += 1 }
            }
        }
        return j
    }

    /// Single-line quoted string with backslash escapes. Returns index after closing quote (or n).
    func scanQuoted(_ k: Int, _ q: UInt16) -> (end: Int, closed: Bool) {
        var j = k + 1
        while j < n {
            let c = p[j]
            if c == 92 { j += 2; continue }
            if c == q { return (j + 1, true) }
            j += 1
        }
        return (n, false)
    }

    func isUpperWord(_ s: Int, _ e: Int) -> Bool {
        if e - s < 2 { return false }
        var k = s
        while k < e { let c = p[k]; if c >= 97 && c <= 122 { return false }; k += 1 }
        return true
    }
    @inline(__always) func isUpperStart(_ k: Int) -> Bool { p[k] >= 65 && p[k] <= 90 }
}

/// Per-language keyword tables.
struct LangTables {
    var kw = KindTable([])
    var kw2 = KindTable([])   // secondary (e.g. twig / types)

    static func make(for l: Language) -> LangTables {
        var t = LangTables()
        switch l {
        case .php, .blade:
            t.kw = KindTable(fold: true, [
                (.keyword, "abstract and as break callable case catch class clone const continue declare default do echo else elseif empty enddeclare endfor endforeach endif endswitch endwhile enum eval exit die extends final finally fn for foreach function global goto if implements include include_once instanceof insteadof interface isset list match namespace new or print private protected public readonly require require_once return static switch throw trait try unset use var while xor yield from self parent this"),
                (.type, "int float string bool array void mixed iterable object never"),
                (.constant, "true false null")])
        case .javascript, .typescript:
            var kws = "break case catch class const continue debugger default delete do else export extends finally for function if import in instanceof let new of return static super switch this throw try typeof var void while with yield async await from as get set"
            var types = ""
            if l == .typescript {
                kws += " interface type enum implements namespace declare abstract readonly public private protected is keyof infer satisfies module"
                types = "string number boolean any never unknown object bigint symbol"
            }
            t.kw = KindTable([(.keyword, kws), (.type, types), (.constant, "true false null undefined NaN Infinity")])
        case .swift:
            t.kw = KindTable([
                (.keyword, "associatedtype class deinit enum extension fileprivate func import init inout internal let operator private precedencegroup protocol public rethrows static struct subscript typealias var break case catch continue default defer do else fallthrough for guard if in repeat return throw switch where while as await is throws try self Self super Any convenience dynamic final indirect mutating nonmutating override unowned weak nonisolated isolated consuming borrowing sending willSet didSet associativity"),
                (.constant, "true false nil")])
            // Contextual words that are legitimate identifiers elsewhere (see `swiftWord`).
            t.kw2 = KindTable([
                (.keyword, "async actor get set some any each package open macro lazy required prefix postfix infix")])
        case .json:
            t.kw = KindTable([(.constant, "true false null")])
        case .python:
            t.kw = KindTable([
                (.keyword, "and as assert async await break class continue def del elif else except finally for from global if import in is lambda nonlocal not or pass raise return try while with yield match case self cls"),
                (.constant, "True False None"),
                (.type, "int str float bool list dict set tuple bytes object type")])
        case .shell:
            t.kw = KindTable([
                (.keyword, "if then else elif fi for while until do done case esac in function select return exit export local readonly declare unset source set shift eval exec FROM RUN CMD ENTRYPOINT COPY ADD ENV ARG WORKDIR EXPOSE VOLUME USER LABEL"),
                (.function, "echo cd pwd test read printf trap alias ls cat grep sed awk mkdir rm cp mv chmod chown find git docker composer php npm yarn make sudo curl wget kill")])
        case .sql:
            t.kw = KindTable(fold: true, [
                (.keyword, "select from where and or not in is null like between join inner left right outer full cross on as group by order having limit offset insert into values update set delete create alter drop table index view database schema primary key foreign references unique default constraint union all distinct case when then else end exists asc desc with begin commit rollback truncate add column if explain use show describe grant revoke trigger procedure function returns return declare cascade check auto_increment engine charset collate"),
                (.type, "int integer bigint smallint tinyint mediumint decimal numeric float double real varchar char text mediumtext longtext blob date datetime timestamp time year boolean bool json uuid serial enum"),
                (.constant, "true false")])
        case .twig:
            t.kw = KindTable([
                (.keyword, "if else elseif endif for endfor in is not and or block endblock extends include embed endembed set endset macro endmacro import from as with only apply endapply autoescape endautoescape verbatim endverbatim use sandbox endsandbox do flush deprecated matches starts ends b-and b-or b-xor"),
                (.constant, "true false null none")])
        default: break
        }
        return t
    }
}
