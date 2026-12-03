import Foundation
import IDEmCore
import IDEmGit
import IDEmGitUI
import IDEmReview

public enum MergeStrategy: String, CaseIterable, Sendable {
    case merge, squash, cherryPick

    public var title: String {
        switch self {
        case .merge: return "Merge commit"
        case .squash: return "Squash"
        case .cherryPick: return "Cherry-pick"
        }
    }
}

public enum FinishAction: Sendable {
    case pushAndOpenRequest(title: String, body: String)
    case mergeLocally(strategy: MergeStrategy)
    case discard
}

/// One changed file of a session relative to its base.
public struct SessionChange: Hashable, Sendable {
    public var path: String
    public var oldPath: String?
    public var kind: ChangedFile.Kind
}

/// Finishes an agent session: commit pending work, push + open a PR/MR, merge into the project, or discard.
@MainActor
public struct Finisher {
    let manager: SessionManager
    let mainWorktree: String
    let backend: ReviewBackend?

    /// `backend == nil` detects GitHub/GitLab from the session worktree's `origin` when needed.
    public init(manager: SessionManager, mainWorktree: String, backend: ReviewBackend? = nil) {
        self.manager = manager; self.mainWorktree = mainWorktree; self.backend = backend
    }

    private func record(_ id: UUID) throws -> AgentSessionRecord {
        guard let r = manager.sessions.first(where: { $0.id == id }) else { throw SessionManagerError.unknownSession }
        return r
    }

    private func fail(_ m: String) -> Error { SessionManagerError.failed(m) }

    /// Test hook: runs right after everything was staged, before the credential files are unstaged.
    var afterStageAll: (() async throws -> Void)?
    /// Test hook: runs just before a failed commit attempt unstages everything.
    var beforeAbortReset: (() async -> Void)?

    /// Stages and commits all uncommitted changes of the session worktree (no-op when clean).
    /// Fail closed: the agent is stopped first, the credential files IDEm copied in are unstaged, and the staged set is
    /// verified (no copied path or content in it, nothing in it that `expectedFiles`, the list the sheet displayed, lacks)
    /// before anything is committed. Renames are a delete plus an add on both sides (`--no-renames`).
    public func commitPending(_ id: UUID, message: String, expectedFiles: [String]? = nil) async throws {
        var rec = try record(id)
        // Never stage-all in the user's own checkout: that would commit their unrelated work in progress.
        if manager.isInPlace(rec) {
            throw fail("This session works directly in the project. IDEm will not commit for you there: commit your own changes first.")
        }
        rec = try await stopIfRunning(id)   // before staging: a running agent would change the files under us
        let copied = manager.copiedFiles(rec)
        let ops = GitOperations(root: rec.worktreePath)
        guard !(try await pendingPaths(rec)).isEmpty else { return }
        func abort(_ error: Error) async -> Error {
            await beforeAbortReset?()
            do { _ = try await ops.run(["--literal-pathspecs", "reset", "-q"]) }
            catch { return fail("\(error.localizedDescription)\nNothing was committed, but some files may still be staged: run `git reset` in \(rec.worktreePath).") }
            return error
        }
        do {
            try await ops.stageAll()
            try await afterStageAll?()
            // The credential files IDEm copied into the worktree are never committed.
            let first = try await stagedPaths(ops)
            let toUnstage = first.filter { copied.contains($0) }
            if !toUnstage.isEmpty { try await ops.run(["--literal-pathspecs", "reset", "-q", "--"] + toUnstage) }
            let staged = try await stagedPaths(ops)
            if let leaked = staged.first(where: { copied.contains($0) }) {
                throw fail("Refusing to commit: credential file \(leaked) is still staged. Nothing was committed.")
            }
            if let expected = expectedFiles {
                let unseen = Set(staged).subtracting(expected).sorted()
                if !unseen.isEmpty { throw changedSinceShown(unseen) }
            }
            guard !staged.isEmpty else { return }
            try await assertNoCredentialContent(rec, history: false)   // staged content under any file name
        } catch {
            throw await abort(error)
        }
        try await ops.commit(message: message)
        // A pre-commit hook may have staged a copied file after the verification: check what was really committed.
        do { try await assertNoCredentialContent(rec, range: "HEAD^..HEAD", staged: false) }
        catch {
            _ = try? await ops.run(["--literal-pathspecs", "reset", "-q", "HEAD^"])   // keep the work, drop the commit and the index
            throw error
        }
    }

    private func changedSinceShown(_ unseen: [String]) -> Error {
        fail("Files that were not in the list shown to you would be committed (\(unseen.joined(separator: ", "))). Nothing was committed: reopen Finish to review the current list.")
    }

    private func stagedPaths(_ ops: GitOperations) async throws -> [String] {
        try await ops.run(["diff", "--cached", "--name-only", "-z", "--no-renames"]).split(separator: "\0").map(String.init)
    }

