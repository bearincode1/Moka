import Foundation

/// A text's lines as git counts them: they end at "\n" only. Swift reads "\r\n" as a single character, so splitting a
/// string at "\n" characters glues every Windows line to the next one; this splits the bytes instead.
public enum TextLines {
    /// The lines, each still carrying the "\r" of a Windows line ending. The text after the last "\n" is a line of its
    /// own, empty when the text ends with one.
    public static func split(_ text: String) -> [Substring] {
        text.utf8.split(separator: 10, omittingEmptySubsequences: false).map { Substring($0) }
    }

    /// `line` without its Windows line ending.
    public static func withoutCarriageReturn(_ line: Substring) -> Substring {
        line.utf8.last == 13 ? Substring(line.utf8.dropLast()) : line
    }
}

/// How Moka asks git for a patch it is going to read. The user's own settings (colours, a different prefix, an external
/// diff tool, escaped file names) are for their terminal and would change what the parser sees.
public enum GitPatch {
    /// The lines added and removed in one file; nil in a file Git calls binary.
    public struct FileCount: Equatable, Sendable {
        public var path: String
        public var oldPath: String?
        public var added, removed: Int?
        public var isBinary: Bool { added == nil }
    }

    /// Reads `git diff --numstat -z`, where a rename has its two names in fields of their own.
    public static func fileCounts(_ output: String) -> [FileCount] {
        var fields = output.split(separator: "\0", omittingEmptySubsequences: false).makeIterator()
        var out: [FileCount] = []
        while let field = fields.next() {
            let parts = field.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { continue }
            var count = FileCount(path: String(parts[2]), oldPath: nil, added: Int(parts[0]), removed: Int(parts[1]))
            if parts[2].isEmpty {
                guard let old = fields.next(), let new = fields.next() else { break }
                count.oldPath = String(old); count.path = String(new)
            }
            out.append(count)
        }
        return out
    }

    /// `git` arguments for a patch with these further diff arguments (revisions, paths).
    public static func arguments(_ rest: [String], renames: Bool = true) -> [String] {
        config + ["diff", "--no-color", "--no-ext-diff", "--no-textconv", "--submodule=short", "--src-prefix=a/",
                  "--dst-prefix=b/", renames ? "--find-renames" : "--no-renames", "--unified=3"] + rest
    }

    /// Settings with no command-line option of their own: names as they are, and blank context lines with their space.
    private static let config = ["-c", "core.quotePath=false", "-c", "diff.suppressBlankEmpty=false"]

    /// A file name as git prints it: names with quotes, tabs, line breaks or (by default) non-ASCII letters come in
    /// double quotes with C escapes. Anything else is returned as it is.
    public static func unquoted(_ name: String) -> String {
        let bytes = Array(name.utf8)
        guard bytes.count >= 2, bytes.first == UInt8(ascii: "\""), bytes.last == UInt8(ascii: "\"") else { return name }
        var out: [UInt8] = []
        var i = 1
        let end = bytes.count - 1
        while i < end {
            guard bytes[i] == UInt8(ascii: "\\"), i + 1 < end else { out.append(bytes[i]); i += 1; continue }
            let next = bytes[i + 1]
            if (48...55).contains(next) {
                var value = 0, digits = 0
                while digits < 3, i + 1 + digits < end, (48...55).contains(bytes[i + 1 + digits]) {
                    value = value * 8 + Int(bytes[i + 1 + digits] - 48)
                    digits += 1
                }
                out.append(UInt8(truncatingIfNeeded: value))
                i += 1 + digits
                continue
            }
            switch next {
            case UInt8(ascii: "a"): out.append(7)
            case UInt8(ascii: "b"): out.append(8)
            case UInt8(ascii: "t"): out.append(9)
            case UInt8(ascii: "n"): out.append(10)
            case UInt8(ascii: "v"): out.append(11)
            case UInt8(ascii: "f"): out.append(12)
            case UInt8(ascii: "r"): out.append(13)
            default: out.append(next)
            }
            i += 2
        }
        return String(decoding: out, as: UTF8.self)
    }
}
