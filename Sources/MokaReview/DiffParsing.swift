import Foundation

public enum UnifiedDiff {
    /// Per-file sections of a unified diff, keyed by new path (in order).
    public static func sections(_ diff: String) -> [(path: String, text: String)] {
        var out: [(String, [Substring])] = []
        for line in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("diff --git ") {
                out.append((headerPath(String(line)), [line]))
            } else if !out.isEmpty {
                out[out.count - 1].1.append(line)
            }
        }
        return out.map { ($0.0, $0.1.joined(separator: "\n")) }
    }

    static func headerPath(_ line: String) -> String {
        // "diff --git a/old b/new" -> new
        if let r = line.range(of: " b/", options: .backwards) { return String(line[r.upperBound...]) }
        return String(line.dropFirst("diff --git ".count))
    }

    public static func files(_ diff: String) -> [ChangedPRFile] {
        sections(diff).map { path, text in
            var status = "M", add = 0, del = 0, inHunk = false
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                if line.hasPrefix("@@") { inHunk = true; continue }
                if !inHunk {
                    if line.hasPrefix("new file mode") { status = "A" }
                    else if line.hasPrefix("deleted file mode") { status = "D" }
                    else if line.hasPrefix("rename to") { status = "R" }
                    continue
                }
                if line.hasPrefix("+") { add += 1 } else if line.hasPrefix("-") { del += 1 }
            }
            return ChangedPRFile(path: path, status: status, additions: add, deletions: del)
        }
    }

    /// Rebuilds approximate old/new text from one file's diff (hunks only). Used when git refs are unavailable.
    public static func reconstruct(_ section: String) -> (old: String, new: String) {
        var old: [Substring] = [], new: [Substring] = [], inHunk = false
        for line in section.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("@@") {
                inHunk = true
                if !old.isEmpty { old.append("…"); new.append("…") }
                continue
            }
            guard inHunk else { continue }
            if line.hasPrefix("+") { new.append(line.dropFirst()) }
            else if line.hasPrefix("-") { old.append(line.dropFirst()) }
            else if line.hasPrefix("\\") { continue }
            else { let l = line.isEmpty ? line : line.dropFirst(); old.append(l); new.append(l) }
        }
        return (old.joined(separator: "\n"), new.joined(separator: "\n"))
    }
}

public enum MarkdownLite {
    /// Strips the most common markdown/HTML decoration for plain-text display.
    public static func strip(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "\r\n", with: "\n")
        t = t.replacingOccurrences(of: "<!--[\\s\\S]*?-->", with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: "!\\[([^\\]]*)\\]\\([^)]*\\)", with: "$1", options: .regularExpression)
        t = t.replacingOccurrences(of: "\\[([^\\]]+)\\]\\(([^)]*)\\)", with: "$1 ($2)", options: .regularExpression)
        t = t.replacingOccurrences(of: "(?m)^#{1,6}\\s*", with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: "(?m)^\\s*[-*+]\\s+\\[ \\]", with: "☐", options: .regularExpression)
        t = t.replacingOccurrences(of: "(?m)^\\s*[-*+]\\s+\\[[xX]\\]", with: "☑", options: .regularExpression)
        t = t.replacingOccurrences(of: "(?m)^(\\s*)[-*+]\\s+", with: "$1• ", options: .regularExpression)
        t = t.replacingOccurrences(of: "(\\*\\*|__)(.+?)\\1", with: "$2", options: .regularExpression)
        t = t.replacingOccurrences(of: "```[a-zA-Z0-9]*", with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: "`([^`]*)`", with: "$1", options: .regularExpression)
        t = t.replacingOccurrences(of: "</?[a-zA-Z][^>]*>", with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
