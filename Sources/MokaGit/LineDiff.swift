import Foundation
import MokaCore

/// The one diff of the app: the viewers, the editor's gutter and the agents' edits all compare text here, so they agree
/// about what changed. It is Myers' shortest edit script in linear space, which needs no table of all line pairs and so
/// has no size from which a file counts as rewritten.
public enum LineDiff {
    /// A block of changed lines: what the old version has there and what the new one has. One of them may be empty.
    public struct Hunk: Equatable, Sendable {
        public var old: Range<Int>
        public var new: Range<Int>
        public init(old: Range<Int>, new: Range<Int>) { self.old = old; self.new = new }
    }

    /// Compares two versions of a file. A line changed when its text did, when its line ending did, or when it lost or
    /// got the file's last line break. When the whole file was converted to the other line ending, only the lines whose
    /// text changed count: `DiffText.ending` tells about the rest.
    /// - Parameter ignoringWhitespace: spaces, tabs and line endings make no difference anywhere in a line.
    public static func compare(old: DiffText, new: DiffText, ignoringWhitespace: Bool = false,
                               ignoringLastNewline: Bool = false) -> [Hunk] {
        let endings = !ignoringWhitespace && old.ending == new.ending
        let lastNewline = !ignoringWhitespace && !ignoringLastNewline
        func keys(_ text: DiffText) -> [LineKey] {
            text.lines.enumerated().map { i, line in
                var mark: UInt8 = endings && text.windowsLines.contains(i) ? 1 : 0
                if lastNewline, !text.endsWithNewline, i == text.lines.count - 1 { mark |= 2 }
                return LineKey(text: ignoringWhitespace ? Substring(decoding: line.utf8.filter { !isBlank($0) }, as: UTF8.self) : line, mark: mark)
            }
        }
        let a = keys(old), b = keys(new)
        return settled(hunks(old: a, new: b), old: a, new: b)
    }

    static func isBlank(_ byte: UInt8) -> Bool { byte == 32 || (9...13).contains(byte) }

    /// The blocks that differ between two sequences, in order, with something unchanged between any two of them.
    public static func hunks<T: Hashable>(old: [T], new: [T]) -> [Hunk] {
        var start = 0
        while start < old.count, start < new.count, old[start] == new[start] { start += 1 }
        var end = 0
        while end < old.count - start, end < new.count - start, old[old.count - 1 - end] == new[new.count - 1 - end] { end += 1 }

        var ids: [T: Int] = [:]
        func numbered(_ side: ArraySlice<T>) -> [Int] {
            side.map { item in
                if let id = ids[item] { return id }
                ids[item] = ids.count
                return ids.count - 1
            }
        }
        let a = numbered(old[start..<(old.count - end)]), b = numbered(new[start..<(new.count - end)])
        var inOld = [Bool](repeating: false, count: ids.count), inNew = inOld
        for id in a { inOld[id] = true }
        for id in b { inNew[id] = true }
        // What only one side has is changed whatever the rest does. Leaving it out keeps the search short.
        let keptOld = a.indices.filter { inNew[a[$0]] }, keptNew = b.indices.filter { inOld[b[$0]] }
        var search = ShortestEdit(keptOld.map { a[$0] }, keptNew.map { b[$0] })
        search.run()
        var removed = a.map { !inNew[$0] }, added = b.map { !inOld[$0] }
        for (i, line) in keptOld.enumerated() where search.removed[i] { removed[line] = true }
        for (i, line) in keptNew.enumerated() where search.added[i] { added[line] = true }

        var result: [Hunk] = []
        var i = 0, j = 0
        while i < a.count || j < b.count {
            let from = (i, j)
            while i < a.count, removed[i] { i += 1 }
            while j < b.count, added[j] { j += 1 }
            if (i, j) == from { i += 1; j += 1; continue }
            // Lines one side dropped and the other brought may alternate with nothing unchanged between them.
            while (i < a.count && removed[i]) || (j < b.count && added[j]) {
                while i < a.count, removed[i] { i += 1 }
                while j < b.count, added[j] { j += 1 }
            }
            result.append(Hunk(old: (start + from.0)..<(start + i), new: (start + from.1)..<(start + j)))
        }
        return result
    }

    // MARK: Where a block starts