    /// Paths with uncommitted changes in the session worktree, minus the credential files IDEm copied in.
    /// These are exactly the files `commitPending` would commit.
    public func pendingPaths(_ rec: AgentSessionRecord) async throws -> [String] {
        let copied = manager.copiedFiles(rec)
        let st = try await GitOperations(root: rec.worktreePath).status(renames: false)
        return Array(Set(st.map(\.path).filter { !copied.contains($0) })).sorted()
    }

    // MARK: Credential content gate

    /// Git blob id of a (non-empty) file: the identity of its content under any file name. nil for empty/missing files.
    nonisolated static func blobID(of rel: String, root: String) async -> String? {
        let abs = (root as NSString).appendingPathComponent(rel)
        guard let size = (try? FileManager.default.attributesOfItem(atPath: abs))?[.size] as? Int, size > 0,
              let out = try? await Shell.output("git", ["hash-object", "--", rel], cwd: root) else { return nil }
        let id = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return id.isEmpty ? nil : id
    }

    /// The blob ids of the credentials IDEm copied: stored at copy time; older records derive them from the project root.
    private func credentialBlobs(_ rec: AgentSessionRecord) async -> Set<String> {
        if let stored = rec.copiedBlobs { return Set(stored) }
        var ids = Set<String>()
        for rel in GitRepository.filesMatchingCopyPatterns(manager.worktreeCopyFiles, in: mainWorktree) {
            if let h = await Self.blobID(of: rel, root: mainWorktree) { ids.insert(h) }
        }
        return ids
    }

    /// Throws (so nothing is pushed or merged) when a copied credential's content is in the session's history since the
    /// merge-base (any file name, even if deleted later) or, with `staged`, in the index.
    public func assertNoCredentialContent(_ rec: AgentSessionRecord, history: Bool = true, range: String? = nil, staged: Bool = true) async throws {
        let blobs = await credentialBlobs(rec)
        guard !blobs.isEmpty else { return }
        let root = rec.worktreePath
        var hits = Set<String>()
        if history {
            var span = range
            if span == nil {
                let base = try await Shell.output("git", ["merge-base", rec.baseBranch, "HEAD"], cwd: root).trimmingCharacters(in: .whitespacesAndNewlines)
                span = "\(base)..HEAD"
            }
            let out = try await Shell.output("git", ["rev-list", "--objects", span!], cwd: root)
            for line in out.split(separator: "\n") {
                let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
                if let id = parts.first, blobs.contains(id) { hits.insert(parts.count > 1 ? parts[1] : id) }
            }
        }
        if staged {
            let raw = try await Shell.output("git", ["diff", "--cached", "--raw", "-z", "--no-renames"], cwd: root)
            let tokens = raw.split(separator: "\0").map(String.init)
            var i = 0
            while i + 1 < tokens.count {
                let fields = tokens[i].split(separator: " ")
                if fields.count >= 4, blobs.contains(String(fields[3])) { hits.insert(tokens[i + 1]) }
                i += 2
            }
        }
        guard hits.isEmpty else {
            throw fail("Credential file content (copied from the project, e.g. .env or auth.json) is in the session branch: \(hits.sorted().joined(separator: ", ")). Nothing was pushed or merged. Remove it from the branch (interactive rebase or git filter-repo on '\(rec.branch)') or discard the session.")
        }
    }

    /// True when the session's base is a real branch (not a detached SHA), so a PR/MR target exists.
    public func baseIsBranch(_ rec: AgentSessionRecord) async -> Bool {
        let ops = GitOperations(root: mainWorktree)
        let b = rec.baseBranch
        if await ops.refExists("refs/heads/\(b)") { return true }
        return await ops.refExists("refs/remotes/\(b)")
    }

    public func run(_ id: UUID, _ action: FinishAction, removeWorktree: Bool) async throws -> FinishState {
        try await runReporting(id, action, removeWorktree: removeWorktree).state
    }

    /// Like `run`, also returning non-fatal warnings (e.g. a branch that could not be deleted) to show the user.
    public func runReporting(_ id: UUID, _ action: FinishAction, removeWorktree: Bool) async throws -> (state: FinishState, warnings: [String]) {
        var rec = try record(id)
        var warnings: [String] = []
        if rec.worktreeRemoved, !isDiscard(action) {
            throw fail("This session's worktree was removed, so it cannot be finished any more.")
        }
        if case .discard = action {} else { rec = try await stopIfRunning(id) }
        switch action {
        case .pushAndOpenRequest(let title, let body):
            let url = try await pushAndOpen(rec, title: title, body: body)
            manager.markFinished(id, .mrOpened(url))
            if removeWorktree { warnings = try await manager.removeWorktree(id, branch: .keep) }   // the branch is pushed and the MR needs it
            return (.mrOpened(url), warnings)
        case .mergeLocally(let strategy):
            try await merge(rec, strategy)
            manager.markFinished(id, .merged)
            if removeWorktree {
                // Squash and cherry-pick deliberately force-delete the branch: `git branch -d` always refuses after them
                // (the commits are not ancestors of the base), yet this only runs after the merge succeeded.
                warnings = try await manager.removeWorktree(id, branch: strategy == .merge ? .deleteIfMerged : .force)
            }
            return (.merged, warnings)
        case .discard:
            manager.markFinished(id, .discarded)
            warnings = try await manager.delete(id, removeWorktree: true, branch: .force)
            return (.discarded, warnings)
        }
    }

