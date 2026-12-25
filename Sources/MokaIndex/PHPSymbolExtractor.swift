import Foundation
import MokaCore

extension SymbolInfo.Kind {
    var isPHPType: Bool { self == .class || self == .interface || self == .trait || self == .enum }
}

/// A path-independent symbol record (so it can be cached by content hash and shared between worktrees).
public struct PHPSymbolRecord: Codable, Hashable, Sendable {
    public var name: String
    public var qualifiedName: String
    public var kind: SymbolInfo.Kind
    public var line: Int
    public var column: Int          // utf16 column of the name
    public var endLine: Int         // for types: line of the closing brace
    public var container: String?   // owning class FQN for members
    public var visibility: String?
    public var isStatic: Bool
    public var parent: String?      // resolved FQN of `extends` (classes)
    public var interfaces: [String] // implements (classes/enums) or extends (interfaces)
    public var traits: [String]

    public init(name: String, qualifiedName: String, kind: SymbolInfo.Kind, line: Int, column: Int, endLine: Int,
                container: String? = nil, visibility: String? = nil, isStatic: Bool = false,
                parent: String? = nil, interfaces: [String] = [], traits: [String] = []) {
        self.name = name; self.qualifiedName = qualifiedName; self.kind = kind; self.line = line
        self.column = column; self.endLine = endLine; self.container = container; self.visibility = visibility
        self.isStatic = isStatic; self.parent = parent; self.interfaces = interfaces; self.traits = traits
    }

    // Compact array encoding keeps the cache file small and fast to read/write.
    public init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        name = try c.decode(String.self)
        qualifiedName = try c.decode(String.self)
        kind = SymbolInfo.Kind(rawValue: try c.decode(String.self)) ?? .other
        line = try c.decode(Int.self)
        column = try c.decode(Int.self)
        endLine = try c.decode(Int.self)
        let cont = try c.decode(String.self); container = cont.isEmpty ? nil : cont
        let v = try c.decode(String.self); visibility = v.isEmpty ? nil : v
        isStatic = try c.decode(Bool.self)
        let p = try c.decode(String.self); parent = p.isEmpty ? nil : p
        interfaces = try c.decode([String].self)
        traits = try c.decode([String].self)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(name); try c.encode(qualifiedName); try c.encode(kind.rawValue)
        try c.encode(line); try c.encode(column); try c.encode(endLine)
        try c.encode(container ?? ""); try c.encode(visibility ?? ""); try c.encode(isStatic)
        try c.encode(parent ?? ""); try c.encode(interfaces); try c.encode(traits)
    }
}

public struct PHPFileSymbols: Codable, Sendable, Equatable {
    public var namespace: String?
    /// alias -> FQN for class imports.
    public var uses: [String: String]
    public var functionUses: [String: String]
    public var constUses: [String: String]
    public var symbols: [PHPSymbolRecord]

    public init(namespace: String? = nil, uses: [String: String] = [:], functionUses: [String: String] = [:],
                constUses: [String: String] = [:], symbols: [PHPSymbolRecord] = []) {
        self.namespace = namespace; self.uses = uses; self.functionUses = functionUses
        self.constUses = constUses; self.symbols = symbols
    }

    /// Applies PHP name resolution rules for class names: fully qualified, imported (case-insensitive alias), or relative to the namespace.
    public func resolveClassName(_ name: String) -> String {
        var lower: [String: String] = [:]
        for (k, v) in uses { lower[k.lowercased()] = v }
        return resolvePHPName(name, namespace: namespace, usesLower: lower)
    }

    /// Resolves a function name: explicit import, else the namespaced candidate (callers may also fall back to global).
    public func resolveFunctionCandidates(_ name: String) -> [String] {
        if name.hasPrefix("\\") { return [String(name.dropFirst())] }
        if !name.contains("\\") {
            for (k, v) in functionUses where k.lowercased() == name.lowercased() { return [v] }
            if let ns = namespace, !ns.isEmpty { return [ns + "\\" + name, name] }
            return [name]
        }
        return [resolveClassName(name)]
    }
}

