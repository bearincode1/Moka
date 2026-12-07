import XCTest
import MokaCore
import MokaGit
import MokaGitUI
@testable import MokaAgents

/// Regression tests for the residual re-review findings: exactly the copied credential files are excluded, fail closed.
@MainActor
final class ResidualFixTests: XCTestCase {
    private var tempRoot = ""
    private var repo = ""
    private var storeDir = ""
    private var managers: [SessionManager] = []

    override func setUp() async throws {
        tempRoot = canonicalPath(NSTemporaryDirectory() + "rf-\(UUID().uuidString)")
        repo = tempRoot + "/proj"
        storeDir = tempRoot + "/store"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: storeDir, withIntermediateDirectories: true)
        for args in [["init", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@example.com"],
                     ["config", "commit.gpgsign", "false"]] {
            _ = try await Shell.output("git", args, cwd: repo)
        }
        try "hello\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        _ = try await git(["add", "-A"]); _ = try await git(["commit", "-m", "init"])
    }

    override func tearDown() async throws {
        for m in managers { m.shutdown() }
        managers = []
        try? await Task.sleep(nanoseconds: 300_000_000)
        try? FileManager.default.removeItem(atPath: tempRoot)
    }

    private func manager(copy: [String]? = nil, limit: Int = 6, scenario: String = "basic") throws -> SessionManager {
        let path = try XCTUnwrap(Bundle.module.path(forResource: "fake_acp_agent", ofType: "py", inDirectory: "Fixtures"))
        let p = AgentProfile(id: "fake", name: "Fake", icon: "x", command: "/usr/bin/env", args: ["python3", path, scenario])
        var s = AppSettings(); s.maxConcurrentAgents = limit
        var ps = ProjectSettings()
        if let copy { ps.worktreeCopyFiles = copy }
        let m = SessionManager(projectRoot: repo, store: SessionStore(directory: URL(fileURLWithPath: storeDir)),
                               settings: s, projectSettings: ps, profiles: [p])
        managers.append(m)
        return m
    }