    private func isDiscard(_ a: FinishAction) -> Bool { if case .discard = a { return true } else { return false } }

    /// A turn that is still running would race with finishing: stop the agent first and wait for it to settle.
    private func stopIfRunning(_ id: UUID) async throws -> AgentSessionRecord {
        var rec = try record(id)
        if rec.status.isActive {
            manager.stop(id)
            let end = Date().addingTimeInterval(5)
            while (manager.sessions.first { $0.id == id }?.status.isActive ?? false), Date() < end {
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            rec = try record(id)
            if rec.status.isActive { throw fail("The agent is still running. Stop it before finishing the session.") }
        }
        return rec
    }

    // MARK: Push + request

    private func pushAndOpen(_ rec: AgentSessionRecord, title: String, body: String) async throws -> String {
        if rec.branch == rec.baseBranch || manager.isInPlace(rec) {
            throw fail("This session works on '\(rec.branch)' itself, so a pull/merge request from it to itself is impossible. Nothing was pushed.")
        }
        guard await baseIsBranch(rec) else {
            throw fail("The session was started from a commit, not a branch, so there is no target branch for a pull/merge request.")
        }
        let wt = GitOperations(root: rec.worktreePath)
        if !(try await pendingPaths(rec)).isEmpty { throw fail("Commit the pending changes before pushing.") }
        try await assertNoCredentialContent(rec)
        try await wt.run(["push", "-u", "origin", rec.branch])
        var target = rec.baseBranch
        if target.hasPrefix("origin/") { target.removeFirst("origin/".count) }
        let b: ReviewBackend
        if let given = backend { b = given }
        else if let detected = await ReviewBackendFactory.detect(worktree: rec.worktreePath) { b = detected }
        else { throw fail("Could not detect a GitHub or GitLab remote for origin. The branch was pushed.") }
        return try await b.createRequest(title: title, body: body, source: rec.branch, target: target)
    }

    // MARK: Local merge

    private func merge(_ rec: AgentSessionRecord, _ strategy: MergeStrategy) async throws {
        if canonicalPath(rec.worktreePath) == canonicalPath(mainWorktree) || manager.isInPlace(rec) {
            throw fail("This session works directly in the project; there is nothing to merge.")
        }
        let session = GitOperations(root: rec.worktreePath)
        if !(try await pendingPaths(rec)).isEmpty { throw fail("Commit the pending changes before merging.") }
        try await assertNoCredentialContent(rec)
        let main = GitOperations(root: mainWorktree)
        // Full status, no credential-name exemptions: a tracked modified .env must block (`reset --hard` would wipe it).
        // Untracked files are ignored: neither a merge nor `reset --hard` touches them (a colliding one makes git refuse up front).
        if !(try await main.status()).filter({ !$0.isUntracked }).isEmpty {
            throw fail("The project has uncommitted changes. Commit or stash them before merging.")
        }
        guard let target = await localTargetBranch(rec, main) else {
            throw fail("The session was started from a commit, not a branch, so there is no branch to merge into.")
        }
        guard let cur = await main.currentBranch() else {
            throw fail("The project has a detached HEAD. Check out '\(target)' before merging.")
        }
        if cur != target {
            throw fail("The project is on '\(cur)', but the session is based on '\(target)'. Check out '\(target)' first.")
        }
        switch strategy {
        case .merge:
            try await main.run(["merge", "--no-ff", "--no-edit", rec.branch])
        case .squash:
            do { try await main.run(["merge", "--squash", rec.branch]) }
            catch {
                // A conflicted squash leaves no MERGE_HEAD, so `git merge --abort` fails.
                throw fail("\(error.localizedDescription)\nThe project had no uncommitted changes to tracked files before the merge. `git reset --hard` in the project folder restores tracked files and leaves untracked files alone, but git may overwrite or remove IGNORED files that the branch added. `git merge --abort` does not work after --squash.")
            }
            let stagedNow = try await main.run(["diff", "--cached", "--name-only"]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !stagedNow.isEmpty { try await main.commit(message: rec.title) }
        case .cherryPick:
            let base = await manager.mergeBase(rec) ?? rec.baseBranch
            let n = try await main.run(["rev-list", "--count", "\(base)..\(rec.branch)"]).trimmingCharacters(in: .whitespacesAndNewlines)
            if (Int(n) ?? 0) > 0 { try await main.run(["cherry-pick", "\(base)..\(rec.branch)"]) }
        }
    }

    /// The local branch a merge must land on: the base itself, or for `remote/X` the local `X`; nil for a SHA.
    private func localTargetBranch(_ rec: AgentSessionRecord, _ main: GitOperations) async -> String? {
        let b = rec.baseBranch
        if await main.refExists("refs/heads/\(b)") { return b }
        if await main.refExists("refs/remotes/\(b)"), let slash = b.firstIndex(of: "/") {
            return String(b[b.index(after: slash)...])
        }
        return nil
    }
}
