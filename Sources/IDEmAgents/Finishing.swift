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
    public func commitPending(_ id: UUID, message: String, expectedFiles: [String]? = nil, allowSecretValues: Bool = false) async throws {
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
            try await assertPublishable(rec, scope: .staged, allowSecretValues: allowSecretValues)   // staged content under any file name
        } catch {
            throw await abort(error)
        }
        try await ops.commit(message: message)
        // A pre-commit hook may have staged a copied file after the verification: check what was really committed.
        do { try await assertPublishable(rec, scope: .lastCommit, allowSecretValues: allowSecretValues) }
        catch {
            do { _ = try await ops.run(["--literal-pathspecs", "reset", "-q", "HEAD^"]) }   // keep the work, drop the commit and the index
            catch {
                throw fail("A commit was created that contains credential content, and undoing it failed (\(error.localizedDescription)). Run `git reset HEAD^` in \(rec.worktreePath), then delete or move the credential file there.")
            }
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

    // MARK: Credential gate

    enum GateScope { case push, local, staged, lastCommit }

    private enum BlobResult { case id(String), empty, unhashable }

    private nonisolated static func blobResult(of rel: String, root: String) async -> BlobResult {
        let abs = (root as NSString).appendingPathComponent(rel)
        guard let size = (try? FileManager.default.attributesOfItem(atPath: abs))?[.size] as? Int, size > 0 else { return .empty }
        for extra in [[String](), ["--no-filters"]] {   // a required filter that is not installed makes the first attempt fail
            if let out = try? await Shell.output("git", ["hash-object"] + extra + ["--", rel], cwd: root) {
                let id = out.trimmingCharacters(in: .whitespacesAndNewlines)
                if !id.isEmpty { return .id(id) }
            }
        }
        return .unhashable
    }

    /// Git blob ids of the (non-empty) files, the identity of their content under any file name; plus the paths that could not be hashed.
    nonisolated static func hashCopies(_ rels: [String], root: String) async -> (blobs: [String], unhashable: [String]) {
        var blobs: [String] = [], bad: [String] = []
        for rel in rels {
            switch await blobResult(of: rel, root: root) {
            case .id(let id): if !blobs.contains(id) { blobs.append(id) }
            case .empty: break
            case .unhashable: bad.append(rel)
            }
        }
        return (blobs, bad)
    }

    /// The project's main checkout (where the copy sources are), even when the project was opened from a linked worktree.
    private func sourceRoot() async -> String {
        (await GitRepository.discover(path: mainWorktree))?.mainWorktreePath ?? mainWorktree
    }

    /// Blob ids of the copied credentials: stored at copy time, plus the current sources (the developer may have changed them);
    /// older records derive them from the main checkout.
    private func credentialBlobs(_ rec: AgentSessionRecord) async -> Set<String> {
        let root = await sourceRoot()
        let current = await Self.hashCopies(GitRepository.filesMatchingCopyPatterns(manager.worktreeCopyFiles, in: root), root: root).blobs
        return Set(rec.copiedBlobs ?? []).union(current)
    }

    /// Secret values of the copied credential files, read now from the worktree copies and the sources. Never stored.
    private func secretValues(_ rec: AgentSessionRecord) async -> [SecretValue] {
        let patterns = manager.worktreeCopyFiles
        let root = await sourceRoot()
        var sources: [(root: String, rel: String)] = GitRepository.filesMatchingCopyPatterns(patterns, in: root).map { (root, $0) }
        let wtRels = rec.copiedPaths ?? GitRepository.filesMatchingCopyPatterns(patterns, in: rec.worktreePath)
        sources += wtRels.map { (rec.worktreePath, $0) }
        var seen = Set<String>(), out: [SecretValue] = []
        for (base, rel) in sources {
            let abs = (base as NSString).appendingPathComponent(rel)
            guard let size = (try? FileManager.default.attributesOfItem(atPath: abs))?[.size] as? Int, size > 0, size <= 1 << 20,
                  let data = FileManager.default.contents(atPath: abs) else { continue }
            for v in SecretExtractor.extract(String(decoding: data, as: UTF8.self), file: rel) where seen.insert(v.value).inserted { out.append(v) }
        }
        return out
    }

    /// The revision arguments of exactly what Finish would publish or merge, resolved from the session BRANCH ref, never HEAD.
    private func range(_ rec: AgentSessionRecord, _ scope: GateScope) async throws -> [String] {
        let ref = "refs/heads/\(rec.branch)"
        switch scope {
        case .push:
            guard await GitOperations(root: rec.worktreePath).refExists(ref) else {
                throw fail("The session branch '\(rec.branch)' no longer exists. Nothing was pushed or merged.")
            }
            return [ref, "--not", "--remotes=origin"]   // everything origin does not have yet
        case .local: return ["\(try await manager.mergeBaseOfBranch(rec))..\(ref)"]
        case .lastCommit: return ["HEAD^..HEAD"]
        case .staged: return []
        }
    }

    private func ending(_ scope: GateScope) -> String {
        switch scope {
        case .push, .local: return "Nothing was pushed or merged."
        case .staged: return "Nothing was committed."
        case .lastCommit: return "The commit was undone (your work is kept, uncommitted)."
        }
    }

    /// Throws (so nothing is committed, pushed or merged) when what is about to be published holds a copied credential: its exact
    /// content under any name, any copied path name (an edited copy, even one deleted later), or (overridable) a secret value.
    func assertPublishable(_ rec: AgentSessionRecord, scope: GateScope, allowSecretValues: Bool = false) async throws {
        let root = rec.worktreePath
        let copied = manager.copiedFiles(rec)
        var entries: [(sha: String, path: String?)] = []
        var revArgs: [String] = []
        if scope == .staged {
            let raw = try await Shell.output("git", ["diff-index", "--cached", "--full-index", "--no-renames", "-z", "HEAD"], cwd: root)
            let t = raw.split(separator: "\0").map(String.init)
            var i = 0
            while i + 1 < t.count {
                let f = t[i].split(separator: " ")
                if f.count >= 5, !f[3].allSatisfy({ $0 == "0" }) { entries.append((String(f[3]), t[i + 1])) }
                i += 2
            }
        } else {
            revArgs = try await range(rec, scope)
            let out = try await Shell.output("git", ["rev-list", "--objects"] + revArgs, cwd: root)
            for line in out.split(separator: "\n") {
                let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
                if let id = parts.first { entries.append((id, parts.count > 1 ? parts[1] : nil)) }
            }
        }
        let infos = try await BlobScanner.infos(Array(Set(entries.map(\.sha))), root: root)
        let blobs = entries.filter { infos[$0.sha]?.type == "blob" }
        let credentials = await credentialBlobs(rec)
        var hard = Set<String>()
        for e in blobs {
            if let p = e.path, copied.contains(p) { hard.insert(p) }                         // the copied name, whatever its content
            else if credentials.contains(e.sha) { hard.insert(e.path ?? e.sha) }              // the copied content, whatever its name
        }
        if !hard.isEmpty {
            let what = "Credential file content (copied from the project, e.g. .env or auth.json, or an edited copy of it)"
            let list = hard.sorted().joined(separator: ", ")
            switch scope {
            case .push, .local:
                throw fail("\(what) is in the session branch: \(list). \(ending(scope)) Remove it from the branch (interactive rebase or git filter-repo on '\(rec.branch)') and delete or move the file in \(root), or discard the session.")
            case .staged:
                throw fail("Refusing to commit: \(what) is staged: \(list). \(ending(scope)) Delete or move the file in \(root) and try again.")
            case .lastCommit:
                throw fail("The commit contained \(what.lowercased()): \(list). \(ending(scope)) Delete or move the file in \(root), then finish again.")
            }
        }
        let values = await secretValues(rec)
        guard !values.isEmpty else { return }
        let candidates = blobs.filter { (infos[$0.sha]?.size ?? 0) <= BlobScanner.maxBlobBytes }
        let hits = try await BlobScanner.scan(Array(Set(candidates.map(\.sha))), values: values, root: root)
        guard !hits.isEmpty else { return }
        var findings = Set<SecretValueFinding>()
        var shaPaths: [String: [String]] = [:]
        for e in candidates where hits[e.sha] != nil { shaPaths[e.sha, default: []].append(e.path ?? "(unnamed file)") }
        for (sha, idx) in hits {
            let commit = scope == .staged ? nil : await commitIntroducing(sha, revArgs, root: root)
            for path in shaPaths[sha] ?? ["(unnamed file)"] {
                for i in idx { findings.insert(SecretValueFinding(key: values[i].key, file: values[i].file, path: path, commit: commit)) }
            }
        }
        let sorted = findings.sorted { ($0.path, $0.key) < ($1.path, $1.key) }
        if allowSecretValues {
            for f in sorted { manager.recordFinishNote(rec.id, "Published anyway (confirmed): the value of \(f.key) from \(f.file) is in \(f.path)") }
            return
        }
        throw SecretValueError(findings: sorted, ending: ending(scope) + (scope == .staged ? "" : " Remove the value from the branch, or confirm in the Finish sheet to publish anyway."))
    }

    private func commitIntroducing(_ sha: String, _ revArgs: [String], root: String) async -> String? {
        guard let out = try? await Shell.output("git", ["log", "--format=%h", "-n1", "--find-object=\(sha)"] + revArgs, cwd: root) else { return nil }
        let t = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// True when the session's base is a real branch (not a detached SHA), so a PR/MR target exists.
    public func baseIsBranch(_ rec: AgentSessionRecord) async -> Bool {
        let ops = GitOperations(root: mainWorktree)
        let b = rec.baseBranch
        if await ops.refExists("refs/heads/\(b)") { return true }
        return await ops.refExists("refs/remotes/\(b)")
    }

    public func run(_ id: UUID, _ action: FinishAction, removeWorktree: Bool, allowSecretValues: Bool = false) async throws -> FinishState {
        try await runReporting(id, action, removeWorktree: removeWorktree, allowSecretValues: allowSecretValues).state
    }

    /// Like `run`, also returning non-fatal warnings (e.g. a branch that could not be deleted) to show the user.
    public func runReporting(_ id: UUID, _ action: FinishAction, removeWorktree: Bool, allowSecretValues: Bool = false) async throws -> (state: FinishState, warnings: [String]) {
        var rec = try record(id)
        var warnings: [String] = []
        if rec.worktreeRemoved, !isDiscard(action) {
            throw fail("This session's worktree was removed, so it cannot be finished any more.")
        }
        if case .discard = action {} else { rec = try await stopIfRunning(id) }
        switch action {
        case .pushAndOpenRequest(let title, let body):
            let url = try await pushAndOpen(rec, title: title, body: body, allowSecretValues: allowSecretValues)
            manager.markFinished(id, .mrOpened(url))
            if removeWorktree { warnings = try await manager.removeWorktree(id, branch: .keep) }   // the branch is pushed and the MR needs it
            return (.mrOpened(url), warnings)
        case .mergeLocally(let strategy):
            try await merge(rec, strategy, allowSecretValues: allowSecretValues)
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

    private func pushAndOpen(_ rec: AgentSessionRecord, title: String, body: String, allowSecretValues: Bool) async throws -> String {
        if rec.branch == rec.baseBranch || manager.isInPlace(rec) {
            throw fail("This session works on '\(rec.branch)' itself, so a pull/merge request from it to itself is impossible. Nothing was pushed.")
        }
        guard await baseIsBranch(rec) else {
            throw fail("The session was started from a commit, not a branch, so there is no target branch for a pull/merge request.")
        }
        let wt = GitOperations(root: rec.worktreePath)
        if !(try await pendingPaths(rec)).isEmpty { throw fail("Commit the pending changes before pushing.") }
        try await assertPublishable(rec, scope: .push, allowSecretValues: allowSecretValues)
        try await wt.run(["push", "-u", "origin", "refs/heads/\(rec.branch):refs/heads/\(rec.branch)"])
        var target = rec.baseBranch
        if target.hasPrefix("origin/") { target.removeFirst("origin/".count) }
        let b: ReviewBackend
        if let given = backend { b = given }
        else if let detected = await ReviewBackendFactory.detect(worktree: rec.worktreePath) { b = detected }
        else { throw fail("Could not detect a GitHub or GitLab remote for origin. The branch was pushed.") }
        return try await b.createRequest(title: title, body: body, source: rec.branch, target: target)
    }

    // MARK: Local merge

    private func merge(_ rec: AgentSessionRecord, _ strategy: MergeStrategy, allowSecretValues: Bool) async throws {
        if canonicalPath(rec.worktreePath) == canonicalPath(mainWorktree) || manager.isInPlace(rec) {
            throw fail("This session works directly in the project; there is nothing to merge.")
        }
        let session = GitOperations(root: rec.worktreePath)
        if !(try await pendingPaths(rec)).isEmpty { throw fail("Commit the pending changes before merging.") }
        try await assertPublishable(rec, scope: .local, allowSecretValues: allowSecretValues)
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
            try await main.run(["merge", "--no-ff", "--no-edit", "refs/heads/\(rec.branch)"])
        case .squash:
            do { try await main.run(["merge", "--squash", "refs/heads/\(rec.branch)"]) }
            catch {
                // A conflicted squash leaves no MERGE_HEAD, so `git merge --abort` fails.
                throw fail("\(error.localizedDescription)\nThe project had no uncommitted changes to tracked files before the merge. `git reset --hard` in the project folder restores tracked files and leaves untracked files alone, but git may overwrite or remove IGNORED files that the branch added. `git merge --abort` does not work after --squash.")
            }
            let stagedNow = try await main.run(["diff", "--cached", "--name-only"]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !stagedNow.isEmpty { try await main.commit(message: rec.title) }
        case .cherryPick:
            let base = try await manager.mergeBaseOfBranch(rec)
            let n = try await main.run(["rev-list", "--count", "\(base)..refs/heads/\(rec.branch)"]).trimmingCharacters(in: .whitespacesAndNewlines)
            if (Int(n) ?? 0) > 0 { try await main.run(["cherry-pick", "\(base)..refs/heads/\(rec.branch)"]) }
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
