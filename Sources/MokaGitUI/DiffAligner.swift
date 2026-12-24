import Foundation
import MokaGit

enum DiffRowKind: Equatable, Sendable {
    case same, added, removed
    /// The empty side of a row whose other side has no counterpart.
    case filler
    /// A row that stands for hidden unchanged lines.
    case fold
}

/// One displayed line of a diff pane: its text, how it changed and its zero-based numbers in the old and new file.
struct DiffLine: Equatable, Sendable {
    var text: String
    var kind: DiffRowKind
    var old: Int?
    var new: Int?
    /// The words that differ from the line's other version, as UTF-16 ranges.
    var spans: [Range<Int>] = []
    /// Drawn after the text but not part of it: what the text itself cannot show about the line's end.
    var note: String?
    /// The lines a fold stands for.
    var hidden: LineDiff.Hunk?
}

/// What a diff viewer shows: the left (or only, when unified) pane, the right pane, and the change blocks as line ranges
/// into `left` (side by side, both panes have the same rows).
struct DiffLayout: Equatable, Sendable {
    var left: [DiffLine] = []
    var right: [DiffLine] = []
    var hunks: [Range<Int>] = []
}

/// Two versions of a file compared: the change blocks, which lines inside them are versions of each other, and the words
/// that differ in those. Holds no layout, so both viewers and every folding are made from the same comparison.
struct DiffComparison: Sendable {
    let old: DiffText, new: DiffText
    let hunks: [LineDiff.Hunk]
    /// For each block, the lines that belong together, in order.
    private let pairs: [[Pair]]
    private let oldSpans: [Int: [Range<Int>]], newSpans: [Int: [Range<Int>]]
    private let differs: Bool

    private struct Pair { var old: Int, new: Int }

    static let noNewline = "No newline at end of file"
    /// Unchanged lines that stay around a change, and the fewest worth hiding.
    static let context = 3, leastHidden = 5

    init(old oldText: String, new newText: String, ignoringWhitespace: Bool = false) {
        let old = DiffText(oldText), new = DiffText(newText)
        self.old = old; self.new = new
        differs = !oldText.utf8.elementsEqual(newText.utf8)
        hunks = differs ? LineDiff.compare(old: old, new: new, ignoringWhitespace: ignoringWhitespace) : []
        var pairs: [[Pair]] = [], oldSpans: [Int: [Range<Int>]] = [:], newSpans: [Int: [Range<Int>]] = [:]
        for hunk in hunks {
            let words = (hunk.old.map { LineWords(old.lines[$0]) }, hunk.new.map { LineWords(new.lines[$0]) })
            let found = Self.pairs(words.0, words.1)
            for pair in found {
                let spans = LineWords.differences(words.0[pair.old], words.1[pair.new], ignoringWhitespace: ignoringWhitespace)
                if !spans.old.isEmpty { oldSpans[hunk.old.lowerBound + pair.old] = spans.old }
                if !spans.new.isEmpty { newSpans[hunk.new.lowerBound + pair.new] = spans.new }
            }
            pairs.append(found.map { Pair(old: hunk.old.lowerBound + $0.old, new: hunk.new.lowerBound + $0.new) })
        }
        self.pairs = pairs; self.oldSpans = oldSpans; self.newSpans = newSpans
    }

    /// Both line endings, when the file was converted from one to the other.
    var endings: (old: DiffText.Ending, new: DiffText.Ending)? {
        guard let a = old.ending, let b = new.ending, a != b else { return nil }
        return (a, b)
    }

    /// What to say when there is no change to go to: that nothing differs, or what does although no line shows it.
    var statusWithoutChanges: String {
        guard differs, hunks.isEmpty else { return "No differences" }
        if let endings { return "Only line endings differ (\(endings.old.name) → \(endings.new.name))" }
        return "Only whitespace differs"
    }

    /// What can go into a commit by itself, for each block, in the order the lines have side by side.
    var units: [[DiffUnit]] {
        zip(hunks, pairs).map { hunk, pairs in
            var units: [DiffUnit] = [], i = hunk.old.lowerBound, j = hunk.new.lowerBound
            func loose(_ a: Int, _ b: Int) {
                units += (i..<a).map { DiffUnit(old: $0, new: nil) } + (j..<b).map { DiffUnit(old: nil, new: $0) }
            }
            for pair in pairs {
                loose(pair.old, pair.new)
                units.append(DiffUnit(old: pair.old, new: pair.new))
                i = pair.old + 1; j = pair.new + 1
            }
            loose(hunk.old.upperBound, hunk.new.upperBound)
            return units
        }
    }

