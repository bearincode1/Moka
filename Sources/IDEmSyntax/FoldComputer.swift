import Foundation
import IDEmCore

/// A foldable region. `start..<end` is the UTF-16 range that gets hidden (replaced by `placeholder`).
public struct FoldRegion: Equatable, Sendable {
    public var start: Int
    public var end: Int
    public var startLine: Int
    public var endLine: Int
    public var placeholder: String
    public init(start: Int, end: Int, startLine: Int, endLine: Int, placeholder: String) {
        self.start = start; self.end = end; self.startLine = startLine; self.endLine = endLine; self.placeholder = placeholder
    }
}

public enum FoldComputer {
    /// Computes foldable regions from brace pairs, block comments and PHP `use` groups.
    /// `tokens` (sorted) are used so that braces inside strings/comments are ignored.
    /// Regions are sorted by start; at most one region per start line (the innermost one).
    public static func regions(text: NSString, tokens: [Token], lineStarts: [Int], language: Language) -> [FoldRegion] {
        let n = text.length
        if n == 0 { return [] }
        var buf = [UInt16](repeating: 0, count: n)
        text.getCharacters(&buf, range: NSRange(location: 0, length: n))

        func line(_ off: Int) -> Int {
            var lo = 0, hi = lineStarts.count - 1
            while lo < hi {
                let mid = (lo + hi + 1) >> 1
                if lineStarts[mid] <= off { lo = mid } else { hi = mid - 1 }
            }
            return lo
        }

        var out: [FoldRegion] = []
        var stack: [(c: UInt16, off: Int)] = []
        var ti = 0
        var i = 0
        let hasBraces = language != .markdown && language != .plain
        while i < n {
            let c = buf[i]
            if c != 123 && c != 125 && c != 91 && c != 93 && c != 40 && c != 41 && c != 47 { i += 1; continue }
            while ti < tokens.count, NSMaxRange(tokens[ti].range) <= i { ti += 1 }
            var kind: TokenKind? = nil
            if ti < tokens.count, tokens[ti].range.location <= i { kind = tokens[ti].kind }
            if let k = kind, k == .string || k == .comment || k == .escape {
                if k == .comment && c == 47 && i + 1 < n && buf[i + 1] == 42 && tokens[ti].range.location == i {
                    // block comment start: find the end
                    var e = i + 2
                    var found = -1
                    while e + 1 < n { if buf[e] == 42 && buf[e + 1] == 47 { found = e + 2; break }; e += 1 }
                    if found > 0 {
                        let l0 = line(i), l1 = line(found - 1)
                        if l1 > l0 {
                            let doc = i + 2 < n && buf[i + 2] == 42
                            out.append(FoldRegion(start: i, end: found, startLine: l0, endLine: l1, placeholder: doc ? "/**…*/" : "/*…*/"))
                        }
                        i = found
                        continue
                    }
                }
                i += 1
                continue
            }
            guard hasBraces else { i += 1; continue }
            switch c {
            case 123, 91, 40: stack.append((c, i))
            case 125, 93, 41:
                let open: UInt16 = c == 125 ? 123 : (c == 93 ? 91 : 40)
                if let idx = stack.lastIndex(where: { $0.c == open }) {
                    let o = stack[idx].off
                    stack.removeSubrange(idx...)
                    let l0 = line(o), l1 = line(i)
                    if l1 > l0 {
                        let ph = c == 125 ? "{…}" : (c == 93 ? "[…]" : "(…)")
                        out.append(FoldRegion(start: o, end: i + 1, startLine: l0, endLine: l1, placeholder: ph))
                    }
                }
            default: break
            }
            i += 1
        }

        if language == .php || language == .blade { out.append(contentsOf: useGroups(buf: buf, tokens: tokens, lineStarts: lineStarts)) }

        // one region per start line: keep the innermost (largest start)
        out.sort { $0.start != $1.start ? $0.start < $1.start : $0.end > $1.end }
        var result: [FoldRegion] = []
        for r in out {
            if let last = result.last, last.startLine == r.startLine { result[result.count - 1] = r } else { result.append(r) }
        }
        return result
    }

    private static func useGroups(buf: [UInt16], tokens: [Token], lineStarts: [Int]) -> [FoldRegion] {
        let n = buf.count
        var res: [FoldRegion] = []
        var groupStart = -1, groupFirstLine = -1, groupEnd = 0, groupLastLine = -1

        func flush() {
            if groupStart >= 0 && groupLastLine > groupFirstLine {
                res.append(FoldRegion(start: groupStart, end: groupEnd, startLine: groupFirstLine, endLine: groupLastLine, placeholder: "use …"))
            }
            groupStart = -1
        }
        func isKeyword(_ off: Int) -> Bool {
            var lo = 0, hi = tokens.count - 1
            while lo <= hi {
                let mid = (lo + hi) / 2
                let r = tokens[mid].range
                if NSMaxRange(r) <= off { lo = mid + 1 } else if r.location > off { hi = mid - 1 } else { return tokens[mid].kind == .keyword }
            }
            return false
        }
        for (k, ls) in lineStarts.enumerated() {
            let le = k + 1 < lineStarts.count ? lineStarts[k + 1] - 1 : n
            var s = ls
            while s < le, buf[s] == 32 || buf[s] == 9 { s += 1 }
            var e = le
            while e > s, buf[e - 1] == 32 || buf[e - 1] == 9 || buf[e - 1] == 13 { e -= 1 }
            let isUse = e - s > 5 && buf[s] == 117 && buf[s + 1] == 115 && buf[s + 2] == 101 && buf[s + 3] == 32 && buf[e - 1] == 59 && isKeyword(s)
            if isUse {
                if groupStart < 0 { groupStart = s; groupFirstLine = k }
                groupEnd = e; groupLastLine = k
            } else if e > s || groupStart >= 0 {
                if !(e == s) { flush() } else { /* blank line ends the group */ flush() }
            }
        }
        flush()
        return res
    }
}
