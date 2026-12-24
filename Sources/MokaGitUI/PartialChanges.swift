import Foundation
import MokaGit

/// The smallest change that can go into a commit by itself: a line that became another one, or a line only one of the
/// versions has. Zero-based lines.
struct DiffUnit: Equatable, Sendable { var old: Int?, new: Int? }

/// Which changes of a file are in the index, and what the index holds with others in it. The index is the only place
/// this is kept: it is read back from its text, whoever wrote it.
struct PartialChanges: Sendable, Equatable {
    enum State { case none, some, all }

    static func == (a: Self, b: Self) -> Bool { a.units == b.units && a.included == b.included && a.outdated == b.outdated && a.stagedText == b.stagedText }

    /// The changes, each as its units in the order their lines have in a file with only some of them.
    private let units: [[DiffUnit]]
    private var included: [[Bool]]
    /// Changes of which the index has a version that is neither the old one nor the new one.
    private var outdated: Set<Int> = []
    /// What the index holds, as long as nothing was changed here.
    private var stagedText: String?
    private let oldText: String, newText: String
    private let old: DiffText, new: DiffText
    private let hunks: [LineDiff.Hunk]

    init(_ comparison: DiffComparison, old oldText: String, new newText: String, staged: String) {
        units = comparison.units; hunks = comparison.hunks
        self.oldText = oldText; self.newText = newText
        old = comparison.old; new = comparison.new
        stagedText = staged
        let index = DiffText(staged)
        // Compared by their endings too, unless Git converts them between the disk and the index.
        let exact = old.ending != nil && old.ending == new.ending
        func keys(_ text: String, _ parsed: DiffText) -> [Substring] { exact ? Array(TextLines.split(text).prefix(parsed.lines.count)) : parsed.lines }
        let a = keys(oldText, old), b = keys(newText, new), lines = keys(staged, index)
        func same(_ x: [Substring], _ text: DiffText) -> Bool { text.endsWithNewline == index.endsWithNewline && x == lines }
        if same(a, old) { included = units.map { $0.map { _ in false } }; return }
        if same(b, new) { included = units.map { $0.map { _ in true } }; return }

        var whole: [Step] = [], i = 0
        for (hunk, units) in zip(hunks, units) {
            whole += a[i..<hunk.old.lowerBound].map { Step(old: $0, new: $0, isFixed: true) }
            whole += units.map { Step(old: $0.old.map { a[$0] }, new: $0.new.map { b[$0] }) }
            i = hunk.old.upperBound
        }
        whole += a[i...].map { Step(old: $0, new: $0, isFixed: true) }
        if let found = Self.match(whole, lines[...]) {
            var rest = found[...]
            included = units.map { let mine = Array(rest.prefix($0.count)); rest = rest.dropFirst($0.count); return mine }
            return
        }
        // Some change was edited after it was staged: each is looked at by itself.
        let staged = LineDiff.hunks(old: a, new: lines)
        included = []
        for (at, (hunk, units)) in zip(hunks, units).enumerated() {
            let mine = staged.filter { $0.old.lowerBound <= hunk.old.upperBound && hunk.old.lowerBound <= $0.old.upperBound }
            guard let first = mine.first, let last = mine.last else { included.append(units.map { _ in false }); continue }
            let steps = units.map { Step(old: $0.old.map { a[$0] }, new: $0.new.map { b[$0] }) }
            let from = first.new.lowerBound - (first.old.lowerBound - hunk.old.lowerBound), to = last.new.upperBound + (hunk.old.upperBound - last.old.upperBound)
            if first.old.lowerBound >= hunk.old.lowerBound, last.old.upperBound <= hunk.old.upperBound, from <= to,
               let found = Self.match(steps, lines[from..<to]) {
                included.append(found)
            } else {
                included.append(units.map { _ in true })
                outdated.insert(at)
            }
        }
    }

    // MARK: Reading the index

    private struct Step { var old: Substring?, new: Substring?, isFixed = false }