    // MARK: Lines that belong together

    /// Pairs the lines of a block that look like versions of each other, keeping their order: as much shared text as
    /// possible in all, and none between lines that share less than half of theirs.
    private static func pairs(_ a: [LineWords], _ b: [LineWords]) -> [Pair] {
        guard !a.isEmpty, !b.isEmpty else { return [] }
        guard a.count * b.count <= 60_000 else {
            // Too many to try them all: a block this long is mostly one edit repeated on each line.
            return zip(a.indices, b.indices).compactMap { LineWords.shared(a[$0], b[$1]) > 0 ? Pair(old: $0, new: $1) : nil }
        }
        let width = b.count + 1
        var best = [Int](repeating: 0, count: (a.count + 1) * width)
        var shared = best
        for i in a.indices.reversed() {
            for j in b.indices.reversed() {
                let text = LineWords.shared(a[i], b[j])
                shared[i * width + j] = text
                best[i * width + j] = max(best[(i + 1) * width + j], best[i * width + j + 1],
                                          text > 0 ? text + best[(i + 1) * width + j + 1] : 0)
            }
        }
        var result: [Pair] = [], i = 0, j = 0
        while i < a.count, j < b.count {
            let text = shared[i * width + j], here = best[i * width + j]
            if text > 0, here == text + best[(i + 1) * width + j + 1] { result.append(Pair(old: i, new: j)); i += 1; j += 1 }
            else if here == best[(i + 1) * width + j] { i += 1 } else { j += 1 }
        }
        return result
    }

    // MARK: Layout

    /// The rows to show. `folding`: long unchanged parts become one row each, except those starting at the old lines in
    /// `opened`.
    func layout(_ mode: FileDiffView.Mode, folding: Bool = false, opened: Set<Int> = []) -> DiffLayout {
        var out = DiffLayout()
        func add(_ left: DiffLine, _ right: DiffLine) {
            out.left.append(left)
            if mode == .sideBySide { out.right.append(right) }
        }
        func same(_ a: Range<Int>, _ b: Range<Int>) {
            for (i, j) in zip(a, b) {
                if mode == .sideBySide { add(oldLine(i, .same), newLine(j, .same)) } else {
                    var line = newLine(j, .same)
                    line.old = i
                    add(line, line)
                }
            }
        }
        func unchanged(_ a: Range<Int>, _ b: Range<Int>, first: Bool, last: Bool) {
            let top = first ? 0 : Self.context, bottom = last ? 0 : Self.context
            guard folding, !(first && last), a.count - top - bottom >= Self.leastHidden, !opened.contains(a.lowerBound + top) else {
                return same(a, b)
            }
            let hiddenOld = a.lowerBound + top..<a.upperBound - bottom, hiddenNew = b.lowerBound + top..<b.upperBound - bottom
            same(a.lowerBound..<hiddenOld.lowerBound, b.lowerBound..<hiddenNew.lowerBound)
            var fold = DiffLine(text: "\(hiddenOld.count) unchanged lines", kind: .fold)
            fold.hidden = LineDiff.Hunk(old: hiddenOld, new: hiddenNew)
            var other = fold
            other.text = ""
            add(fold, other)
            same(hiddenOld.upperBound..<a.upperBound, hiddenNew.upperBound..<b.upperBound)
        }

        var i = 0, j = 0
        for (at, hunk) in hunks.enumerated() {
            unchanged(i..<hunk.old.lowerBound, j..<hunk.new.lowerBound, first: at == 0, last: false)
            let start = out.left.count
            if mode == .unified {
                for i in hunk.old { out.left.append(oldLine(i, .removed)) }
                for j in hunk.new { out.left.append(newLine(j, .added)) }
            } else {
                rows(hunk, pairs[at], add)
            }
            out.hunks.append(start..<out.left.count)
            i = hunk.old.upperBound; j = hunk.new.upperBound
        }
        unchanged(i..<old.lines.count, j..<new.lines.count, first: hunks.isEmpty, last: true)
        return out
    }

