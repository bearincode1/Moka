import Foundation

struct DiffHunk: Equatable {
    var oldStart: Int, oldCount: Int, newStart: Int, newCount: Int
}

enum DiffRowKind: Equatable { case same, added, removed, modified, filler }

struct DiffRow: Equatable {
    var left: DiffRowKind
    var leftLine: Int?     // zero-based line in old text
    var right: DiffRowKind
    var rightLine: Int?
}

/// Line diff used by the side-by-side window: hunks plus padded, aligned rows.
enum DiffAligner {
    static func hunks(old a: [String], new b: [String]) -> [DiffHunk] {
        var pre = 0
        while pre < a.count && pre < b.count && a[pre] == b[pre] { pre += 1 }
        var suf = 0
        while suf < a.count - pre && suf < b.count - pre && a[a.count - 1 - suf] == b[b.count - 1 - suf] { suf += 1 }
        let ma = Array(a[pre..<(a.count - suf)]), mb = Array(b[pre..<(b.count - suf)])
        if ma.isEmpty && mb.isEmpty { return [] }
        let n = ma.count, m = mb.count
        if n == 0 || m == 0 || n * m > 4_000_000 {
            return [DiffHunk(oldStart: pre, oldCount: n, newStart: pre, newCount: m)]
        }
        let w = m + 1
        var L = [Int32](repeating: 0, count: (n + 1) * w)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                L[i * w + j] = ma[i] == mb[j] ? L[(i + 1) * w + j + 1] + 1 : max(L[(i + 1) * w + j], L[i * w + j + 1])
            }
        }
        var result: [DiffHunk] = []
        var cur: DiffHunk?
        func flush() { if let c = cur { result.append(c); cur = nil } }
        var i = 0, j = 0
        while i < n || j < m {
            if i < n && j < m && ma[i] == mb[j] { flush(); i += 1; j += 1; continue }
            if cur == nil { cur = DiffHunk(oldStart: pre + i, oldCount: 0, newStart: pre + j, newCount: 0) }
            if j >= m || (i < n && L[(i + 1) * w + j] >= L[i * w + j + 1]) { cur!.oldCount += 1; i += 1 }
            else { cur!.newCount += 1; j += 1 }
        }
        flush()
        return result
    }

    static func rows(old a: [String], new b: [String]) -> [DiffRow] {
        var rows: [DiffRow] = []
        var i = 0, j = 0
        for h in hunks(old: a, new: b) {
            while i < h.oldStart && j < h.newStart { rows.append(DiffRow(left: .same, leftLine: i, right: .same, rightLine: j)); i += 1; j += 1 }
            let common = min(h.oldCount, h.newCount)
            for k in 0..<common { rows.append(DiffRow(left: .modified, leftLine: i + k, right: .modified, rightLine: j + k)) }
            if h.oldCount > common {
                for k in common..<h.oldCount { rows.append(DiffRow(left: .removed, leftLine: i + k, right: .filler, rightLine: nil)) }
            }
            if h.newCount > common {
                for k in common..<h.newCount { rows.append(DiffRow(left: .filler, leftLine: nil, right: .added, rightLine: j + k)) }
            }
            i += h.oldCount; j += h.newCount
        }
        while i < a.count && j < b.count { rows.append(DiffRow(left: .same, leftLine: i, right: .same, rightLine: j)); i += 1; j += 1 }
        return rows
    }

    static func splitLines(_ s: String) -> [String] {
        if s.isEmpty { return [] }
        var parts = s.components(separatedBy: "\n")
        if parts.last == "" { parts.removeLast() }
        return parts
    }
}

/// One displayed line of a diff pane: its text, how it changed, its zero-based numbers in the old and new file and,
/// for a changed line that has a counterpart, the UTF-16 range of the words that differ.
struct DiffLine: Equatable {
    var text: String
    var kind: DiffRowKind
    var old: Int?
    var new: Int?
    var inline: Range<Int>? = nil
}

