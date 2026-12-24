import Foundation
import MokaGit

/// A merge, rebase, cherry-pick or revert that Git stopped in the middle of.
public struct GitOperation: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case merge, rebase, cherryPick = "cherry-pick", revert
        public var title: String {
            switch self {
            case .merge: return "Merge"
            case .rebase: return "Rebase"
            case .cherryPick: return "Cherry-pick"
            case .revert: return "Revert"
            }
        }
    }
    public var kind: Kind
    /// The branch merged or rebased, or the subject of the commit applied.
    public var name: String
    /// Which commit of a rebase it stopped at, and of how many.
    public var step: Int?, steps: Int?
    public init(kind: Kind, name: String, step: Int? = nil, steps: Int? = nil) {
        self.kind = kind; self.name = name; self.step = step; self.steps = steps
    }

    /// What the two sides of a conflict are to the user. A rebase puts their commits on top of the others, so for Git the
    /// others are the first side.
    public static func sides(during kind: Kind?) -> (ours: String, theirs: String) { kind == .rebase ? ("Theirs", "Yours") : ("Yours", "Theirs") }
}

/// A commit that changed a file, and the name the file had in it.
public struct FileRevision: Equatable, Sendable {
    public var commit: CommitInfo
    public var file: ChangedFile
}

extension StatusEntry {
    /// The side of a conflict that has no such file; nil when both do.
    public var deletedBy: ConflictText.Side? {
        guard isConflicted else { return nil }
        switch (index, worktree) {
        case ("D", "D"): return .both
        case ("D", "U"), ("U", "A"): return .ours
        case ("U", "D"), ("A", "U"): return .theirs
        default: return nil
        }
    }
}

extension GitOperations {
    // MARK: Part of a file

    /// Whether Moka can make a version of the file with only some of its changes: a plain text file Git keeps as it is.
    public func canStagePartially(_ path: String) async -> Bool {
        let rel = relative(path), full = root + "/" + rel
        guard (try? FileManager.default.attributesOfItem(atPath: full)[.type] as? FileAttributeType) == .typeRegular,
              let data = FileManager.default.contents(atPath: full), String(data: data, encoding: .utf8) != nil,
              let filter = try? await git(["check-attr", "-z", "filter", "--", rel]) else { return false }
        return ["unspecified", "unset"].contains(filter.split(separator: "\0").last ?? "")
    }

    /// Puts `text` in the index as the file's next version. The file on disk stays as it is.
    public func stagePartially(_ path: String, text: String) async throws {
        let rel = relative(path)
        let known = try await git(["--literal-pathspecs", "ls-files", "--stage", "--", rel]).split(separator: " ").first.map(String.init)
        let runs = FileManager.default.isExecutableFile(atPath: root + "/" + rel)
        // --path: with the line endings the repository keeps.
        let sha = try await git(["hash-object", "-w", "--stdin", "--path=" + rel], stdin: text).trimmingCharacters(in: .whitespacesAndNewlines)
        try await git(["update-index", "--add", "--cacheinfo", "\(known ?? (runs ? "100755" : "100644")),\(sha),\(rel)"])
    }

    // MARK: History of a file

    /// The commits that changed a file, newest first, through its renames. Each names the file as it was called in it.
    public func fileHistory(_ path: String, limit: Int) async throws -> [FileRevision] {
        guard await hasHead() else { return [] }
        var rel = relative(path)
        if let entry = try await status().first(where: { $0.path == rel }), entry.index == "R", let old = entry.oldPath { rel = old }
        // Not in pages: Git skips the commits before it looks which of them changed the file.
        let out = try await git(["--literal-pathspecs", "log", "--follow", "--decorate=short", "--name-status", "-z", "-n", String(limit),
                                 "--format=%x1e" + GitParsers.logFormat.replacingOccurrences(of: "%x1e", with: "%x1f"), "HEAD", "--", rel])
        return out.components(separatedBy: GitParsers.recordSep).compactMap { record in
            guard let end = record.range(of: GitParsers.fieldSep + "\0", options: .backwards),
                  let commit = GitParsers.parseLog(String(record[..<end.lowerBound])).first,
                  let file = GitParsers.parseNameStatusZ(record[end.upperBound...].trimmingCharacters(in: .newlines)).first else { return nil }
            return FileRevision(commit: commit, file: file)
        }
    }

    // MARK: Conflicts

    /// What Git is in the middle of in this worktree.
    public func operation() async -> GitOperation? {
        guard let dir = try? await git(["rev-parse", "--absolute-git-dir"]).trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        func text(_ name: String) -> String? {
            (try? String(contentsOfFile: dir + "/" + name, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func branch(_ ref: String?) -> String { (ref ?? "").replacingOccurrences(of: "refs/heads/", with: "") }
        // First the rebase: it applies its commits as cherry-picks.
        if let name = text("rebase-merge/head-name") {
            return GitOperation(kind: .rebase, name: branch(name), step: text("rebase-merge/msgnum").flatMap(Int.init), steps: text("rebase-merge/end").flatMap(Int.init))
        }
        if let name = text("rebase-apply/head-name") {
            return GitOperation(kind: .rebase, name: branch(name), step: text("rebase-apply/next").flatMap(Int.init), steps: text("rebase-apply/last").flatMap(Int.init))
        }
        if text("MERGE_HEAD") != nil {
            let message = text("MERGE_MSG")?.split(separator: "\n").first.map(String.init) ?? ""
            let quoted = message.split(separator: "'", omittingEmptySubsequences: false)
            return GitOperation(kind: .merge, name: quoted.count > 2 ? String(quoted[1]) : message)
        }
        for (file, kind) in [("CHERRY_PICK_HEAD", GitOperation.Kind.cherryPick), ("REVERT_HEAD", .revert)] {
            guard let sha = text(file) else { continue }
            let subject = (try? await git(["log", "-1", "--format=%s", sha]))?.trimmingCharacters(in: .whitespacesAndNewlines)
            return GitOperation(kind: kind, name: subject ?? String(sha.prefix(7)))
        }
        return nil
    }

    /// Goes on once every conflict is resolved. It may stop again, at the next commit.
    public func continueOperation(_ kind: GitOperation.Kind) async throws {
        do { try await git([kind.rawValue, "--continue"]) } catch {
            // The commit has nothing left that is not there already.
            guard kind == .cherryPick || kind == .revert, try await status().allSatisfy({ !$0.isConflicted && !$0.isStaged }) else { throw error }
            try await git([kind.rawValue, "--skip"])
        }
    }

    /// Puts everything back as it was before the operation.
    public func abortOperation(_ kind: GitOperation.Kind) async throws { try await git([kind.rawValue, "--abort"]) }

    /// Settles a whole file with the version of one side, which may be that there is no such file.
    public func resolve(_ path: String, taking side: ConflictText.Side) async throws {
        let rel = relative(path), stage = side == .ours ? "2" : "3"
        let stages = try await git(["--literal-pathspecs", "ls-files", "--unmerged", "-z", "--", rel]).split(separator: "\0")
            .compactMap { $0.split(separator: "\t").first?.split(separator: " ").last.map(String.init) }
        if stages.contains(stage) {
            try await git(["checkout", side == .ours ? "--ours" : "--theirs", "--", rel])
            try await git(["add", "--", rel])
        } else {
            try await git(["rm", "-q", "-f", "--ignore-unmatch", "--", rel])
        }
    }
}