    /// A block side by side: each pair in a row, the lines between two pairs next to each other as they come.
    private func rows(_ hunk: LineDiff.Hunk, _ pairs: [Pair], _ add: (DiffLine, DiffLine) -> Void) {
        let filler = DiffLine(text: "", kind: .filler)
        func loose(_ a: Range<Int>, _ b: Range<Int>) {
            for k in 0..<max(a.count, b.count) {
                add(k < a.count ? oldLine(a.lowerBound + k, .removed) : filler, k < b.count ? newLine(b.lowerBound + k, .added) : filler)
            }
        }
        var i = hunk.old.lowerBound, j = hunk.new.lowerBound
        for pair in pairs {
            loose(i..<pair.old, j..<pair.new)
            add(oldLine(pair.old, .removed), newLine(pair.new, .added))
            i = pair.old + 1; j = pair.new + 1
        }
        loose(i..<hunk.old.upperBound, j..<hunk.new.upperBound)
    }

    private func oldLine(_ i: Int, _ kind: DiffRowKind) -> DiffLine {
        DiffLine(text: String(old.lines[i]), kind: kind, old: i, spans: oldSpans[i] ?? [], note: note(old, i))
    }
    private func newLine(_ i: Int, _ kind: DiffRowKind) -> DiffLine {
        DiffLine(text: String(new.lines[i]), kind: kind, new: i, spans: newSpans[i] ?? [], note: note(new, i))
    }

    private func note(_ text: DiffText, _ i: Int) -> String? {
        if i == text.lines.count - 1, !text.endsWithNewline { return Self.noNewline }
        return text.hasOddEnding(i) ? (text.ending == .windows ? DiffText.Ending.unix : .windows).name : nil
    }
}

/// A line cut into words, runs of spaces and single signs, to compare it with another line.
struct LineWords {
    private struct Word: Hashable { var text: Substring; var isBlank: Bool }
    private var words: [Word] = []
    /// Where each word starts, in UTF-16 units, and after them where the line ends.
    private var starts: [Int] = [0]
    /// The characters of each word that is not blank, by word: what the line has to share with another one.
    private var amounts: [Substring: Int] = [:]
    private var total = 0

    /// Lines longer than this are data rather than code: they are compared whole.
    private static let longest = 4000

    init(_ line: Substring) {
        guard line.utf8.count <= Self.longest else {
            words = [Word(text: line, isBlank: false)]
            starts.append(line.utf16.count)
            amounts = [line: line.utf8.count]; total = line.utf8.count
            return
        }
        var from = line.startIndex, offset = 0
        func kind(_ c: Character) -> Int { c == "_" || c.isLetter || c.isNumber ? 0 : c.isWhitespace ? 1 : 2 }
        while from < line.endIndex {
            let first = kind(line[from])
            var to = line.index(after: from)
            while first != 2, to < line.endIndex, kind(line[to]) == first { to = line.index(after: to) }
            let text = line[from..<to]
            words.append(Word(text: text, isBlank: first == 1))
            offset += text.utf16.count
            starts.append(offset)
            if first != 1 { amounts[text, default: 0] += text.utf8.count; total += text.utf8.count }
            from = to
        }
    }

    /// How much text two lines share, or 0 when they are not versions of each other.
    static func shared(_ a: LineWords, _ b: LineWords) -> Int {
        guard a.total > 0, b.total > 0 else { return a.total == b.total ? 1 : 0 }   // two blank lines belong together
        let (less, more) = a.amounts.count < b.amounts.count ? (a, b) : (b, a)
        let common = less.amounts.reduce(0) { $0 + min($1.value, more.amounts[$1.key] ?? 0) }
        return common * 4 >= a.total + b.total ? common : 0
    }

    /// The words of each line the other one does not have there. Words with only spaces between them are marked together.
    static func differences(_ a: LineWords, _ b: LineWords, ignoringWhitespace: Bool) -> (old: [Range<Int>], new: [Range<Int>]) {
        let hunks = LineDiff.hunks(old: a.words, new: b.words)
        func spans(_ line: LineWords, _ blocks: [Range<Int>]) -> [Range<Int>] {
            var ranges: [Range<Int>] = []
            for block in blocks {
                var block = block
                if ignoringWhitespace {
                    while let first = block.first, line.words[first].isBlank { block.removeFirst() }
                    while let last = block.last, line.words[last].isBlank { block.removeLast() }
                }
                guard !block.isEmpty else { continue }
                if let previous = ranges.last, line.words[previous.upperBound..<block.lowerBound].allSatisfy(\.isBlank) {
                    ranges[ranges.count - 1] = previous.lowerBound..<block.upperBound
                } else { ranges.append(block) }
            }
            return ranges.map { line.starts[$0.lowerBound]..<line.starts[$0.upperBound] }
        }
        return (spans(a, hunks.map(\.old)), spans(b, hunks.map(\.new)))
    }
}