    private func waitFor(_ what: String, timeout: Double = 15, _ cond: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { XCTFail("timeout waiting for \(what)"); throw CancellationError() }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    private func rec(_ m: SessionManager, _ id: UUID) -> AgentSessionRecord? { m.sessions.first { $0.id == id } }
    private func git(_ args: [String], cwd: String? = nil) async throws -> String { try await Shell.output("git", args, cwd: cwd ?? repo) }

    private func finishedSession(_ m: SessionManager) async throws -> UUID {
        let id = try await m.start(title: "Add a file", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("done") { self.rec(m, id)?.status == .doneUnreviewed }
        return id
    }

    private func committed(_ wt: String) async throws -> [String] {
        try await git(["show", "--name-only", "--no-renames", "--format=", "HEAD"], cwd: wt).split(separator: "\n").map(String.init).sorted()
    }

    // MARK: 1 globs

    func testGlobCopiedFileIsExcludedEverywhere() async throws {
        try "KEY\n".write(toFile: repo + "/secret.pem", atomically: true, encoding: .utf8)
        let m = try manager(copy: ["*.pem"]); let id = try await finishedSession(m)
        let r = try XCTUnwrap(rec(m, id)); let wt = r.worktreePath
        XCTAssertEqual(r.copiedPaths, ["secret.pem"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: wt + "/secret.pem"))
        XCTAssertEqual(m.pendingFiles(id).map(\.path), ["a.php"])
        let review = try String(contentsOfFile: storeDir + "/\(id.uuidString)/review.json", encoding: .utf8)
        XCTAssertFalse(review.contains("secret.pem"))
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        let listed = try await f.pendingPaths(r)
        XCTAssertEqual(listed, ["a.php"])
        try await f.commitPending(id, message: "work", expectedFiles: listed)
        let files = try await committed(wt)
        XCTAssertEqual(files, ["a.php"])
        _ = try await f.run(id, .mergeLocally(strategy: .merge), removeWorktree: false)   // not blocked by the leftover .pem
        let tracked = try await git(["ls-files"])
        XCTAssertFalse(tracked.contains("secret.pem"))
    }

    func testSharedMatcherFollowsCopyRules() {
        XCTAssertTrue(GitRepository.matchesCopyPattern("config/prod.key", patterns: ["config/*.key"]))
        XCTAssertFalse(GitRepository.matchesCopyPattern("other/prod.key", patterns: ["config/*.key"]))
        XCTAssertTrue(GitRepository.matchesCopyPattern(".env", patterns: [" ./.env "]))
        XCTAssertFalse(GitRepository.matchesCopyPattern(".env", patterns: ["../.env", "/.env"]))
        XCTAssertTrue(GitRepository.matchesCopyPattern("a.pem", patterns: ["?.pem"]))
        XCTAssertFalse(GitRepository.matchesCopyPattern("ab.pem", patterns: ["?.pem"]))
    }

    func testOldRecordsDecodeWithoutCopiedPathsAndFallBackToPatterns() throws {
        let r = AgentSessionRecord(title: "t", profileID: "p", worktreePath: "/w", branch: "b", baseBranch: "main")
        let old = try JSONDecoder().decode(AgentSessionRecord.self, from: JSONEncoder().encode(r))
        XCTAssertNil(old.copiedPaths)
        let m = try manager(copy: ["*.pem"])
        XCTAssertTrue(m.copiedFiles(old).contains("x.pem"))
        XCTAssertFalse(m.copiedFiles(old).contains("x.txt"))
    }

    // MARK: 2 tracked files

    func testTrackedAuthJsonEditedByAgentIsReviewedAndCommitted() async throws {
        try "{\"a\":1}\n".write(toFile: repo + "/auth.json", atomically: true, encoding: .utf8)
        _ = try await git(["add", "auth.json"]); _ = try await git(["commit", "-m", "auth"])
        let m = try manager(); let id = try await finishedSession(m)
        let r = try XCTUnwrap(rec(m, id)); let wt = r.worktreePath
        XCTAssertEqual(r.copiedPaths, [], "a tracked file is never copied")
        try "{\"a\":2}\n".write(toFile: wt + "/auth.json", atomically: true, encoding: .utf8)
        await m.refreshReview(id)
        XCTAssertEqual(m.pendingFiles(id).map(\.path), ["a.php", "auth.json"])
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        let listed = try await f.pendingPaths(r)
        XCTAssertEqual(listed, ["a.php", "auth.json"])
        try await f.commitPending(id, message: "work", expectedFiles: listed)
        let files = try await committed(wt)
        XCTAssertEqual(files, ["a.php", "auth.json"])
    }

    // MARK: 3 fail closed

    func testFailingUnstageCommitsNothingAndThrows() async throws {
        try "SECRET=1\n".write(toFile: repo + "/.env", atomically: true, encoding: .utf8)
        let m = try manager(); let id = try await finishedSession(m)
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        let head = try await git(["rev-parse", "HEAD"], cwd: wt)
        var f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        let lock = try await git(["rev-parse", "--absolute-git-dir"], cwd: wt).trimmingCharacters(in: .whitespacesAndNewlines) + "/index.lock"
        f.afterStageAll = { FileManager.default.createFile(atPath: lock, contents: Data()) }   // the unstage must now fail
        f.beforeAbortReset = { try? FileManager.default.removeItem(atPath: lock) }            // let the cleanup succeed
        do { try await f.commitPending(id, message: "work"); XCTFail("must throw") }
        catch { XCTAssertTrue(error.localizedDescription.contains("index.lock"), error.localizedDescription) }
        let after = try await git(["rev-parse", "HEAD"], cwd: wt)
        XCTAssertEqual(after, head, "nothing committed")
        let staged = try await git(["diff", "--cached", "--name-only"], cwd: wt)
        XCTAssertEqual(staged, "", "the index is clean again")
    }

    func testStagedSetDifferingFromDisplayedListAborts() async throws {
        let m = try manager(); let id = try await finishedSession(m)
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        let head = try await git(["rev-parse", "HEAD"], cwd: wt)
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        try "x\n".write(toFile: wt + "/late.txt", atomically: true, encoding: .utf8)   // appeared after the sheet listed files
        do { try await f.commitPending(id, message: "work", expectedFiles: ["a.php"]); XCTFail("must throw") }
        catch { XCTAssertTrue(error.localizedDescription.contains("late.txt"), error.localizedDescription) }
        let after = try await git(["rev-parse", "HEAD"], cwd: wt)
        XCTAssertEqual(after, head)
        let staged = try await git(["diff", "--cached", "--name-only"], cwd: wt)
        XCTAssertEqual(staged, "", "everything unstaged again")
    }

    func testCommitPendingStopsAgentBeforeStaging() async throws {
        let m = try manager(scenario: "permission")
        let id = try await m.start(title: "x", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("active") { self.rec(m, id)?.status.isActive ?? false }
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        try "x\n".write(toFile: wt + "/pending.txt", atomically: true, encoding: .utf8)
        var g = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        var sawActive: Bool?
        g.afterStageAll = { sawActive = self.rec(m, id)?.status.isActive }
        try await g.commitPending(id, message: "w")
        XCTAssertEqual(sawActive, false, "afterStageAll must run, with the agent already stopped")
    }

    // MARK: 4 squash message stays true

    func testSquashBlockedByTrackedModifiedEnvInMainCheckout() async throws {
        try "A=1\n".write(toFile: repo + "/.env", atomically: true, encoding: .utf8)
        _ = try await git(["add", ".env"]); _ = try await git(["commit", "-m", "env"])
        let m = try manager(); let id = try await finishedSession(m)
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        try await f.commitPending(id, message: "work")
        try "A=mine\n".write(toFile: repo + "/.env", atomically: true, encoding: .utf8)
        do { _ = try await f.run(id, .mergeLocally(strategy: .squash), removeWorktree: false); XCTFail("must refuse") }
        catch { XCTAssertTrue(error.localizedDescription.contains("uncommitted changes"), error.localizedDescription) }
        XCTAssertEqual(try String(contentsOfFile: repo + "/.env", encoding: .utf8), "A=mine\n")
    }

    // MARK: 5 queued resume waiter

    func testStopResolvesQueuedResumeWaiter() async throws {
        let m = try manager(scenario: "load")
        var ids: [UUID] = []
        for i in 0..<2 { ids.append(try await m.start(title: "s\(i)", prompt: "go", attachments: [], profileID: "fake")) }
        try await waitFor("done") { ids.allSatisfy { self.rec(m, $0)?.status == .doneUnreviewed } }
        for id in ids { m.stop(id) }
        try await waitFor("stopped") { ids.allSatisfy { !(self.rec(m, $0)?.status.isActive ?? true) } }
        let m2 = try manager(scenario: "load")
        let first = Task { try await m2.resume(ids[0]) }
        let second = Task { try? await m2.resume(ids[1]) }
        try await Task.sleep(nanoseconds: 20_000_000)
        m2.stop(ids[1])
        var finished = false
        Task { _ = await second.value; finished = true }
        try await waitFor("queued resume resolved") { finished }
        _ = try? await first.value
    }

    // MARK: 6 process group latched on exit

    func testGroupGoneLatchedAtExit() async throws {
        let c = try JSONRPCConnection(executable: "/bin/sleep", args: ["0.3"], cwd: NSTemporaryDirectory(), env: [:])
        var latched: Bool?
        c.onExit = { _, _ in latched = c.groupGone }
        try await waitFor("exit") { latched != nil }
        XCTAssertEqual(latched, true)
    }

    // MARK: Round 2: content gate

    private func bareOrigin() async throws -> String {
        let bare = tempRoot + "/origin.git"
        _ = try await Shell.output("git", ["init", "--bare", "-b", "main", bare], cwd: tempRoot)
        _ = try await git(["remote", "add", "origin", bare])
        _ = try await git(["push", "-u", "origin", "main"])
        return bare
    }

    /// A session whose worktree has the copied .env; `mutate` runs git commands in the worktree (the "agent" committing).
    private func gatedSession(_ mutate: (String) async throws -> Void) async throws -> (SessionManager, UUID, Finisher, String) {
        try "SECRET=1\n".write(toFile: repo + "/.env", atomically: true, encoding: .utf8)
        try "{\"k\":1}\n".write(toFile: repo + "/auth.json", atomically: true, encoding: .utf8)
        let m = try manager(); let id = try await finishedSession(m)
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        try await mutate(wt)
        return (m, id, Finisher(manager: m, mainWorktree: repo, backend: MockBackend()), wt)
    }

    private func assertPublishRefused(_ m: SessionManager, _ id: UUID, _ f: Finisher, bare: String, mentions: String) async throws {
        let before = try await Shell.output("git", ["branch", "--list"], cwd: bare)
        let mainHead = try await git(["rev-parse", "HEAD"])
        do { _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: false); XCTFail("push must be refused") }
        catch { XCTAssertTrue(error.localizedDescription.contains(mentions), error.localizedDescription)
                XCTAssertTrue(error.localizedDescription.contains("Nothing was pushed or merged")) }
        let after = try await Shell.output("git", ["branch", "--list"], cwd: bare)
        XCTAssertEqual(before, after, "origin unchanged")
        for strategy in [MergeStrategy.merge, .squash, .cherryPick] {
            do { _ = try await f.run(id, .mergeLocally(strategy: strategy), removeWorktree: false); XCTFail("\(strategy) must be refused") } catch {}
        }
        let mainAfter = try await git(["rev-parse", "HEAD"])
        XCTAssertEqual(mainHead, mainAfter, "project untouched")
    }

    func testCommittedCopiedEnvBlocksPublish() async throws {
        let bare = try await bareOrigin()
        let (m, id, f, _) = try await gatedSession { wt in
            _ = try await self.git(["add", "-f", "-A"], cwd: wt); _ = try await self.git(["commit", "-m", "agent"], cwd: wt)
        }
        try await assertPublishRefused(m, id, f, bare: bare, mentions: ".env")
    }

    func testCredentialCommittedThenDeletedStillBlocks() async throws {
        let bare = try await bareOrigin()
        let (m, id, f, _) = try await gatedSession { wt in
            _ = try await self.git(["add", "-f", ".env", "a.php"], cwd: wt); _ = try await self.git(["commit", "-m", "add"], cwd: wt)
            _ = try await self.git(["rm", "-q", "--cached", ".env"], cwd: wt); _ = try await self.git(["commit", "-m", "del"], cwd: wt)
        }
        try await assertPublishRefused(m, id, f, bare: bare, mentions: ".env")
    }

    func testRenamedCredentialIsCaughtByContent() async throws {
        let bare = try await bareOrigin()
        let (m, id, f, _) = try await gatedSession { wt in
            try FileManager.default.createDirectory(atPath: wt + "/config", withIntermediateDirectories: true)
            try FileManager.default.copyItem(atPath: wt + "/.env", toPath: wt + "/config/app.env")
            _ = try await self.git(["add", "config/app.env", "a.php"], cwd: wt); _ = try await self.git(["commit", "-m", "mv"], cwd: wt)
        }
        try await assertPublishRefused(m, id, f, bare: bare, mentions: "config/app.env")
    }

    func testCopiedAuthJsonUnderAnotherNameBlocks() async throws {
        let bare = try await bareOrigin()
        let (m, id, f, _) = try await gatedSession { wt in
            try FileManager.default.createDirectory(atPath: wt + "/fixtures", withIntermediateDirectories: true)
            try FileManager.default.copyItem(atPath: wt + "/auth.json", toPath: wt + "/fixtures/auth.json")
            _ = try await self.git(["add", "fixtures", "a.php"], cwd: wt); _ = try await self.git(["commit", "-m", "fx"], cwd: wt)
        }
        try await assertPublishRefused(m, id, f, bare: bare, mentions: "fixtures/auth.json")
    }

    func testUncommittedCredentialUnderAnotherNameIsNotCommitted() async throws {
        let (m, id, f, wt) = try await gatedSession { wt in
            try FileManager.default.copyItem(atPath: wt + "/.env", toPath: wt + "/app.env")
        }
        let head = try await git(["rev-parse", "HEAD"], cwd: wt)
        do { try await f.commitPending(id, message: "w"); XCTFail("must refuse") } catch {}
        let after = try await git(["rev-parse", "HEAD"], cwd: wt)
        XCTAssertEqual(head, after)
        let staged = try await git(["diff", "--cached", "--name-only"], cwd: wt)
        XCTAssertEqual(staged, "")
        _ = m
    }

    func testReviewShowsCommittedCredentialAsWarning() async throws {
        let (m, id, _, _) = try await gatedSession { wt in
            _ = try await self.git(["add", "-f", ".env"], cwd: wt); _ = try await self.git(["commit", "-m", "add"], cwd: wt)
        }
        await m.refreshReview(id)
        let entry = try XCTUnwrap(m.pendingFiles(id).first { $0.path == ".env" })
        XCTAssertNotNil(entry.warning)
        XCTAssertTrue(entry.warning?.contains("Finish is blocked") ?? false)
    }

    func testCleanSessionStillPushesAndMerges() async throws {
        let bare = try await bareOrigin()
        let (m, id, f, _) = try await gatedSession { _ in }
        try await f.commitPending(id, message: "work")
        _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: false)
        let branches = try await Shell.output("git", ["branch", "--list"], cwd: bare)
        XCTAssertTrue(branches.contains("agent/"), branches)
        _ = try await f.run(id, .mergeLocally(strategy: .squash), removeWorktree: false)
        let tracked = try await git(["ls-files"])
        XCTAssertTrue(tracked.contains("a.php")); XCTAssertFalse(tracked.contains(".env"))
        _ = m
    }

    // MARK: Round 2: renames and supersets

    func testRenamedFileIsCommittedAsDeleteAndAdd() async throws {
        try "old\n".write(toFile: repo + "/old.txt", atomically: true, encoding: .utf8)
        _ = try await git(["add", "old.txt"]); _ = try await git(["commit", "-m", "old"])
        let m = try manager(); let id = try await finishedSession(m)
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        _ = try await git(["mv", "old.txt", "new.txt"], cwd: wt)
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        let listed = try await f.pendingPaths(try XCTUnwrap(rec(m, id)))
        XCTAssertEqual(listed, ["a.php", "new.txt", "old.txt"])
        try await f.commitPending(id, message: "w", expectedFiles: listed)
        let files = try await committed(wt)
        XCTAssertEqual(files, ["a.php", "new.txt", "old.txt"])
    }

    func testShownButUnchangedFilesDoNotAbort() async throws {
        let m = try manager(); let id = try await finishedSession(m)
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        try await f.commitPending(id, message: "w", expectedFiles: ["a.php", "was-reverted.txt"])
        let files = try await committed(wt)
        XCTAssertEqual(files, ["a.php"])
    }

    // MARK: Round 2: minor

    func testInPlaceScanExcludesCopyPatterns() async throws {
        try "SECRET=1\n".write(toFile: repo + "/.env", atomically: true, encoding: .utf8)
        let m = try manager()
        let id = try await m.start(title: "inplace", prompt: "go", attachments: [], profileID: "fake", isolate: false)
        try await waitFor("done") { self.rec(m, id)?.status == .doneUnreviewed }
        await m.refreshReview(id)
        XCTAssertFalse(m.pendingFiles(id).contains { $0.path == ".env" })
        let review = try String(contentsOfFile: storeDir + "/\(id.uuidString)/review.json", encoding: .utf8)
        XCTAssertFalse(review.contains("SECRET"))
    }

    func testSquashWithNothingStagedDoesNotFail() async throws {
        try "x\n".write(toFile: repo + "/untracked-in-main.txt", atomically: true, encoding: .utf8)
        let m = try manager(); let id = try await m.start(title: "noop", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("done") { self.rec(m, id)?.status == .doneUnreviewed }
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        try? FileManager.default.removeItem(atPath: wt + "/a.php")   // the session changed nothing
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        _ = try await f.run(id, .mergeLocally(strategy: .squash), removeWorktree: false)
    }

    func testLiteralPathspecsInUnstage() async throws {
        // a copied file literally named "*.pem" must not unstage other files through glob expansion
        try "K\n".write(toFile: repo + "/*.pem", atomically: true, encoding: .utf8)
        let m = try manager(copy: ["*.pem"]); let id = try await finishedSession(m)
        let r = try XCTUnwrap(rec(m, id)); let wt = r.worktreePath
        XCTAssertEqual(r.copiedPaths, ["*.pem"])
        try "other\n".write(toFile: wt + "/other.pem", atomically: true, encoding: .utf8)
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        try await f.commitPending(id, message: "w")
        let files = try await committed(wt)
        XCTAssertEqual(files, ["a.php", "other.pem"])
    }

    func testCopyPatternNormalisation() {
        XCTAssertTrue(GitRepository.matchesCopyPattern("config/x.key", patterns: ["config/./x.key"]))
        XCTAssertTrue(GitRepository.matchesCopyPattern("config/x.key", patterns: ["config//x.key"]))
        XCTAssertTrue(GitRepository.matchesCopyPattern("config/./x.key", patterns: ["config/x.key"]))
        XCTAssertFalse(GitRepository.matchesCopyPattern("x.key", patterns: ["."]))
    }
}
