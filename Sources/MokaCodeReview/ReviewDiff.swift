import Foundation
import MokaGit

public struct ReviewDiffLine: Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable { case context, addition, deletion }
    public var kind: Kind
    public var oldLine: Int?
    public var newLine: Int?
    /// The text without its line ending.
    public var content: String
    /// The line ends with "\r\n".
    public var windowsEnding: Bool
    /// The last line of a file that does not end with a line break.
    public var missingNewline: Bool

    public init(kind: Kind, oldLine: Int?, newLine: Int?, content: String, windowsEnding: Bool = false,
                missingNewline: Bool = false) {
        self.kind = kind; self.oldLine = oldLine; self.newLine = newLine; self.content = content
        self.windowsEnding = windowsEnding; self.missingNewline = missingNewline
    }
}

public struct ReviewDiffHunk: Hashable, Sendable {
    public var header: String
    public var lines: [ReviewDiffLine]
    public init(header: String, lines: [ReviewDiffLine]) { self.header = header; self.lines = lines }

    /// The head-side lines it covers; nil when it has none (a deleted file).
    public var headRange: ClosedRange<Int>? {
        let numbers = lines.compactMap(\.newLine)
        return numbers.first.flatMap { first in numbers.last.map { first...max(first, $0) } }
    }
}

public struct ReviewDiffFile: Hashable, Sendable, Identifiable {
    public var oldPath: String
    public var newPath: String
    public var hunks: [ReviewDiffHunk]
    public var additions: Int
    public var deletions: Int
    public var isNew: Bool
    public var isDeleted: Bool
    public var isRenamed: Bool
    public var isBinary: Bool
    /// This file's part of the raw diff, header included.
    public var section: String

    public init(oldPath: String, newPath: String, hunks: [ReviewDiffHunk], additions: Int, deletions: Int,
                isNew: Bool, isDeleted: Bool, isRenamed: Bool, isBinary: Bool, section: String) {
        self.oldPath = oldPath; self.newPath = newPath; self.hunks = hunks; self.additions = additions
        self.deletions = deletions; self.isNew = isNew; self.isDeleted = isDeleted; self.isRenamed = isRenamed
        self.isBinary = isBinary; self.section = section
    }

    /// The change between two versions of a file, with every line of both.
    public init(path: String, old: String, new: String) {
        let before = DiffText(old), after = DiffText(new)
        var lines: [ReviewDiffLine] = []
        var added = 0, removed = 0, at = (old: 0, new: 0)
        func unchanged(upTo end: Int) {
            while at.new < end {
                lines.append(ReviewDiffLine(kind: .context, oldLine: at.old + 1, newLine: at.new + 1, content: String(after.lines[at.new])))
                at.old += 1; at.new += 1
            }
        }
        for change in LineDiff.compare(old: before, new: after) {
            unchanged(upTo: change.new.lowerBound)
            lines += change.old.map { ReviewDiffLine(kind: .deletion, oldLine: $0 + 1, newLine: nil, content: String(before.lines[$0])) }
            lines += change.new.map { ReviewDiffLine(kind: .addition, oldLine: nil, newLine: $0 + 1, content: String(after.lines[$0])) }
            removed += change.old.count; added += change.new.count
            at = (change.old.upperBound, change.new.upperBound)
        }
        unchanged(upTo: after.lines.count)
        self.init(oldPath: path, newPath: path, hunks: lines.isEmpty ? [] : [ReviewDiffHunk(header: "", lines: lines)], additions: added,
                  deletions: removed, isNew: false, isDeleted: false, isRenamed: false, isBinary: false, section: "")
    }

    public var id: String { newPath.isEmpty ? oldPath : newPath }
    public var path: String { id }

    /// Lines that exist on the head side (additions and context), in file order.
    public var headLines: [ReviewDiffLine] { hunks.flatMap(\.lines).filter { $0.kind != .deletion } }

    public func headLine(number: Int) -> ReviewDiffLine? {
        headLines.first { $0.newLine == number }
    }
}

public struct ReviewDiff: Hashable, Sendable {
    public var files: [ReviewDiffFile]
    public init(files: [ReviewDiffFile]) { self.files = files }

    public func file(path: String) -> ReviewDiffFile? {
        let wanted = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return files.first { $0.newPath == wanted || $0.oldPath == wanted }
    }

    public var additions: Int { files.reduce(0) { $0 + $1.additions } }
    public var deletions: Int { files.reduce(0) { $0 + $1.deletions } }
}

