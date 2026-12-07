import Foundation

public struct ReviewDiffLine: Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable { case context, addition, deletion }
    public var kind: Kind
    public var oldLine: Int?
    public var newLine: Int?
    public var content: String

    public init(kind: Kind, oldLine: Int?, newLine: Int?, content: String) {
        self.kind = kind; self.oldLine = oldLine; self.newLine = newLine; self.content = content
    }
}

public struct ReviewDiffHunk: Hashable, Sendable {
    public var header: String
    public var lines: [ReviewDiffLine]
    public init(header: String, lines: [ReviewDiffLine]) { self.header = header; self.lines = lines }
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

        for line in raw.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if line.hasPrefix("diff --git ") {
                finish()
                let paths = headerPaths(line)
                builder = Builder(oldPath: paths.old, newPath: paths.new, header: line)
                continue
            }
            guard builder != nil else { continue }
            builder!.sectionLines.append(line)

            if !inHunk {
                if line.hasPrefix("new file mode") { builder!.isNew = true }
                else if line.hasPrefix("deleted file mode") { builder!.isDeleted = true }
                else if line.hasPrefix("rename from ") {
                    builder!.isRenamed = true
                    builder!.oldPath = String(line.dropFirst("rename from ".count))
                } else if line.hasPrefix("rename to ") {
                    builder!.isRenamed = true
                    builder!.newPath = String(line.dropFirst("rename to ".count))
                } else if line.hasPrefix("--- ") {
                    let p = stripPrefixPath(String(line.dropFirst(4)))
                    if p != "/dev/null" { builder!.oldPath = p }
                } else if line.hasPrefix("+++ ") {
                    let p = stripPrefixPath(String(line.dropFirst(4)))
                    if p != "/dev/null" { builder!.newPath = p }
                } else if line.hasPrefix("Binary files ") || line.hasPrefix("GIT binary patch") {
                    builder!.isBinary = true
                } else if line.hasPrefix("@@"), let starts = parseHunkHeader(line) {
                    inHunk = true
                    oldLine = starts.old
                    newLine = starts.new
                    builder!.hunks.append(ReviewDiffHunk(header: line, lines: []))
                }
                continue
            }

            if line.hasPrefix("@@") {
                if let starts = parseHunkHeader(line) {
                    oldLine = starts.old
                    newLine = starts.new
                    builder!.hunks.append(ReviewDiffHunk(header: line, lines: []))
                }
                continue
            }
            guard !builder!.hunks.isEmpty else { continue }
            if line.hasPrefix("+") {
                builder!.hunks[builder!.hunks.count - 1].lines.append(
                    ReviewDiffLine(kind: .addition, oldLine: nil, newLine: newLine, content: String(line.dropFirst())))
                newLine += 1
                builder!.additions += 1
            } else if line.hasPrefix("-") {
                builder!.hunks[builder!.hunks.count - 1].lines.append(
                    ReviewDiffLine(kind: .deletion, oldLine: oldLine, newLine: nil, content: String(line.dropFirst())))
                oldLine += 1
                builder!.deletions += 1
            } else if line.hasPrefix("\\") {
                continue   // "\ No newline at end of file"
            } else if line.isEmpty {
                continue   // the end of git's output; a real context line always starts with a space
            } else {
                let content = line.hasPrefix(" ") ? String(line.dropFirst()) : line
                builder!.hunks[builder!.hunks.count - 1].lines.append(
                    ReviewDiffLine(kind: .context, oldLine: oldLine, newLine: newLine, content: content))
                oldLine += 1
                newLine += 1
            }
        }
        finish()
        return ReviewDiff(files: files)
    }

    private struct Builder {
        var oldPath: String
        var newPath: String
        var header: String
        var hunks: [ReviewDiffHunk] = []
        var additions = 0
        var deletions = 0
        var isNew = false
        var isDeleted = false
        var isRenamed = false
        var isBinary = false
        var sectionLines: [String] = []

        init(oldPath: String, newPath: String, header: String) {
            self.oldPath = oldPath; self.newPath = newPath; self.header = header
            sectionLines = [header]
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
        if let r = rest.range(of: " b/", options: .backwards) {
            let old = stripPrefixPath(String(rest[rest.startIndex..<r.lowerBound]))
            let new = stripPrefixPath(String(rest[r.upperBound...]))
            return (old, new)
        }
        return ("", stripPrefixPath(rest))
    }

    static func stripPrefixPath(_ raw: String) -> String {
        var p = raw.trimmingCharacters(in: .whitespaces)
        if p.hasPrefix("a/") || p.hasPrefix("b/") { p = String(p.dropFirst(2)) }
        return p
    }

    static func parseHunkHeader(_ line: String) -> (old: Int, new: Int)? {
        let pattern = #"@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let m = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let oldR = Range(m.range(at: 1), in: line), let newR = Range(m.range(at: 2), in: line),
              let old = Int(line[oldR]), let new = Int(line[newR]) else { return nil }
        return (old, new)
    }
}