    /// A block that was only added or only removed can often be drawn in several places ("}, blank, func b {" or
    /// "func b {, }, blank" is the same edit). Puts it where a reader would: at the indentation of its surroundings and
    /// between blank lines, rather than starting with the end of the block above.
    private static func settled(_ hunks: [Hunk], old: [LineKey], new: [LineKey]) -> [Hunk] {
        var result = hunks
        for (at, hunk) in hunks.enumerated() where hunk.old.isEmpty != hunk.new.isEmpty {
            let lines = hunk.old.isEmpty ? new : old
            let block = hunk.old.isEmpty ? hunk.new : hunk.old
            func side(_ h: Hunk) -> Range<Int> { hunk.old.isEmpty ? h.new : h.old }
            // One unchanged line stays between two blocks, so that they remain two.
            let first = at == 0 ? 0 : side(result[at - 1]).upperBound + 1
            let last = at == hunks.count - 1 ? lines.count : side(hunks[at + 1]).lowerBound - 1
            var up = 0, down = 0
            while up < 200, block.lowerBound - up > first, lines[block.lowerBound - up - 1] == lines[block.upperBound - up - 1] { up += 1 }
            while down < 200, block.upperBound + down < last, lines[block.lowerBound + down] == lines[block.upperBound + down] { down += 1 }
            guard up + down > 0 else { continue }
            var best = 0, lowest = Int.max
            for shift in -up...down {
                let cost = edgeCost(block.lowerBound + shift, in: lines) + edgeCost(block.upperBound + shift, in: lines)
                if cost <= lowest { best = shift; lowest = cost }
            }
            result[at] = Hunk(old: hunk.old.lowerBound + best..<hunk.old.upperBound + best,
                              new: hunk.new.lowerBound + best..<hunk.new.upperBound + best)
        }
        return result
    }

    /// How odd it looks for a block to start or end before line `at`.
    private static func edgeCost(_ at: Int, in lines: [LineKey]) -> Int {
        guard at > 0, at < lines.count else { return -4 }
        func indent(_ line: LineKey) -> Int? {
            var columns = 0
            for byte in line.text.utf8 {
                guard isBlank(byte) else { return columns }
                columns += byte == 9 ? 4 : 1
            }
            return nil
        }
        let after = lines[at..<min(lines.count, at + 20)].lazy.compactMap(indent).first ?? 0
        let before = lines[max(0, at - 20)..<at].reversed().lazy.compactMap(indent).first ?? 0
        let blank = indent(lines[at]) == nil || indent(lines[at - 1]) == nil
        return after + (after < before ? 12 : 0) - (blank ? 4 : 0)
    }

    /// A line as it is compared: by its bytes, as git does (letters written in two ways differ), with a mark for its ending.
    private struct LineKey: Hashable {
        var text: Substring
        var mark: UInt8

        static func == (a: LineKey, b: LineKey) -> Bool {
            guard a.mark == b.mark else { return false }
            return a.text.utf8.withContiguousStorageIfAvailable { x in
                b.text.utf8.withContiguousStorageIfAvailable { y in
                    x.count == y.count && (x.count == 0 || memcmp(x.baseAddress!, y.baseAddress!, x.count) == 0)
                }
            }.flatMap { $0 } ?? a.text.utf8.elementsEqual(b.text.utf8)
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(mark)
            if text.utf8.withContiguousStorageIfAvailable({ hasher.combine(bytes: UnsafeRawBufferPointer($0)) }) == nil {
                for byte in text.utf8 { hasher.combine(byte) }
            }
        }
    }

    // MARK: The search

    /// Myers' search from both ends at once: the two meet in the middle of a shortest edit script, which splits the
    /// problem in two smaller ones. A part whose versions have too little in common is split at the furthest point
    /// reached instead: no longer the very shortest script, but never a slow one.
    private struct ShortestEdit {
        private let a: [Int], b: [Int]
        private(set) var removed: [Bool], added: [Bool]
        /// The furthest line of `a` reached on each diagonal (line of `a` minus line of `b`), from the start and from the end.
        private var ahead: [Int], behind: [Int]
        private let limit: Int

        init(_ a: [Int], _ b: [Int]) {
            self.a = a; self.b = b
            removed = [Bool](repeating: false, count: a.count)
            added = [Bool](repeating: false, count: b.count)
            ahead = [Int](repeating: 0, count: a.count + b.count + 5)
            behind = ahead
            limit = max(400, Int(Double(a.count + b.count).squareRoot()))
        }

