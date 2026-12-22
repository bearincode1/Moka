import Foundation
import MokaGit

/// A finding exactly as the agent sent it, before validation.
public struct FindingCandidate: Hashable, Sendable {
    public var file: String
    /// The last line it is about, 0 when the agent gave none.
    public var line: Int
    public var startLine: Int?
    /// It is about code the change removes, so `line` counts in the base version.
    public var isRemoved: Bool
    public var title: String
    public var comment: String
    public var rationale: String
    public var nextAction: String
    public var severity: FindingSeverity
    public var category: FindingCategory
    public var confidence: Double?
    public var excerpt: String?

    public init(file: String, line: Int, startLine: Int? = nil, isRemoved: Bool = false, title: String, comment: String,
                rationale: String, nextAction: String, severity: FindingSeverity, category: FindingCategory,
                confidence: Double? = nil, excerpt: String? = nil) {
        self.file = file; self.line = line; self.startLine = startLine; self.isRemoved = isRemoved; self.title = title
        self.comment = comment; self.rationale = rationale
        self.nextAction = nextAction; self.severity = severity; self.category = category
        self.confidence = confidence; self.excerpt = excerpt
    }
}

/// Turns agent findings into anchored findings. A finding is anchored only when it points at a line that exists in the
/// diff; anything else is kept but marked unanchored, and unanchored findings cannot be posted.
public enum ReviewAnchor {
    public static func isSafePath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.contains("\\") && !path.contains("\0")
            && !path.split(separator: "/", omittingEmptySubsequences: false)
                .contains { $0 == ".." || $0 == "." || $0.isEmpty || $0.lowercased() == ".git" }
    }

    /// `title`: what the finding says, its comment when it has no title.
    public static func fingerprint(file: String, line: Int, title: String) -> String {
        let normalized = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return "\(file.lowercased())|\(line)|\(normalized.prefix(200))"
    }

    /// Places a finding on the diff. The excerpt says which code it is about, the line only where to look first: agents
    /// miscount lines more often than they misquote them. Code that is removed is looked for on the base side.
    public static func anchor(_ candidate: FindingCandidate, diff: ReviewDiff, worktree: String?) -> ReviewFinding {
        var finding = ReviewFinding(
            id: fingerprint(file: candidate.file, line: candidate.line, title: candidate.title.isEmpty ? candidate.comment : candidate.title),
            file: candidate.file, line: max(1, candidate.line), title: candidate.title, comment: candidate.comment,
            rationale: candidate.rationale, nextAction: candidate.nextAction, severity: candidate.severity,
            category: candidate.category, confidence: candidate.confidence, excerpt: candidate.excerpt,
            anchored: false)
        guard isSafePath(candidate.file), let file = diff.file(path: candidate.file) else { return finding }
        finding.file = file.path

        let excerpts = candidate.excerpt.map(readings) ?? []
        for removed in [candidate.isRemoved, !candidate.isRemoved] {
            let rows = removed ? file.hunks.flatMap(\.lines).filter { $0.kind == .deletion } : file.headLines
            guard let hit = place(candidate, excerpts, in: rows, removed: removed, sameSide: removed == candidate.isRemoved) else { continue }
            let number = removed ? hit.oldLine : hit.newLine
            guard let number else { continue }
            finding.anchored = true
            finding.lineText = hit.content
            // A range is worth keeping only while it stays inside one stretch of the diff.
            if let start = candidate.startLine, candidate.line > 0, start < candidate.line {
                let first = number - (candidate.line - start)
                let numbers = Set(rows.compactMap { removed ? $0.oldLine : $0.newLine })
                if !removed, first > 0, (first...number).allSatisfy(numbers.contains) { finding.startLine = first }
            }
            if removed {
                finding.oldLine = number
                finding.line = neighbour(of: number, in: file) ?? number
            } else { finding.line = number }
            return finding
        }
        // Not in the diff. The line can still be put right, for the user to find the code.
        if let source = worktree.flatMap({ headLines(of: file.path, in: $0) }) {
            for excerpt in excerpts {
                let hits = matches(excerpt, in: source)
                if let hit = nearest(hits, to: candidate.line) { finding.line = hit.upperBound + 1; break }
            }
        }
        return finding
    }

    /// The row a finding is about: where the excerpt stands, the place nearest to the line if there are several; the line
    /// itself when there is no excerpt, or when the excerpt is a loose quote of it.
    private static func place(_ c: FindingCandidate, _ excerpts: [[String]], in rows: [ReviewDiffLine], removed: Bool, sameSide: Bool) -> ReviewDiffLine? {
        func number(_ row: ReviewDiffLine) -> Int { (removed ? row.oldLine : row.newLine) ?? 0 }
        guard !excerpts.isEmpty else { return sameSide ? rows.first { number($0) == c.line } : nil }
        let texts = rows.map(\.content)
        for excerpt in excerpts {
            let hits = matches(excerpt, in: texts).filter { number(rows[$0.upperBound]) - number(rows[$0.lowerBound]) == $0.count - 1 }
            let best = hits.min { distance(c.line, number(rows[$0.lowerBound])...number(rows[$0.upperBound])) < distance(c.line, number(rows[$1.lowerBound])...number(rows[$1.upperBound])) }
            if let best { return rows[best.first { number(rows[$0]) == c.line } ?? best.upperBound] }
        }
        guard sameSide, let row = rows.first(where: { number($0) == c.line }),
              excerpts.contains(where: { $0.contains { isLoose($0, row.content) } }) else { return nil }
        return row
    }

    /// The head-side line where removed code is shown: the one that took its place, else the one before it.
    private static func neighbour(of oldLine: Int, in file: ReviewDiffFile) -> Int? {
        for hunk in file.hunks {
            guard let i = hunk.lines.firstIndex(where: { $0.kind == .deletion && $0.oldLine == oldLine }) else { continue }
            return hunk.lines[i...].lazy.compactMap(\.newLine).first ?? hunk.lines[..<i].reversed().lazy.compactMap(\.newLine).first
        }
        return nil
    }

    // MARK: One finding, once

    /// Keeps each problem once: findings close together that say the same are one, whatever words they use. The most
    /// serious one stays, then the surest.
    public static func dedupe(_ findings: [ReviewFinding]) -> [ReviewFinding] {
        var kept: [ReviewFinding] = []
        for finding in findings {
            guard let i = kept.firstIndex(where: { isSame($0, finding) }) else { kept.append(finding); continue }
            if (finding.anchored ? 1 : 0, finding.severity.rank, finding.confidence ?? 0) > (kept[i].anchored ? 1 : 0, kept[i].severity.rank, kept[i].confidence ?? 0) {
                kept[i] = finding
            }
        }
        // Two problems on a line can still have the same words for a title.
        var seen: [String: Int] = [:]
        return kept.map { finding in
            var finding = finding
            seen[finding.id, default: 0] += 1
            if let n = seen[finding.id], n > 1 { finding.id += "|\(n)" }
            return finding
        }
    }

    static func isSame(_ a: ReviewFinding, _ b: ReviewFinding) -> Bool {
        guard a.file == b.file, (a.oldLine == nil) == (b.oldLine == nil) else { return false }
        let apart = abs((a.oldLine ?? a.line) - (b.oldLine ?? b.line))
        guard apart <= 3 else { return false }
        let titles = ReviewCarryOver.similarity(a.title, b.title)
        // A few words agree by chance; from a sentence on, comments that agree say the same.
        let long = min(a.comment.split(separator: " ").count, b.comment.split(separator: " ").count) >= 6
        let comments = long ? ReviewCarryOver.similarity(a.comment, b.comment) : (a.comment == b.comment ? 0.5 : 0.4)
        let related = a.category == b.category || a.category == .unknown || b.category == .unknown
        if apart == 0 {
            if a.title.isEmpty || b.title.isEmpty { return a.comment == b.comment || comments >= 0.6 }
            return titles >= (related ? 0.5 : 0.8) || (related && comments >= 0.6)
        }
        return related && (titles >= 0.6 && comments >= 0.4 || comments >= 0.7)
    }

    /// An earlier review's finding on the line it is about in the new diff: the nearest changed or context line with the
    /// same code. Nil when that code is not in the diff any more, or when nothing says which code it was.
    public static func moved(_ finding: ReviewFinding, to diff: ReviewDiff) -> ReviewFinding? {
        guard finding.anchored, let text = finding.sourceLine, let file = diff.file(path: finding.file) else { return nil }
        var moved = finding
        moved.file = file.path
        moved.lineText = text
        func nearest(_ rows: [ReviewDiffLine], _ number: (ReviewDiffLine) -> Int?, to line: Int) -> Int? {
            rows.compactMap { $0.content.trimmingCharacters(in: .whitespacesAndNewlines) == text ? number($0) : nil }
                .min { (abs($0 - line), $0) < (abs($1 - line), $1) }
        }
        if let old = finding.oldLine {
            guard let line = nearest(file.hunks.flatMap(\.lines).filter { $0.kind == .deletion }, \.oldLine, to: old) else { return nil }
            moved.oldLine = line
            moved.line = neighbour(of: line, in: file) ?? line
            return moved
        }
        guard let line = nearest(file.headLines, \.newLine, to: finding.line) else { return nil }
        moved.startLine = finding.startLine.map { max(1, line - (finding.line - $0)) }
        moved.line = line
        return moved
    }

    // MARK: Quoted code

    /// 1-based lines of the head version of `path` inside `worktree`, or nil when it cannot be read safely.
    static func headLines(of path: String, in worktree: String) -> [String]? {
        guard isSafePath(path) else { return nil }
        let root = URL(fileURLWithPath: worktree).resolvingSymlinksInPath().standardizedFileURL
        let file = root.appendingPathComponent(path).resolvingSymlinksInPath().standardizedFileURL
        guard file.path.hasPrefix(root.path + "/"),
              let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= 1_000_000,
              let data = try? Data(contentsOf: file), let text = String(data: data, encoding: .utf8) else { return nil }
        var lines = TextLines.split(text).map { String(TextLines.withoutCarriageReturn($0)) }
        if lines.last == "" { lines.removeLast() }
        return lines
    }

    /// What a quote may mean, likeliest first: the lines as they are, without a diff mark in front, without a line number
    /// and mark. Agents copy those along although they are not code. Empty when the quote says nothing.
    static func readings(_ quote: String) -> [[String]] {
        var lines = TextLines.split(quote).map { String(TextLines.withoutCarriageReturn($0)) }
        while let last = lines.last, last.allSatisfy(\.isWhitespace) { lines.removeLast() }
        while let first = lines.first, first.allSatisfy(\.isWhitespace) { lines.removeFirst() }
        guard !lines.isEmpty else { return [] }
        var out = [lines]
        let unmarked = lines.map { line -> String? in line.first.map { "+-".contains($0) } == true ? String(line.dropFirst()) : nil }
        if unmarked.allSatisfy({ $0 != nil }) { out.append(unmarked.compactMap { $0 }) }
        let unnumbered = lines.map { line -> String? in
            guard let r = line.range(of: #"^\s*\d+(:| [+-]?)( |$)"#, options: .regularExpression) else { return nil }
            return String(line[r.upperBound...])
        }
        if unnumbered.allSatisfy({ $0 != nil }) { out.append(unnumbered.compactMap { $0 }) }
        return out
    }

    /// Where `excerpt` stands in `lines` (indices), spaces apart.
    static func matches(_ excerpt: [String], in lines: [String]) -> [ClosedRange<Int>] {
        let wanted = excerpt.map(squeezed)
        guard let first = wanted.first, wanted.contains(where: { !$0.isEmpty }), wanted.count <= lines.count else { return [] }
        let have = lines.map(squeezed)
        return have.indices.dropLast(wanted.count - 1).compactMap { i in
            have[i] == first && have[i..<i + wanted.count].elementsEqual(wanted) ? i...i + wanted.count - 1 : nil
        }
    }

    /// The range (indices) nearest to a 1-based line.
    static func nearest(_ ranges: [ClosedRange<Int>], to line: Int) -> ClosedRange<Int>? {
        ranges.min { distance(line, $0.lowerBound + 1...$0.upperBound + 1) < distance(line, $1.lowerBound + 1...$1.upperBound + 1) }
    }

    private static func distance(_ line: Int, _ range: ClosedRange<Int>) -> Int {
        range.contains(line) ? 0 : min(abs(line - range.lowerBound), abs(line - range.upperBound))
    }

    /// A line without its indentation, each run of spaces inside it as one.
    private static func squeezed(_ line: String) -> String {
        line.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Whether `quote` is a shortened or slightly reworded copy of `line`, long enough not to be one by chance.
    private static func isLoose(_ quote: String, _ line: String) -> Bool {
        var quote = squeezed(quote)
        for mark in ["...", "…"] where quote.hasSuffix(mark) { quote = String(quote.dropLast(mark.count)) }
        let line = squeezed(line)
        guard quote.count >= 6, line.count >= 6 else { return false }
        return line.contains(quote) || quote.contains(line) || ReviewCarryOver.similarity(quote, line) >= 0.6
    }
}
