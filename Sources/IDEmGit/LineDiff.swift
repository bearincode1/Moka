import Foundation

extension GitRepository {
    /// Line changes of `new` relative to `old` (nil old => whole file added).
    public static func lineChanges(old: String?, new: String) -> [LineChange] {
        let b = splitLines(new)
        guard let old else { return b.isEmpty ? [] : [LineChange(line: 0, count: b.count, kind: .added)] }
        let a = splitLines(old)
        return diffLines(a, b)
    }

    static func splitLines(_ s: String) -> [Substring] {
        if s.isEmpty { return [] }
        var parts = s.split(separator: "\n", omittingEmptySubsequences: false)
        if parts.last == "" { parts.removeLast() }
        return parts
    }

    static func diffLines(_ a0: [Substring], _ b0: [Substring]) -> [LineChange] {
        var ids: [Substring: Int] = [:]
        ids.reserveCapacity(a0.count + b0.count)
        func id(_ s: Substring) -> Int {
            if let i = ids[s] { return i }
            let i = ids.count; ids[s] = i; return i
        }
        let a = a0.map(id), b = b0.map(id)
        // Trim common prefix / suffix.
        var pre = 0
        while pre < a.count && pre < b.count && a[pre] == b[pre] { pre += 1 }
        var suf = 0
        while suf < a.count - pre && suf < b.count - pre && a[a.count - 1 - suf] == b[b.count - 1 - suf] { suf += 1 }
        let ma = Array(a[pre..<(a.count - suf)]), mb = Array(b[pre..<(b.count - suf)])
        if ma.isEmpty && mb.isEmpty { return [] }

        let (del, ins) = myers(ma, mb)
        var result: [LineChange] = []
        var i = 0, j = 0
        while i < ma.count || j < mb.count {
            let isDel = i < ma.count && del[i]
            let isIns = j < mb.count && ins[j]
            if !isDel && !isIns { i += 1; j += 1; continue }
            let startJ = j
            var dels = 0, adds = 0
            while i < ma.count && del[i] { dels += 1; i += 1 }
            while j < mb.count && ins[j] { adds += 1; j += 1 }
            let line = pre + startJ
            if adds == 0 { result.append(LineChange(line: line, count: 0, kind: .deleted)) }
            else if dels == 0 { result.append(LineChange(line: line, count: adds, kind: .added)) }
            else { result.append(LineChange(line: line, count: adds, kind: .modified)) }
        }
        return result
    }

    /// Returns per-line flags: deleted lines of `a`, inserted lines of `b`.
    private static func myers(_ a: [Int], _ b: [Int]) -> ([Bool], [Bool]) {
        let n = a.count, m = b.count
        var del = [Bool](repeating: false, count: n)
        var ins = [Bool](repeating: false, count: m)
        if n == 0 { return (del, [Bool](repeating: true, count: m)) }
        if m == 0 { return ([Bool](repeating: true, count: n), ins) }
        let maxD = n + m
        let limit = min(maxD, 4000)
        let off = maxD + 1
        var v = [Int](repeating: 0, count: 2 * maxD + 3)
        var trace: [[Int]] = []
        var found = -1
        search: for d in 0...limit {
            // snapshot of v for k in -(d+1)...(d+1), indexed by k + d + 1
            trace.append(Array(v[(off - d - 1)...(off + d + 1)]))
            var k = -d
            while k <= d {
                var x: Int
                if k == -d || (k != d && v[off + k - 1] < v[off + k + 1]) { x = v[off + k + 1] } else { x = v[off + k - 1] + 1 }
                var y = x - k
                while x < n && y < m && a[x] == b[y] { x += 1; y += 1 }
                v[off + k] = x
                if x >= n && y >= m { found = d; break search }
                k += 2
            }
        }
        if found < 0 { // too different: treat the whole region as replaced
            return ([Bool](repeating: true, count: n), [Bool](repeating: true, count: m))
        }
        var x = n, y = m
        var d = found
        while d > 0 {
            let snap = trace[d]
            func vv(_ k: Int) -> Int { snap[k + d + 1] }
            let k = x - y
            let prevK: Int
            if k == -d || (k != d && vv(k - 1) < vv(k + 1)) { prevK = k + 1 } else { prevK = k - 1 }
            let prevX = vv(prevK)
            let prevY = prevX - prevK
            if prevK == k + 1 { // insertion: moved down from (prevX, prevY)
                ins[prevY] = true
            } else {
                del[prevX] = true
            }
            x = prevX; y = prevY
            d -= 1
        }
        return (del, ins)
    }
}