func resolvePHPName(_ name: String, namespace: String?, usesLower: [String: String]) -> String {
    if name.hasPrefix("\\") { return String(name.dropFirst()) }
    let lower = name.lowercased()
    if lower == "self" || lower == "static" || lower == "parent" { return name }
    if lower.hasPrefix("namespace\\") {
        let rest = String(name.dropFirst(10))
        if let ns = namespace, !ns.isEmpty { return ns + "\\" + rest }
        return rest
    }
    let first: Substring, rest: Substring
    if let r = name.firstIndex(of: "\\") { first = name[..<r]; rest = name[r...] } else { first = Substring(name); rest = "" }
    if let f = usesLower[first.lowercased()] { return f + rest }
    if let ns = namespace, !ns.isEmpty { return ns + "\\" + name }
    return name
}

// MARK: - Tokenizer

struct PTok { var kind: UInt8; var s: Int32; var e: Int32 }
enum TK {
    static let ident: UInt8 = 0, variable: UInt8 = 1, string: UInt8 = 2, number: UInt8 = 3
    static let punct: UInt8 = 4, dcolon: UInt8 = 5, arrow: UInt8 = 6, close: UInt8 = 7, comment: UInt8 = 8, attribute: UInt8 = 9
}

@inline(__always) func isIdentStart(_ c: UInt8) -> Bool {
    (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || c == 95 || c == 92 || c >= 128
}
@inline(__always) func isWordChar(_ c: UInt8) -> Bool {
    (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || c == 95 || c >= 128 || (c >= 48 && c <= 57)
}
@inline(__always) func isIdentChar(_ c: UInt8) -> Bool { isWordChar(c) || c == 92 }

/// `all`: with block comments, and with what is inside attributes after an `attribute` token for their `#[`.
func tokenizePHP(_ b: [UInt8], all: Bool = false) -> [PTok] {
    var toks = [PTok]()
    toks.reserveCapacity(b.count / 5)
    let n = b.count
    var i = 0
    var php = false

    func skipQuoted(_ start: Int, _ q: UInt8) -> Int {
        var j = start + 1
        while j < n {
            let c = b[j]
            if c == 92 { j += 2; continue }
            if c == q { return j + 1 }
            j += 1
        }
        return n
    }
    func skipLineComment(_ start: Int) -> Int {
        var j = start
        while j < n {
            if b[j] == 10 { return j }
            if b[j] == 63 && j + 1 < n && b[j + 1] == 62 { return j }
            j += 1
        }
        return n
    }

    while i < n {
        if !php {
            var j = i
            var found = false
            while j + 1 < n { if b[j] == 60 && b[j + 1] == 63 { found = true; break }; j += 1 }
            if !found { break }
            i = j + 2
            if i + 2 < n + 0, (b[i] | 0x20) == 112, (b[i + 1] | 0x20) == 104, (b[i + 2] | 0x20) == 112 { i += 3 }
            else if i < n, b[i] == 61 { i += 1 }
            php = true
            continue
        }
        let c = b[i]
        if c <= 32 { i += 1; continue }
        switch c {
        case 35: // #
            if all && i + 1 < n && b[i + 1] == 91 {
                toks.append(PTok(kind: TK.attribute, s: Int32(i), e: Int32(i + 2))); i += 2
            } else if i + 1 < n && b[i + 1] == 91 { // attribute #[ ... ]
                var d = 0
                var j = i + 1
                while j < n {
                    let x = b[j]
                    if x == 39 || x == 34 { j = skipQuoted(j, x); continue }
                    if x == 91 { d += 1 } else if x == 93 { d -= 1; if d == 0 { j += 1; break } }
                    j += 1
                }
                i = j
            } else { i = skipLineComment(i) }
        case 47: // /
            if i + 1 < n && b[i + 1] == 47 { i = skipLineComment(i) }
            else if i + 1 < n && b[i + 1] == 42 {
                var j = i + 2
                while j + 1 < n && !(b[j] == 42 && b[j + 1] == 47) { j += 1 }
                let end = min(n, j + 2)
                if all { toks.append(PTok(kind: TK.comment, s: Int32(i), e: Int32(end))) }
                i = end
            } else { toks.append(PTok(kind: TK.punct, s: Int32(i), e: Int32(i + 1))); i += 1 }
        case 39, 34, 96:
            let e = skipQuoted(i, c)
            toks.append(PTok(kind: TK.string, s: Int32(i), e: Int32(e)))
            i = e
        case 60: // <
            if i + 2 < n && b[i + 1] == 60 && b[i + 2] == 60 {
                var j = i + 3
                while j < n && (b[j] == 32 || b[j] == 9) { j += 1 }
                var quote: UInt8 = 0
                if j < n && (b[j] == 39 || b[j] == 34) { quote = b[j]; j += 1 }
                let idStart = j
                while j < n && isWordChar(b[j]) { j += 1 }
                let id = Array(b[idStart..<j])
                if id.isEmpty { toks.append(PTok(kind: TK.punct, s: Int32(i), e: Int32(i + 1))); i += 1; break }
                if quote != 0, j < n { j += 1 }
                while j < n && b[j] != 10 { j += 1 }
                var ls = j + 1
                var end = n
                while ls < n {
                    var k = ls
                    while k < n && (b[k] == 32 || b[k] == 9) { k += 1 }
                    if k + id.count <= n && Array(b[k..<(k + id.count)]) == id && (k + id.count == n || !isWordChar(b[k + id.count])) {
                        end = k + id.count
                        break
                    }
                    while k < n && b[k] != 10 { k += 1 }
                    ls = k + 1
                }
                toks.append(PTok(kind: TK.string, s: Int32(i), e: Int32(end)))
                i = end
            } else { toks.append(PTok(kind: TK.punct, s: Int32(i), e: Int32(i + 1))); i += 1 }
        case 48...57:
            var j = i + 1
            while j < n && (isWordChar(b[j]) || (b[j] == 46 && j + 1 < n && b[j + 1] >= 48 && b[j + 1] <= 57)) { j += 1 }
            toks.append(PTok(kind: TK.number, s: Int32(i), e: Int32(j)))
            i = j
        case 36: // $
            if i + 1 < n && isWordChar(b[i + 1]) && !(b[i + 1] >= 48 && b[i + 1] <= 57) {
                var j = i + 2
                while j < n && isWordChar(b[j]) { j += 1 }
                toks.append(PTok(kind: TK.variable, s: Int32(i), e: Int32(j)))
                i = j
            } else { toks.append(PTok(kind: TK.punct, s: Int32(i), e: Int32(i + 1))); i += 1 }
        case 58: // :
            if i + 1 < n && b[i + 1] == 58 { toks.append(PTok(kind: TK.dcolon, s: Int32(i), e: Int32(i + 2))); i += 2 }
            else { toks.append(PTok(kind: TK.punct, s: Int32(i), e: Int32(i + 1))); i += 1 }
        case 45: // -
            if i + 1 < n && b[i + 1] == 62 { toks.append(PTok(kind: TK.arrow, s: Int32(i), e: Int32(i + 2))); i += 2 }
            else { toks.append(PTok(kind: TK.punct, s: Int32(i), e: Int32(i + 1))); i += 1 }
        case 63: // ?
            if i + 1 < n && b[i + 1] == 62 {
                toks.append(PTok(kind: TK.close, s: Int32(i), e: Int32(i + 2)))
                i += 2
                if i < n && b[i] == 10 { i += 1 }
                php = false
            } else if i + 2 < n && b[i + 1] == 45 && b[i + 2] == 62 {
                toks.append(PTok(kind: TK.arrow, s: Int32(i), e: Int32(i + 3))); i += 3
            } else { toks.append(PTok(kind: TK.punct, s: Int32(i), e: Int32(i + 1))); i += 1 }
        default:
            if isIdentStart(c) {
                var j = i + 1
                while j < n && isIdentChar(b[j]) { j += 1 }
                toks.append(PTok(kind: TK.ident, s: Int32(i), e: Int32(j)))
                i = j
            } else {
                toks.append(PTok(kind: TK.punct, s: Int32(i), e: Int32(i + 1)))
                i += 1
            }
        }
    }
    return toks
}

// MARK: - Parser

public enum PHPSymbolExtractor {
    public static func extract(source: String, path: String) -> PHPFileSymbols {
        let bytes = Array(source.utf8)
        let p = PHPParser(bytes: bytes)
        return p.run()
    }
}

final class PHPParser {
    struct Cls { var fqn: String; var bodyDepth: Int; var index: Int; var isEnum: Bool }

    let b: [UInt8]
    let toks: [PTok]
    var lineStarts: [Int] = [0]
    var ns: String?
    var firstNS: String?
    var uses: [String: String] = [:]
    var usesLower: [String: String] = [:]
    var fnUses: [String: String] = [:]
    var constUses: [String: String] = [:]
    var symbols: [PHPSymbolRecord] = []
    var classStack: [Cls] = []
    var depth = 0
    var i = 0
    var vis: String?
    var isStatic = false

    init(bytes: [UInt8]) {
        b = bytes
        toks = tokenizePHP(bytes)
        for (k, c) in bytes.enumerated() where c == 10 { lineStarts.append(k + 1) }
    }

    func text(_ t: PTok) -> String { String(decoding: b[Int(t.s)..<Int(t.e)], as: UTF8.self) }
    func word(_ t: PTok) -> String {
        let len = Int(t.e - t.s)
        if len > 10 { return "" }
        var s = String(decoding: b[Int(t.s)..<Int(t.e)], as: UTF8.self)
        s = s.lowercased()
        return s
    }
    func isPunct(_ idx: Int, _ ch: UInt8) -> Bool {
        idx < toks.count && toks[idx].kind == TK.punct && b[Int(toks[idx].s)] == ch
    }
    func isSemi(_ idx: Int) -> Bool { idx < toks.count && (isPunct(idx, 59) || toks[idx].kind == TK.close) }
    func resolve(_ name: String) -> String { resolvePHPName(name, namespace: ns, usesLower: usesLower) }

    func lineCol(_ off: Int) -> (Int, Int) {
        var lo = 0, hi = lineStarts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if lineStarts[mid] <= off { lo = mid } else { hi = mid - 1 }
        }
        var col = 0
        var k = lineStarts[lo]
        while k < off {
            let c = b[k]
            if c & 0xC0 != 0x80 { col += c >= 0xF0 ? 2 : 1 }
            k += 1
        }
        return (lo, col)
    }

    @discardableResult
    func add(name: String, qualified: String, kind: SymbolInfo.Kind, at tok: PTok, nameOffset: Int = 0,
             container: String? = nil, vis: String? = nil, isStatic: Bool = false,
             parent: String? = nil, interfaces: [String] = []) -> Int {
        let (l, c) = lineCol(Int(tok.s) + nameOffset)
        symbols.append(PHPSymbolRecord(name: name, qualifiedName: qualified, kind: kind, line: l, column: c, endLine: l,
                                       container: container, visibility: vis, isStatic: isStatic,
                                       parent: parent, interfaces: interfaces, traits: []))
        return symbols.count - 1
    }

    func skipBalanced(_ idx: Int) -> Int {
        var d = 0
        var j = idx
        while j < toks.count {
            let tk = toks[j]
            if tk.kind == TK.punct {
                let c = b[Int(tk.s)]
                if c == 123 { d += 1 } else if c == 125 { d -= 1; if d == 0 { return j + 1 } }
            }
            j += 1
        }
        return toks.count
    }

    func matchParen(_ idx: Int) -> Int {
        var d = 0
        var j = idx
        while j < toks.count {
            let tk = toks[j]
            if tk.kind == TK.punct {
                let c = b[Int(tk.s)]
                if c == 40 { d += 1 } else if c == 41 { d -= 1; if d == 0 { return j } }
            }
            j += 1
        }
        return toks.count - 1
    }

    func run() -> PHPFileSymbols {
        let n = toks.count
        while i < n {
            let t = toks[i]
            switch t.kind {
            case TK.punct:
                let c = b[Int(t.s)]
                if c == 123 { depth += 1; vis = nil; isStatic = false }
                else if c == 125 {
                    depth -= 1
                    if let cl = classStack.last, depth < cl.bodyDepth {
                        symbols[cl.index].endLine = lineCol(Int(t.s)).0
                        classStack.removeLast()
                    }
                    vis = nil; isStatic = false
                } else if c == 59 { vis = nil; isStatic = false }
                i += 1
            case TK.close:
                vis = nil; isStatic = false; i += 1
            case TK.variable:
                if let cl = classStack.last, depth == cl.bodyDepth {
                    let nm = String(text(t).dropFirst())
                    add(name: nm, qualified: cl.fqn + "::$" + nm, kind: .property, at: t, nameOffset: 1,
                        container: cl.fqn, vis: vis ?? "public", isStatic: isStatic)
                }
                i += 1
            case TK.ident:
                handleIdent(t)
            default:
                i += 1
            }
        }
        return PHPFileSymbols(namespace: firstNS, uses: uses, functionUses: fnUses, constUses: constUses, symbols: symbols)
    }

    func handleIdent(_ t: PTok) {
        if i > 0 {
            let pk = toks[i - 1].kind
            if pk == TK.dcolon || pk == TK.arrow { i += 1; return }
        }
        let w = word(t)
        switch w {
        case "namespace":
            let j = i + 1
            if j < toks.count, toks[j].kind == TK.ident {
                let name = text(toks[j])
                ns = name
                if firstNS == nil { firstNS = name }
                i = j + 1
            } else { ns = nil; i += 1 }
        case "use": handleUse()
        case "class", "interface", "trait", "enum": handleType(t, w)
        case "function": handleFunction()
        case "const": handleConst()
        case "case":
            if let cl = classStack.last, cl.isEnum, depth == cl.bodyDepth, i + 1 < toks.count, toks[i + 1].kind == TK.ident {
                let nt = toks[i + 1]
                let nm = text(nt)
                add(name: nm, qualified: cl.fqn + "::" + nm, kind: .constant, at: nt, container: cl.fqn, vis: "public")
                i += 2
            } else { i += 1 }
        case "define":
            if classStack.isEmpty, isPunct(i + 1, 40), i + 2 < toks.count, toks[i + 2].kind == TK.string {
                let st = toks[i + 2]
                if st.e - st.s > 2 {
                    let nm = String(decoding: b[(Int(st.s) + 1)..<(Int(st.e) - 1)], as: UTF8.self)
                    add(name: nm, qualified: nm, kind: .constant, at: st, nameOffset: 1)
                }
            }
            i += 1
        case "public", "protected", "private": vis = w; i += 1
        case "static": isStatic = true; i += 1
        default: i += 1
        }
    }

    func addImport(_ fqnIn: String, _ alias: String?, _ mode: Int) {
        var fqn = fqnIn
        if fqn.hasPrefix("\\") { fqn.removeFirst() }
        while fqn.hasSuffix("\\") { fqn.removeLast() }
        let a = alias ?? String(fqn.split(separator: "\\").last ?? Substring(fqn))
        switch mode {
        case 1: fnUses[a] = fqn
        case 2: constUses[a] = fqn
        default: uses[a] = fqn; usesLower[a.lowercased()] = fqn
        }
    }

    func handleUse() {
        let n = toks.count
        if isPunct(i + 1, 40) { i += 1; return }
        if let cl = classStack.last {
            guard depth == cl.bodyDepth else { i += 1; return }
            var j = i + 1
            var names: [String] = []
            while j < n {
                if isSemi(j) { j += 1; break }
                if isPunct(j, 123) { j = skipBalanced(j); break }
                if toks[j].kind == TK.ident { names.append(resolve(text(toks[j]))) }
                j += 1
            }
            symbols[cl.index].traits.append(contentsOf: names)
            i = j
            return
        }
        var j = i + 1
        var mode = 0
        if j < n, toks[j].kind == TK.ident {
            let ww = word(toks[j])
            if ww == "function" { mode = 1; j += 1 } else if ww == "const" { mode = 2; j += 1 }
        }
        while j < n, toks[j].kind == TK.ident {
            let name = text(toks[j])
            j += 1
            if isPunct(j, 123) {
                j += 1
                while j < n {
                    if isPunct(j, 125) { j += 1; break }
                    if toks[j].kind == TK.ident {
                        var emode = mode
                        var nm = text(toks[j])
                        let ww = word(toks[j])
                        if (ww == "function" || ww == "const"), j + 1 < n, toks[j + 1].kind == TK.ident, word(toks[j + 1]) != "as" {
                            emode = ww == "function" ? 1 : 2
                            j += 1
                            nm = text(toks[j])
                        }
                        j += 1
                        var alias: String?
                        if j + 1 < n, toks[j].kind == TK.ident, word(toks[j]) == "as", toks[j + 1].kind == TK.ident {
                            alias = text(toks[j + 1]); j += 2
                        }
                        addImport(name + nm, alias, emode)
                    } else { j += 1 }
                }
            } else {
                var alias: String?
                if j + 1 < n, toks[j].kind == TK.ident, word(toks[j]) == "as", toks[j + 1].kind == TK.ident {
                    alias = text(toks[j + 1]); j += 2
                }
                addImport(name, alias, mode)
            }
            if isPunct(j, 44) { j += 1; continue }
            break
        }
        while j < n && !isSemi(j) { j += 1 }
        i = j + 1
    }

    func handleType(_ t: PTok, _ w: String) {
        let n = toks.count
        if w == "class", i > 0, toks[i - 1].kind == TK.ident, word(toks[i - 1]) == "new" {
            // anonymous class: skip its whole body
            var j = i + 1
            while j < n, !isPunct(j, 123), !isSemi(j) { j += 1 }
            i = j < n && isPunct(j, 123) ? skipBalanced(j) : j + 1
            return
        }
        guard i + 1 < n, toks[i + 1].kind == TK.ident else { i += 1; return }
        if w == "enum" && isPunct(i + 2, 40) { i += 1; return }
        let nameTok = toks[i + 1]
        let name = text(nameTok)
        var fqn = name
        if let ns, !ns.isEmpty { fqn = ns + "\\" + name }
        var j = i + 2
        var mode = 0
        var parent: String?
        var ifaces: [String] = []
        while j < n {
            let tk = toks[j]
            if tk.kind == TK.punct {
                let c = b[Int(tk.s)]
                if c == 123 || c == 59 { break }
            }
            if tk.kind == TK.ident {
                let ww = word(tk)
                if ww == "extends" { mode = 1 }
                else if ww == "implements" { mode = 2 }
                else if mode != 0 {
                    let r = resolve(text(tk))
                    if mode == 1 && w != "interface" && parent == nil { parent = r } else { ifaces.append(r) }
                }
            }
            j += 1
        }
        let kind: SymbolInfo.Kind = w == "class" ? .class : w == "interface" ? .interface : w == "trait" ? .trait : .enum
        let idx = add(name: name, qualified: fqn, kind: kind, at: nameTok, parent: parent, interfaces: ifaces)
        if j < n, isPunct(j, 123) {
            classStack.append(Cls(fqn: fqn, bodyDepth: depth + 1, index: idx, isEnum: w == "enum"))
            depth += 1
            i = j + 1
        } else { i = j }
        vis = nil; isStatic = false
    }

    func handleFunction() {
        let n = toks.count
        var j = i + 1
        if isPunct(j, 38) { j += 1 }
        guard j < n, toks[j].kind == TK.ident else { i += 1; return }
        let cl = classStack.last
        if let cl, depth != cl.bodyDepth { i += 1; return }
        let nameTok = toks[j]
        let name = text(nameTok)
        if let cl {
            add(name: name, qualified: cl.fqn + "::" + name, kind: .method, at: nameTok, container: cl.fqn,
                vis: vis ?? "public", isStatic: isStatic)
        } else {
            var q = name
            if let ns, !ns.isEmpty { q = ns + "\\" + name }
            add(name: name, qualified: q, kind: .function, at: nameTok)
        }
        j += 1
        guard isPunct(j, 40) else { i = j; vis = nil; isStatic = false; return }
        let pk = matchParen(j)
        if let cl, name.lowercased() == "__construct" {
            var k = j + 1
            var pd = 0
            var promoted = false
            var pvis: String?
            while k < pk {
                let tk = toks[k]
                switch tk.kind {
                case TK.ident:
                    if pd == 0 {
                        let ww = word(tk)
                        if ww == "public" || ww == "protected" || ww == "private" { promoted = true; pvis = ww }
                        else if ww == "readonly" { promoted = true; if pvis == nil { pvis = "public" } }
                    }
                case TK.variable:
                    if pd == 0 && promoted {
                        let nm = String(text(tk).dropFirst())
                        add(name: nm, qualified: cl.fqn + "::$" + nm, kind: .property, at: tk, nameOffset: 1,
                            container: cl.fqn, vis: pvis ?? "public")
                    }
                case TK.punct:
                    let c = b[Int(tk.s)]
                    if c == 40 || c == 91 || c == 123 { pd += 1 }
                    else if c == 41 || c == 93 || c == 125 { pd -= 1 }
                    else if c == 44 && pd == 0 { promoted = false; pvis = nil }
                default: break
                }
                k += 1
            }
        }
        var m = pk + 1
        i = n
        while m < n {
            if toks[m].kind == TK.punct {
                let c = b[Int(toks[m].s)]
                if c == 123 { i = skipBalanced(m); break }
                if c == 59 { i = m + 1; break }
            }
            m += 1
        }
        vis = nil; isStatic = false
    }

    func handleConst() {
        let n = toks.count
        let cl = classStack.last
        if let cl, depth != cl.bodyDepth { i += 1; return }
        var j = i + 1
        var nest = 0
        while j < n {
            let tk = toks[j]
            if tk.kind == TK.punct {
                let c = b[Int(tk.s)]
                if c == 40 || c == 91 || c == 123 { nest += 1 }
                else if c == 41 || c == 93 || c == 125 { nest -= 1; if nest < 0 { break } }
                else if c == 59 && nest == 0 { break }
            } else if tk.kind == TK.close { break }
            else if tk.kind == TK.ident, nest == 0, isPunct(j + 1, 61), !isPunct(j + 2, 62) {
                let nm = text(tk)
                if let cl {
                    add(name: nm, qualified: cl.fqn + "::" + nm, kind: .constant, at: tk, container: cl.fqn, vis: vis ?? "public", isStatic: true)
                } else {
                    var q = nm
                    if let ns, !ns.isEmpty { q = ns + "\\" + nm }
                    add(name: nm, qualified: q, kind: .constant, at: tk)
                }
            }
            j += 1
        }
        i = j + 1
        vis = nil; isStatic = false
    }
}
