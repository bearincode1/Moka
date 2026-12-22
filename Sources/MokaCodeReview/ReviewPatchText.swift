import Foundation

/// A file's changes as the reviewer reads them: every line starts with its number, so the reviewer can say which line a
/// finding is about without counting from the hunk headers.
enum ReviewPatchText {
    /// How many unchanged lines go around a change when the file is at hand. The patch itself has three, too few to see
    /// what a changed line belongs to.
    static let context = 10

    /// What the format means, for the prompt.
    static let legend = """
    Every line of the diff starts with its line number. Then comes "+" for an added line, "-" for a removed one, or \
    nothing for an unchanged one, and then the code. The numbers of removed lines count in the base version, all others \
    in the head version. The number and the mark are not part of the code.
    """

    /// One printed line, with what a part of a long file has to repeat before it.
    private struct Row {
        var text: String, isHeader: Bool
        /// Its characters and the line break.
        let length: Int
        init(_ text: String, isHeader: Bool = false) { self.text = text; self.isHeader = isHeader; length = text.count + 1 }
    }

    /// The file in parts of at most `limit` characters, one if it fits. Nil when a single line is longer than that.
    /// `source`: the head version's lines, to show more of what surrounds each change.
    static func parts(_ file: ReviewDiffFile, source: [String]?, limit: Int) -> [String]? {
        let whole = "FILE: \(file.path)\n\(summary(file))\n"
        if file.isDeleted {
            return ["\(whole)Its \(ReviewScorecardBuilder.counted(file.deletions, "line")) are not shown; read them at the base revision if what they did matters.\n"]
        }
        var rows = rows(file, source: source)
        func length(_ rows: [Row]) -> Int { rows.reduce(whole.count) { $0 + $1.length } }
        // More context is worth having only while it does not take the place of changes.
        if source != nil, length(rows) > limit { rows = Self.rows(file, source: nil) }
        if length(rows) <= limit { return [whole + rows.map { $0.text + "\n" }.joined()] }

        var parts: [String] = []
        var lines: [String] = [], used = 0, header: Row?
        func start() {
            let title = "FILE: \(file.path)\n\(summary(file)), part \(parts.count + 1)"
            lines = [title]; used = title.count + 1
        }
        start()
        for (i, row) in rows.enumerated() {
            if row.isHeader { header = row }
            // A header at the end of a part says nothing there: it goes with its first line.
            let needed = row.length + (row.isHeader && i + 1 < rows.count ? rows[i + 1].length : 0)
            if used + needed > limit, lines.count > 1 {
                parts.append(lines.joined(separator: "\n") + "\n")
                start()
                if !row.isHeader, let header { lines.append(header.text + " (continued)"); used += header.length + 12 }
            }
            guard used + needed <= limit else { return nil }
            lines.append(row.text); used += row.length
        }
        parts.append(lines.joined(separator: "\n") + "\n")
        return parts
    }

    /// "renamed from old.swift, +12 −3": what happened to the file.
    static func summary(_ file: ReviewDiffFile) -> String {
        var text = file.isNew ? "added" : file.isDeleted ? "deleted" : file.isRenamed ? "renamed from \(file.oldPath)" : "modified"
        text += ", +\(file.additions) −\(file.deletions)"
        if let ending = convertedEnding(file) { text += ", line endings changed to \(ending)" }
        return text
    }

    /// The line ending the changed lines were converted to, which their text does not show.
    private static func convertedEnding(_ file: ReviewDiffFile) -> String? {
        let lines = file.hunks.flatMap(\.lines)
        let added = lines.filter { $0.kind == .addition }, removed = lines.filter { $0.kind == .deletion }
        guard !added.isEmpty, !removed.isEmpty else { return nil }
        if added.allSatisfy(\.windowsEnding), !removed.contains(where: \.windowsEnding) { return "CRLF" }
        if removed.allSatisfy(\.windowsEnding), !added.contains(where: \.windowsEnding) { return "LF" }
        return nil
    }

    private static func rows(_ file: ReviewDiffFile, source: [String]?) -> [Row] {
        let most = file.hunks.flatMap(\.lines).reduce(source?.count ?? 0) { max($0, $1.newLine ?? 0, $1.oldLine ?? 0) }
        let width = String(most).count
        func row(_ number: Int, _ mark: String, _ code: String) -> Row {
            let n = String(number)
            let start = String(repeating: " ", count: max(0, width - n.count)) + n
            return Row(code.isEmpty ? (mark == " " ? start : start + " " + mark) : start + " " + mark + " " + code)
        }
        /// The head lines each hunk covers; nil for one without any.
        let covered = file.hunks.map(\.headRange)
        // The file as it is now may not be the one in the patch: a link's target, or a file written to since.
        let isCurrent = source.map { source in
            file.headLines.allSatisfy { line in line.newLine.map { $0 <= source.count && source[$0 - 1] == line.content } ?? true }
        }
        let source = isCurrent == true ? source : nil
        var out: [Row] = []
        var shown = 0   // the last head line printed
        for (i, hunk) in file.hunks.enumerated() {
            var before: [Row] = [], after: [Row] = []
            if let source, let lines = covered[i] {
                let from = max(shown + 1, lines.lowerBound - context)
                if from < lines.lowerBound { before = (from..<lines.lowerBound).map { row($0, " ", source[$0 - 1]) } }
                let next = covered.dropFirst(i + 1).compactMap { $0 }.first?.lowerBound ?? source.count + 1
                let to = min(next - 1, lines.upperBound + context, source.count)
                if to > lines.upperBound { after = (lines.upperBound + 1...to).map { row($0, " ", source[$0 - 1]) } }
                // The lines go on from the hunk before: one stretch of code needs one header.
                if shown == 0 || from != shown + 1 || i == 0 { out.append(Row(header(hunk), isHeader: true)) }
                shown = max(shown, to)
            } else {
                out.append(Row(header(hunk), isHeader: true))
                shown = max(shown, covered[i]?.upperBound ?? shown)
            }
            out += before
            for line in hunk.lines {
                switch line.kind {
                case .addition: out.append(row(line.newLine ?? 0, "+", line.content))
                case .deletion: out.append(row(line.oldLine ?? 0, "-", line.content))
                case .context: out.append(row(line.newLine ?? 0, " ", line.content))
                }
                if line.missingNewline { out.append(Row("\\ No newline at end of file")) }
            }
            out += after
        }
        return out
    }

    /// The hunk's place in code ("@@ func save()"): its line counts say nothing that the numbers do not.
    private static func header(_ hunk: ReviewDiffHunk) -> String {
        guard let end = hunk.header.range(of: " @@") else { return "@@" }
        let place = hunk.header[end.upperBound...].trimmingCharacters(in: .whitespaces)
        return place.isEmpty ? "@@" : "@@ " + place
    }
}