        mutating func run() {
            var parts = [(0..<a.count, 0..<b.count)]
            while var (x, y) = parts.popLast() {
                while let i = x.first, let j = y.first, a[i] == b[j] { x.removeFirst(); y.removeFirst() }
                while let i = x.last, let j = y.last, a[i] == b[j] { x.removeLast(); y.removeLast() }
                if x.isEmpty || y.isEmpty {
                    for i in x { removed[i] = true }
                    for j in y { added[j] = true }
                    continue
                }
                let (i, j) = middle(x, y)
                guard (i, j) != (x.lowerBound, y.lowerBound), (i, j) != (x.upperBound, y.upperBound) else {
                    for i in x { removed[i] = true }
                    for j in y { added[j] = true }
                    continue
                }
                parts.append((x.lowerBound..<i, y.lowerBound..<j))
                parts.append((i..<x.upperBound, j..<y.upperBound))
            }
        }

        /// A point on a shortest edit script of this part, which starts and ends with a difference.
        private mutating func middle(_ x: Range<Int>, _ y: Range<Int>) -> (Int, Int) {
            let zero = b.count + 2
            let lowest = x.lowerBound - y.upperBound, highest = x.upperBound - y.lowerBound
            let start = x.lowerBound - y.lowerBound, end = x.upperBound - y.upperBound
            let odd = (start - end) % 2 != 0
            var aheadLow = start, aheadHigh = start, behindLow = end, behindHigh = end
            ahead[zero + start] = x.lowerBound
            behind[zero + end] = x.upperBound
            var edits = 0
            while true {
                edits += 1
                // One more edit from the start, on every other diagonal. Diagonals outside this part are not entered.
                if aheadLow > lowest { aheadLow -= 1; ahead[zero + aheadLow - 1] = -1 } else { aheadLow += 1 }
                if aheadHigh < highest { aheadHigh += 1; ahead[zero + aheadHigh + 1] = -1 } else { aheadHigh -= 1 }
                for d in stride(from: aheadHigh, through: aheadLow, by: -2) {
                    var i = max(ahead[zero + d - 1] + 1, ahead[zero + d + 1])
                    while i < x.upperBound, i - d < y.upperBound, a[i] == b[i - d] { i += 1 }
                    ahead[zero + d] = i
                    if odd, behindLow <= d, d <= behindHigh, behind[zero + d] <= i { return (i, i - d) }
                }
                if behindLow > lowest { behindLow -= 1; behind[zero + behindLow - 1] = .max } else { behindLow += 1 }
                if behindHigh < highest { behindHigh += 1; behind[zero + behindHigh + 1] = .max } else { behindHigh -= 1 }
                for d in stride(from: behindHigh, through: behindLow, by: -2) {
                    let above = behind[zero + d + 1]
                    var i = min(behind[zero + d - 1], above == .max ? .max : above - 1)
                    while i > x.lowerBound, i - d > y.lowerBound, a[i - 1] == b[i - d - 1] { i -= 1 }
                    behind[zero + d] = i
                    if !odd, aheadLow <= d, d <= aheadHigh, i <= ahead[zero + d] { return (i, i - d) }
                }
                if edits >= limit { return furthest(x, y, zero, aheadLow, aheadHigh, behindLow, behindHigh) }
            }
        }

        /// The point furthest from the corner it was reached from.
        private func furthest(_ x: Range<Int>, _ y: Range<Int>, _ zero: Int, _ aheadLow: Int, _ aheadHigh: Int,
                              _ behindLow: Int, _ behindHigh: Int) -> (Int, Int) {
            var best = (x.lowerBound, y.lowerBound), gain = 0
            for d in stride(from: aheadHigh, through: aheadLow, by: -2) {
                let i = min(ahead[zero + d], x.upperBound, y.upperBound + d)
                let done = i - x.lowerBound + i - d - y.lowerBound
                if i >= x.lowerBound, i - d >= y.lowerBound, done > gain { gain = done; best = (i, i - d) }
            }
            for d in stride(from: behindHigh, through: behindLow, by: -2) {
                let i = max(behind[zero + d], x.lowerBound, y.lowerBound + d)
                let done = x.upperBound - i + y.upperBound - (i - d)
                if i <= x.upperBound, i - d <= y.upperBound, done > gain { gain = done; best = (i, i - d) }
            }
            return best
        }
    }
}

extension GitRepository {
    /// Line changes of `new` relative to `old` (nil old => whole file added).
    public static func lineChanges(old: String?, new: String) -> [LineChange] {
        let b = DiffText(new)
        guard let old else { return b.lines.isEmpty ? [] : [LineChange(line: 0, count: b.lines.count, kind: .added)] }
        return LineDiff.compare(old: DiffText(old), new: b).map { hunk in
            LineChange(line: hunk.new.lowerBound, count: hunk.new.count,
                       kind: hunk.new.isEmpty ? .deleted : hunk.old.isEmpty ? .added : .modified)
        }
    }
}