    /// Which steps have to be the new version for all of them to give `lines`; nil when no choice does. Without the
    /// fixed ones. Of several ways to the same text any is right.
    private static func match(_ steps: [Step], _ lines: ArraySlice<Substring>) -> [Bool]? {
        /// More places at once than this only come from long runs of the same line.
        let most = 256
        var reached: [[Int]] = [[lines.startIndex]]
        reached.reserveCapacity(steps.count + 1)
        func after(_ line: Substring?, _ at: Int) -> Int? {
            guard let line else { return at }
            return at < lines.endIndex && lines[at] == line ? at + 1 : nil
        }
        for step in steps {
            var next: [Int] = []
            for at in reached[reached.count - 1] {
                for to in [after(step.old, at), step.isFixed ? nil : after(step.new, at)] {
                    if let to, !next.suffix(3).contains(to) { next.append(to) }
                }
            }
            guard !next.isEmpty else { return nil }
            reached.append(Array(next.prefix(most)))
        }
        guard reached[steps.count].contains(lines.endIndex) else { return nil }
        var result: [Bool] = [], at = lines.endIndex
        for k in steps.indices.reversed() {
            func before(_ line: Substring?) -> Int? { reached[k].first { after(line, $0) == at } }
            if let from = before(steps[k].old) { at = from; if !steps[k].isFixed { result.append(false) } }
            else if let from = before(steps[k].new) { at = from; result.append(true) }
            else { return nil }
        }
        return result.reversed()
    }

    // MARK: What is in

    var count: Int { units.count }

    var state: State {
        let states = units.indices.map { state(ofChange: $0) }
        return states.allSatisfy { $0 == .none } ? .none : states.allSatisfy { $0 == .all } ? .all : .some
    }

    func state(ofChange i: Int) -> State {
        if outdated.contains(i) { return .some }
        return !included[i].contains(true) ? .none : included[i].contains(false) ? .some : .all
    }

    /// The index has another version of the change than the one on show.
    func isOutdated(change i: Int) -> Bool { outdated.contains(i) }

    private func place(old: Int?, new: Int?) -> (Int, Int)? {
        for (h, units) in units.enumerated() {
            if let u = units.firstIndex(where: { (old != nil && $0.old == old) || (new != nil && $0.new == new) }) { return (h, u) }
        }
        return nil
    }

    /// Whether the change of that line is in; nil for a line that did not change.
    func isIncluded(old: Int?, new: Int?) -> Bool? { place(old: old, new: new).map { included[$0.0][$0.1] } }

    /// Puts a line's change in or takes it out.
    mutating func set(old: Int?, new: Int?, to on: Bool) {
        guard let (h, u) = place(old: old, new: new) else { return }
        touch()
        included[h][u] = on
    }

    mutating func set(change i: Int, to on: Bool) {
        touch()
        included[i] = included[i].map { _ in on }
    }

    /// From here on the text is made from the versions on show, also for a change the index had an older version of.
    private mutating func touch() { stagedText = nil; outdated = [] }

    // MARK: The index's text

    /// What the index holds with the changes that are in.
    var text: String {
        if let stagedText { return stagedText }
        switch state {
        case .none: return oldText
        case .all: return newText
        case .some: break
        }
        let a = TextLines.split(oldText), b = TextLines.split(newText)
        // The file was converted from one line ending to the other: the old lines around keep theirs, so the new do too.
        let ending: String? = old.ending != nil && new.ending != nil && old.ending != new.ending ? (old.ending == .windows ? "\r" : "") : nil
        var lines: [String] = [], unfinished = false
        func add(old i: Int) { lines.append(String(a[i])); unfinished = i == old.lines.count - 1 && !old.endsWithNewline }
        func add(new i: Int) {
            lines.append(ending.map { String(new.lines[i]) + $0 } ?? String(b[i]))
            unfinished = i == new.lines.count - 1 && !new.endsWithNewline
        }
        var i = 0
        for (h, hunk) in hunks.enumerated() {
            (i..<hunk.old.lowerBound).forEach(add(old:))
            for (unit, on) in zip(units[h], included[h]) {
                if let line = on ? unit.new : unit.old { on ? add(new: line) : add(old: line) }
            }
            i = hunk.old.upperBound
        }
        (i..<old.lines.count).forEach(add(old:))
        return lines.joined(separator: "\n") + (unfinished || lines.isEmpty ? "" : "\n")
    }
}