/// Parses `git diff` output into hunks with old and new line numbers.
public enum ReviewDiffParser {
    public static func parse(_ raw: String) -> ReviewDiff {
        var files: [ReviewDiffFile] = []
        var builder: Builder?
        var oldLine = 0, newLine = 0
        var inHunk = false

        func finish() {
            if let b = builder { files.append(b.build()) }
            builder = nil
            inHunk = false
        }

        for line in TextLines.split(raw) {
            // Every line inside a hunk starts with one of git's marks, so a bare header always opens the next file.
            if line.hasPrefix("diff --git ") {
                finish()
                let paths = headerPaths(String(line))
                builder = Builder(oldPath: paths.old, newPath: paths.new, header: line)
                continue
            }
            guard builder != nil else { continue }
            builder!.sectionLines.append(line)

            if line.hasPrefix("@@"), let starts = parseHunkHeader(String(line)) {
                inHunk = true
                oldLine = starts.old
                newLine = starts.new
                builder!.hunks.append(ReviewDiffHunk(header: String(TextLines.withoutCarriageReturn(line)), lines: []))
                continue
            }
            guard inHunk else { builder!.readHeader(String(line)); continue }

            // The mark is read as a byte: a line that starts with a combining character joins it into one character.
            guard let mark = line.utf8.first else { continue }   // the end of git's output; a blank context line has its space
            let last = builder!.hunks.count - 1
            let text = Substring(line.utf8.dropFirst())
            let content = String(TextLines.withoutCarriageReturn(text)), windows = text.utf8.last == 13
            switch mark {
            case UInt8(ascii: "+"):
                builder!.hunks[last].lines.append(ReviewDiffLine(kind: .addition, oldLine: nil, newLine: newLine,
                                                                 content: content, windowsEnding: windows))
                newLine += 1
                builder!.additions += 1
            case UInt8(ascii: "-"):
                builder!.hunks[last].lines.append(ReviewDiffLine(kind: .deletion, oldLine: oldLine, newLine: nil,
                                                                 content: content, windowsEnding: windows))
                oldLine += 1
                builder!.deletions += 1
            case UInt8(ascii: " "):
                builder!.hunks[last].lines.append(ReviewDiffLine(kind: .context, oldLine: oldLine, newLine: newLine,
                                                                 content: content, windowsEnding: windows))
                oldLine += 1
                newLine += 1
            case UInt8(ascii: "\\"):   // "\ No newline at end of file", about the line above it
                if let line = builder!.hunks[last].lines.indices.last { builder!.hunks[last].lines[line].missingNewline = true }
            default: continue
            }
        }
        finish()
        return ReviewDiff(files: files)
    }

    private struct Builder {
        var oldPath: String
        var newPath: String
        var hunks: [ReviewDiffHunk] = []
        var additions = 0
        var deletions = 0
        var isNew = false
        var isDeleted = false
        var isRenamed = false
        var isBinary = false
        var sectionLines: [Substring]

        init(oldPath: String, newPath: String, header: Substring) {
            self.oldPath = oldPath; self.newPath = newPath
            sectionLines = [header]
        }

        /// A line between `diff --git` and the first hunk.
        mutating func readHeader(_ line: String) {
            func value(_ prefix: String) -> String? {
                line.hasPrefix(prefix) ? String(line.dropFirst(prefix.count)) : nil
            }
            if line.hasPrefix("new file mode") { isNew = true }
            else if line.hasPrefix("deleted file mode") { isDeleted = true }
            else if let from = value("rename from ") { isRenamed = true; oldPath = GitPatch.unquoted(from) }
            else if let to = value("rename to ") { isRenamed = true; newPath = GitPatch.unquoted(to) }
            else if let old = value("--- ") { if let p = ReviewDiffParser.filePath(old) { oldPath = p } }
            else if let new = value("+++ ") { if let p = ReviewDiffParser.filePath(new) { newPath = p } }
            else if line.hasPrefix("Binary files ") || line.hasPrefix("GIT binary patch") { isBinary = true }
        }

        func build() -> ReviewDiffFile {
            ReviewDiffFile(oldPath: oldPath, newPath: newPath, hunks: hunks, additions: additions,
                           deletions: deletions, isNew: isNew, isDeleted: isDeleted, isRenamed: isRenamed,
                           isBinary: isBinary, section: sectionLines.joined(separator: "\n"))
        }
    }

    /// "diff --git a/old b/new" → (old, new). Falls back to the whole remainder when the separator is missing.
    static func headerPaths(_ line: String) -> (old: String, new: String) {
        let rest = String(line.dropFirst("diff --git ".count))
        // Both names are the same unless the file was renamed: halves that match need no guess about " b/" in a name.
        let half = (rest.count - 1) / 2
        let first = String(rest.prefix(half)), second = String(rest.suffix(half))
        if rest.count % 2 == 1, stripPrefixPath(first) == stripPrefixPath(second) {
            return (stripPrefixPath(first), stripPrefixPath(second))
        }
        for separator in [" \"b/", " b/"] {
            guard let r = rest.range(of: separator, options: .backwards) else { continue }
            let new = String(rest[rest.index(after: r.lowerBound)...])
            return (stripPrefixPath(String(rest[..<r.lowerBound])), stripPrefixPath(new))
        }
        return ("", stripPrefixPath(rest))
    }

    /// The name in a `---` or `+++` line, nil for /dev/null. Git ends a name that has spaces with a tab.
    static func filePath(_ raw: String) -> String? {
        let name = raw.hasSuffix("\t") ? String(raw.dropLast()) : raw
        return name == "/dev/null" ? nil : stripPrefixPath(name)
    }

    static func stripPrefixPath(_ raw: String) -> String {
        var p = GitPatch.unquoted(raw.trimmingCharacters(in: .whitespaces))
        if p.hasPrefix("a/") || p.hasPrefix("b/") { p = String(p.dropFirst(2)) }
        return p
    }

    private static let hunkHeader = try! NSRegularExpression(pattern: #"^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@"#)

    static func parseHunkHeader(_ line: String) -> (old: Int, new: Int)? {
        guard let m = hunkHeader.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let oldR = Range(m.range(at: 1), in: line), let newR = Range(m.range(at: 2), in: line),
              let old = Int(line[oldR]), let new = Int(line[newR]) else { return nil }
        return (old, new)
    }
}
