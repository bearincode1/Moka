import XCTest
import IDEmCore
import IDEmGit
import IDEmGitUI
@testable import IDEmAgents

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
        try await git(["show", "--name-only", "--format=", "HEAD"], cwd: wt).split(separator: "\n").map(String.init).sorted()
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
        do { try await f.commitPending(id, message: "work"); XCTFail("must throw") } catch {}
        try? FileManager.default.removeItem(atPath: lock)
        let after = try await git(["rev-parse", "HEAD"], cwd: wt)
        XCTAssertEqual(after, head, "nothing committed")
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
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        var sawActive: Bool?
        var g = f
        g.afterStageAll = { sawActive = self.rec(m, id)?.status.isActive }
        try? await g.commitPending(id, message: "w")
        if let sawActive { XCTAssertFalse(sawActive, "the agent was stopped before staging") }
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
}
