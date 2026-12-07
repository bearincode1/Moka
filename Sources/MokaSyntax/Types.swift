import Foundation
import MokaCore

public enum TokenKind: Sendable {
    case keyword, type, function, variable, string, number, comment, `operator`, tag, attribute, punctuation, constant, annotation, escape, heading, link, plain
}

public struct Token: Sendable, Equatable {
    public var range: NSRange
    public var kind: TokenKind
    public init(range: NSRange, kind: TokenKind) { self.range = range; self.kind = kind }
}

/// Compact per-line token, offsets relative to the line start.
struct Tok {
    var s: Int32
    var l: Int32
    var k: TokenKind
}

enum Mode: UInt8 {
    case plain, html, tag, attrDQ, attrSQ, tmplComment, js, template, css, php, phpDQ, phpSQ, heredoc, nowdoc
    case blockComment, docComment, twig, py, pyTriple, yaml, yamlBlock, md, mdFence, sh, shDQ, shSQ, sql
    case swiftCode, swiftString, swiftComment
}

/// Lexer state at a line boundary. `sub` low nibble = flavour/flags, high nibble = brace depth.
struct LState: Equatable {
    var mode: Mode
    var sub: UInt8 = 0
    var stack: UInt64 = 0
    var label: [UInt16] = []

    init(mode: Mode) { self.mode = mode }

    mutating func push() {
        stack = (stack << 16) | (UInt64(mode.rawValue &+ 1) << 8) | UInt64(sub)
    }
    mutating func pop(default d: Mode) {
        if stack == 0 { mode = d; sub = 0; return }
        let f = UInt16(truncatingIfNeeded: stack)
        stack >>= 16
        mode = Mode(rawValue: UInt8(f >> 8) &- 1) ?? d
        sub = UInt8(f & 255)
    }
    var topMode: Mode? {
        if stack == 0 { return nil }
        return Mode(rawValue: UInt8(truncatingIfNeeded: (stack >> 8) & 255) &- 1)
    }
}

/// Hash-based keyword table (no String allocation in hot loops).
struct KindTable {
    var map: [UInt64: TokenKind] = [:]
    let fold: Bool
    init(fold: Bool = false, _ groups: [(TokenKind, String)]) {
        self.fold = fold
        for (k, words) in groups {
            for w in words.split(separator: " ") {
                var h: UInt64 = 14695981039346656037
                for c in w.utf16 {
                    var x = UInt64(c)
                    if fold && x >= 65 && x <= 90 { x += 32 }
                    h = (h ^ x) &* 1099511628211
                }
                map[h] = k
            }
        }
    }
    @inline(__always)
    func lookup(_ p: UnsafePointer<UInt16>, _ s: Int, _ e: Int) -> TokenKind? {
        var h: UInt64 = 14695981039346656037
        var k = s
        while k < e {
            var x = UInt64(p[k])
            if fold && x >= 65 && x <= 90 { x += 32 }
            h = (h ^ x) &* 1099511628211
            k += 1
        }
        return map[h]
    }
}
