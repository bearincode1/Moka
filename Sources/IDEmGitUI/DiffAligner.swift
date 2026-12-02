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
