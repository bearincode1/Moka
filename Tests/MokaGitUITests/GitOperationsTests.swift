import XCTest
@testable import MokaGitUI

final class GitOperationsTests: XCTestCase {
    var dir = ""
    var ops: GitOperations!

    override func setUp() async throws {
        let base = NSTemporaryDirectory() + "moka-gitui-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        dir = (base as NSString).resolvingSymlinksInPath
        ops = GitOperations(root: dir)
        for a in [["init", "-q", "-b", "main"], ["config", "user.email", "t@example.com"], ["config", "user.name", "Tester"],
                  ["config", "commit.gpgsign", "false"]] {
            _ = try await ops.git(a)
        }
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(atPath: dir) }

    func write(_ name: String, _ text: String) throws {
        let p = dir + "/" + name
        try FileManager.default.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: p, atomically: true, encoding: .utf8)
    }

    func commitFile(_ name: String, _ text: String, _ msg: String) async throws {
        try write(name, text)
        try await ops.stage([name])
        try await ops.commit(message: msg)
    }

    /// Another git process (an agent's, an editor's) holding the index for a moment does not fail a commit.
    func testWriteWaitsForAnIndexLockHeldBriefly() async throws {
        try write("a.txt", "one\n")
        let lock = dir + "/.git/index.lock"
        FileManager.default.createFile(atPath: lock, contents: Data())
        Task.detached {
            try? await Task.sleep(nanoseconds: 400_000_000)
            try? FileManager.default.removeItem(atPath: lock)
        }
        try await ops.stageAll()
        try await ops.commit(message: "First")
        let log = try await ops.log(limit: 1)
        XCTAssertEqual(log.first?.subject, "First")
    }

    func testIndexLockThatStaysFailsWithGitsMessage() async throws {
        try write("a.txt", "one\n")
        FileManager.default.createFile(atPath: dir + "/.git/index.lock", contents: Data())
        GitOperations.lockRetryDelays = [0.01, 0.01]
        defer { GitOperations.lockRetryDelays = GitOperations.defaultLockRetryDelays }
        do {
            try await ops.stageAll()
            XCTFail("a lock that stays must fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("index.lock"), error.localizedDescription)
        }
    }

    func testStageUnstageCommitAndLog() async throws {
        try write("a.txt", "one\n")
        var st = try await ops.status()
        XCTAssertEqual(st.count, 1)
        XCTAssertTrue(st[0].isUntracked)
        try await ops.stage(["a.txt"])
        st = try await ops.status()
        XCTAssertTrue(st[0].isStaged)
        try await ops.unstage(["a.txt"])      // before first commit
        st = try await ops.status()
        XCTAssertTrue(st[0].isUntracked)
        try await ops.stage([dir + "/a.txt"])
        try await ops.commit(message: "First\n\nBody text")
        let log = try await ops.log(limit: 10)
        XCTAssertEqual(log.count, 1)
        XCTAssertEqual(log[0].subject, "First")
        XCTAssertEqual(log[0].body, "Body text")
        XCTAssertEqual(log[0].author, "Tester")
        XCTAssertTrue(log[0].refs.contains { $0.contains("main") })
        try write("a.txt", "two\n")
        st = try await ops.status()
        XCTAssertTrue(st[0].hasWorktreeChanges && !st[0].isStaged)
        try await ops.stage(["a.txt"])
        try await ops.unstage(["a.txt"])
        st = try await ops.status()
        XCTAssertTrue(st[0].hasWorktreeChanges && !st[0].isStaged)
    }

    func testAmend() async throws {
        try await commitFile("a.txt", "1\n", "Original")
        let last = await ops.lastCommitMessage()
        XCTAssertEqual(last, "Original")
        try await ops.commit(message: "Renamed", amend: true)
        let log = try await ops.log()
        XCTAssertEqual(log.count, 1)
        XCTAssertEqual(log[0].subject, "Renamed")
    }

    func testCommitFailureCarriesStderr() async throws {
        do { try await ops.commit(message: "nothing"); XCTFail("should throw") }
        catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
    }

    func testBranchesCheckoutMergeDelete() async throws {
        try await commitFile("a.txt", "1\n", "c1")
        try await ops.createBranch(name: "feature/x", from: nil, checkout: true)
        var cur = await ops.currentBranch()
        XCTAssertEqual(cur, "feature/x")
        try await commitFile("b.txt", "b\n", "c2")
        try await ops.checkout(branch: "main")
        cur = await ops.currentBranch()
        XCTAssertEqual(cur, "main")
        var br = try await ops.branches()
        XCTAssertEqual(Set(br.map(\.name)), ["main", "feature/x"])
        XCTAssertTrue(br.first { $0.name == "main" }!.isCurrent)
        try await ops.merge(branch: "feature/x")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir + "/b.txt"))
        try await ops.deleteBranch(name: "feature/x", force: false)
        br = try await ops.branches()
        XCTAssertEqual(br.map(\.name), ["main"])
        try await ops.createBranch(name: "other", from: "main", checkout: false)
        let log = try await ops.log(limit: 10, ref: "main..other")
        XCTAssertTrue(log.isEmpty)
    }

    func testStash() async throws {
        try await commitFile("a.txt", "1\n", "c1")
        try write("a.txt", "2\n")
        try write("new.txt", "n\n")
        try await ops.stash(message: "wip")
        var st = try await ops.status()
        XCTAssertTrue(st.isEmpty)
        let n = await ops.stashCount()
        XCTAssertEqual(n, 1)
        try await ops.stashPop()
        st = try await ops.status()
        XCTAssertEqual(st.count, 2)
    }

    func testShowFileAtDiffAndDiscard() async throws {
        try await commitFile("a.txt", "1\n", "c1")
        try await commitFile("sub/b.txt", "b\n", "c2")
        let log = try await ops.log()
        let files = try await ops.show(commit: log[0].sha)
        XCTAssertEqual(files, [ChangedFile(path: "sub/b.txt", oldPath: nil, kind: .added)])
        let root = try await ops.show(commit: log[1].sha)
        XCTAssertEqual(root.map(\.path), ["a.txt"])
        let at = await ops.fileAt(ref: log[1].sha, path: "a.txt")
        XCTAssertEqual(at, "1\n")
        let missing = await ops.fileAt(ref: log[1].sha, path: "sub/b.txt")
        XCTAssertNil(missing)
        try write("a.txt", "changed\n")
        let d = try await ops.diff(path: "a.txt", staged: false)
        XCTAssertTrue(d.contains("+changed"))
        try await ops.stage(["a.txt"])
        let idx = await ops.fileAt(ref: "", path: "a.txt")
        XCTAssertEqual(idx, "changed\n")
        let sd = try await ops.diff(path: "a.txt", staged: true)
        XCTAssertTrue(sd.contains("+changed"))
        try await ops.discard(["a.txt"])
        XCTAssertEqual(try String(contentsOfFile: dir + "/a.txt"), "1\n")
        try write("u.txt", "u")
        try await ops.discard(["u.txt"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/u.txt"))
        let hist = try await ops.log(path: "sub/b.txt")
        XCTAssertEqual(hist.count, 1)
    }

    func testBlame() async throws {
        try await commitFile("a.txt", "l1\nl2\n", "first")
        try await commitFile("a.txt", "l1\nl2\nl3\n", "second")
        let b = try await ops.blame(path: "a.txt")
        XCTAssertEqual(b.map(\.line), [0, 1, 2])
        XCTAssertEqual(b[0].summary, "first")
        XCTAssertEqual(b[0].sha, b[1].sha)
        XCTAssertEqual(b[2].summary, "second")
        XCTAssertEqual(b[2].author, "Tester")
        let viaController = try await BlameController.blame(path: dir + "/a.txt")
        XCTAssertEqual(viaController.count, 3)
    }

    func testBlameOfUnsavedContents() async throws {
        try await commitFile("a.txt", "l1\nl2\n", "first")
        let b = try await ops.blame(path: "a.txt", contents: "l1\nnew\nl2\n")
        XCTAssertEqual(b.map(\.line), [0, 1, 2])
        XCTAssertFalse(b[0].isUncommitted)
        XCTAssertTrue(b[1].isUncommitted)
        XCTAssertEqual(b[2].summary, "first")
        XCTAssertEqual(b[0].fullSha.count, 40)
        let viaController = try await BlameController.blame(path: dir + "/a.txt", contents: "l1\n")
        XCTAssertEqual(viaController.count, 1)
    }

    /// git exits before reading stdin for a path not in HEAD; a large buffer must not kill the app (SIGPIPE / EPIPE).
    func testBlameOfLargeUntrackedContentsFailsWithoutCrashing() async throws {
        try await commitFile("a.txt", "a\n", "first")
        let big = String(repeating: "x\n", count: 600_000)   // ~1.2 MB, far past a pipe buffer
        try write("big.txt", big)
        do {
            _ = try await ops.blame(path: "big.txt", contents: big)
            XCTFail("an untracked file has no blame")
        } catch {}
    }

    func testUpstreamAndPushPull() async throws {
        try await commitFile("a.txt", "1\n", "c1")
        let upstream = await ops.currentBranchUpstream()
        XCTAssertNil(upstream)
        let remote = dir + "-remote.git"
        defer { try? FileManager.default.removeItem(atPath: remote) }
        _ = try await GitRunner.run(["init", "-q", "--bare", remote], cwd: dir)
        _ = try await ops.git(["remote", "add", "origin", remote])
        try await ops.push()
        let up = await ops.currentBranchUpstream()
        XCTAssertEqual(up, "origin/main")
        let ab = await ops.aheadBehind()
        XCTAssertEqual(ab?.ahead, 0)
        try await commitFile("b.txt", "b", "c2")
        let ab2 = await ops.aheadBehind()
        XCTAssertEqual(ab2?.ahead, 1)
        try await ops.push()
        try await ops.fetch()
        try await ops.pull(rebase: true)
    }
}