/// What a diff viewer shows: the left (or only, when unified) pane, the right pane, and the change blocks as line ranges
/// into `left` (side by side, both panes have the same rows).
struct DiffLayout: Equatable {
    var left: [DiffLine] = []
    var right: [DiffLine] = []
    var hunks: [Range<Int>] = []
}

extension DiffAligner {
    /// The differing middle of two lines (common prefix and suffix removed), as UTF-16 ranges; nil when a side has
    /// nothing of its own, or when nothing at all is shared (the whole line is already tinted).
    static func inlineRanges(_ a: String, _ b: String) -> (Range<Int>?, Range<Int>?) {
        let x = Array(a.utf16), y = Array(b.utf16)
        var p = 0
        while p < x.count && p < y.count && x[p] == y[p] { p += 1 }
        var s = 0
        while s < x.count - p && s < y.count - p && x[x.count - 1 - s] == y[y.count - 1 - s] { s += 1 }
        // Whole words: a change inside a word marks the word.
        func word(_ c: UInt16) -> Bool { c == 95 || (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c > 127 }
        func wordAt(_ z: [UInt16], _ i: Int) -> Bool { i >= 0 && i < z.count && word(z[i]) }
        while p > 0 && word(x[p - 1]) && (wordAt(x, p) || wordAt(y, p)) { p -= 1 }
        while s > 0 && word(x[x.count - s]) && (wordAt(x, x.count - s - 1) && x.count - s - 1 >= p || wordAt(y, y.count - s - 1) && y.count - s - 1 >= p) { s -= 1 }
        if p == 0 && s == 0 { return (nil, nil) }
        let l = p..<(x.count - s), r = p..<(y.count - s)
        return (l.isEmpty ? nil : l, r.isEmpty ? nil : r)
    }

    static func sideBySide(old a: [String], new b: [String]) -> DiffLayout {
        var out = DiffLayout()
        var start: Int?
        for (i, r) in rows(old: a, new: b).enumerated() {
            var left = DiffLine(text: r.leftLine.map { a[$0] } ?? "", kind: r.left, old: r.leftLine, new: nil)
            var right = DiffLine(text: r.rightLine.map { b[$0] } ?? "", kind: r.right, old: nil, new: r.rightLine)
            if r.left == .modified { (left.inline, right.inline) = inlineRanges(left.text, right.text) }
            out.left.append(left); out.right.append(right)
            let changed = !(r.left == .same && r.right == .same)
            if changed && start == nil { start = i }
            if !changed, let s = start { out.hunks.append(s..<i); start = nil }
        }
        if let s = start { out.hunks.append(s..<out.left.count) }
        return out
    }

    /// The whole file once: unchanged lines with both numbers, each change block as its removed lines then its added lines.
    static func unified(old a: [String], new b: [String]) -> DiffLayout {
        var out = DiffLayout()
        var i = 0, j = 0
        func same(until oldEnd: Int) {
            while i < oldEnd && j < b.count { out.left.append(DiffLine(text: a[i], kind: .same, old: i, new: j)); i += 1; j += 1 }
        }
        for h in hunks(old: a, new: b) {
            same(until: h.oldStart)
            let start = out.left.count
            let common = min(h.oldCount, h.newCount)
            var inline: [(Range<Int>?, Range<Int>?)] = []
            for k in 0..<common { inline.append(inlineRanges(a[h.oldStart + k], b[h.newStart + k])) }
            for k in 0..<h.oldCount {
                out.left.append(DiffLine(text: a[h.oldStart + k], kind: .removed, old: h.oldStart + k, new: nil, inline: k < common ? inline[k].0 : nil))
            }
            for k in 0..<h.newCount {
                out.left.append(DiffLine(text: b[h.newStart + k], kind: .added, old: nil, new: h.newStart + k, inline: k < common ? inline[k].1 : nil))
            }
            out.hunks.append(start..<out.left.count)
            i = h.oldStart + h.oldCount; j = h.newStart + h.newCount
        }
        same(until: a.count)
        return out
    }
}
