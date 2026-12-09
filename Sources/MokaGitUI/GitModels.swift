import Foundation

public struct BlameLine: Sendable, Equatable {
    public var line: Int          // zero-based line in the file
    public var sha: String        // short sha
    public var author: String
    public var date: Date
    public var summary: String
    public var fullSha: String    // 40-character sha
    public init(line: Int, sha: String, author: String, date: Date, summary: String, fullSha: String = "") {
        self.line = line; self.sha = sha; self.author = author; self.date = date; self.summary = summary
        self.fullSha = fullSha
    }
    /// A line changed in the working copy or the editor buffer, not in any commit yet.
    public var isUncommitted: Bool { sha.hasPrefix("0000000") }
}

public struct CommitInfo: Sendable, Equatable, Identifiable {
    public var id: String { sha }
    public var sha: String
    public var shortSha: String
    public var author: String
    public var email: String
    public var date: Date
    public var parents: [String]
    public var refs: [String]     // decorations: "main", "origin/main", "tag: v1", "HEAD -> main"
    public var subject: String
    public var body: String
    public var fullMessage: String { body.isEmpty ? subject : subject + "\n\n" + body }
}

public struct ChangedFile: Sendable, Equatable, Hashable {
    public enum Kind: String, Sendable { case added, modified, deleted, renamed, copied, typeChanged, other }
    public var path: String
    public var oldPath: String?
    public var kind: Kind
}

public struct BranchInfo: Sendable, Equatable, Hashable {
    public var name: String       // "feature/x" or "origin/feature/x"
    public var isRemote: Bool
    public var isCurrent: Bool
    public var upstream: String?
    public var sha: String
}

/// One entry of `git status --porcelain`, keeping index and worktree state separate.
public struct StatusEntry: Sendable, Equatable {
    public var path: String
    public var oldPath: String?
    public var index: Character      // X
    public var worktree: Character   // Y
    public var isUntracked: Bool { index == "?" && worktree == "?" }
    public var isConflicted: Bool {
        index == "U" || worktree == "U" || (index == "A" && worktree == "A") || (index == "D" && worktree == "D")
    }
    public var isStaged: Bool { !isUntracked && !isConflicted && index != " " && index != "!" }
    public var hasWorktreeChanges: Bool { !isUntracked && worktree != " " && worktree != "!" }
}

// MARK: - Parsing helpers (internal, unit tested)

enum GitParsers {
    static let fieldSep = "\u{1f}"
    static let recordSep = "\u{1e}"
    static let logFormat = ["%H", "%h", "%an", "%ae", "%at", "%P", "%D", "%s", "%b"].joined(separator: "%x1f") + "%x1e"

    static func parseLog(_ text: String) -> [CommitInfo] {
        var result: [CommitInfo] = []
        for rec in text.components(separatedBy: recordSep) {
            let trimmed = rec.trimmingCharacters(in: .newlines)
            if trimmed.isEmpty { continue }
            let f = trimmed.components(separatedBy: fieldSep)
            guard f.count >= 8 else { continue }
            let refs = f[6].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            result.append(CommitInfo(
                sha: f[0], shortSha: f[1], author: f[2], email: f[3],
                date: Date(timeIntervalSince1970: TimeInterval(f[4]) ?? 0),
                parents: f[5].split(separator: " ").map(String.init), refs: refs, subject: f[7],
                body: f.count > 8 ? f[8].trimmingCharacters(in: .whitespacesAndNewlines) : ""))
        }
        return result
    }

    /// `--name-status -z` output: STATUS\0path\0 (renames/copies: STATUS\0old\0new\0).
    static func parseNameStatusZ(_ text: String) -> [ChangedFile] {
        let parts = text.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
        var result: [ChangedFile] = []
        var i = 0
        while i < parts.count {
            let st = parts[i]
            guard let c = st.first else { i += 1; continue }
            if c == "R" || c == "C" {
                guard i + 2 < parts.count else { break }
                result.append(ChangedFile(path: parts[i + 2], oldPath: parts[i + 1], kind: c == "R" ? .renamed : .copied))
                i += 3
            } else {
                guard i + 1 < parts.count else { break }
                let kind: ChangedFile.Kind
                switch c {
                case "A": kind = .added
                case "M": kind = .modified
                case "D": kind = .deleted
                case "T": kind = .typeChanged
                default: kind = .other
                }
                result.append(ChangedFile(path: parts[i + 1], oldPath: nil, kind: kind))
                i += 2
            }
        }
        return result
    }

    /// `git status --porcelain=v1 -z` output.
    static func parseStatusZ(_ text: String) -> [StatusEntry] {
        let parts = text.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
        var result: [StatusEntry] = []
        var i = 0
        while i < parts.count {
            let p = parts[i]
            i += 1
            guard p.count > 3 else { continue }
            let chars = Array(p)
            let x = chars[0], y = chars[1]
            let path = String(p.dropFirst(3))
            var old: String?
            if (x == "R" || x == "C" || y == "R" || y == "C"), i < parts.count { old = parts[i]; i += 1 }
            result.append(StatusEntry(path: path, oldPath: old, index: x, worktree: y))
        }
        return result
    }

    /// `git blame --porcelain` output.
    static func parseBlamePorcelain(_ text: String) -> [BlameLine] {
        struct Meta { var author = ""; var time: TimeInterval = 0; var summary = "" }
        var metas: [String: Meta] = [:]
        var result: [BlameLine] = []
        var currentSha: String?
        var currentLine = 0
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if line.hasPrefix("\t") {
                if let sha = currentSha {
                    let m = metas[sha] ?? Meta()
                    result.append(BlameLine(line: currentLine, sha: String(sha.prefix(7)), author: m.author,
                                            date: Date(timeIntervalSince1970: m.time), summary: m.summary, fullSha: sha))
                }
                currentSha = nil
                continue
            }
            let words = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: false)
            if currentSha == nil, words.count >= 3, words[0].count >= 40, words[0].allSatisfy({ $0.isHexDigit }) {
                currentSha = String(words[0])
                currentLine = (Int(words[2]) ?? 1) - 1
                if metas[currentSha!] == nil { metas[currentSha!] = Meta() }
                continue
            }
            guard let sha = currentSha else { continue }
            if line.hasPrefix("author ") { metas[sha]?.author = String(line.dropFirst(7)) }
            else if line.hasPrefix("author-time ") { metas[sha]?.time = TimeInterval(line.dropFirst(12)) ?? 0 }
            else if line.hasPrefix("summary ") { metas[sha]?.summary = String(line.dropFirst(8)) }
        }
        return result
    }
}
