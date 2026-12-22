import XCTest
@testable import MokaGit

final class GitTests: XCTestCase {
    var tmp: String!

    override func setUp() {
        tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mokagit-\(UUID().uuidString)").resolvingSymlinksInPath().path
        try? FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(atPath: tmp) }

    @discardableResult
    func git(_ args: [String], _ cwd: String) async throws -> String {
        try await GitRepository.git(["-c", "user.name=T", "-c", "user.email=t@t.t", "-c", "init.defaultBranch=main", "-c", "protocol.file.allow=always"] + args, cwd: cwd)
    }
    func write(_ rel: String, _ s: String, in dir: String) throws {
        let p = (dir as NSString).appendingPathComponent(rel)
        try FileManager.default.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try s.write(toFile: p, atomically: true, encoding: .utf8)
    }
    func makeRepo(_ name: String = "proj") async throws -> String {
        let d = (tmp as NSString).appendingPathComponent(name)
        try FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
        try await git(["init", "-q"], d)
        try write("a.txt", "one\ntwo\nthree\n", in: d)
        try write("sub/b.txt", "b\n", in: d)
        try await git(["add", "."], d)
        try await git(["commit", "-q", "-m", "init"], d)
        return d
    }
    func disc(_ p: String) async throws -> GitRepository {
        let r = await GitRepository.discover(path: p)
        return try XCTUnwrap(r)
    }
    func real(_ p: String) -> String {
        let r = URL(fileURLWithPath: p).resolvingSymlinksInPath().path
        return r.hasPrefix("/private/") ? String(r.dropFirst(8)) : r
    }

    func testDiscoverFromSubfolderAndWorktree() async throws {
        let d = try await makeRepo()
        let a = await GitRepository.discover(path: d + "/sub")
        let repo = try XCTUnwrap(a)
        XCTAssertEqual(real(repo.worktreeRoot), real(d))
        XCTAssertEqual(real(repo.mainWorktreePath), real(d))
        let wt = (tmp as NSString).appendingPathComponent("wt1")
        _ = try await repo.createWorktree(WorktreeCreateRequest(mode: .newBranch(name: "feat", base: "main"), path: wt), settings: ProjectSettings())
        let b = await GitRepository.discover(path: wt)
        let repo2 = try XCTUnwrap(b)
        XCTAssertEqual(real(repo2.worktreeRoot), real(wt))
        XCTAssertEqual(real(repo2.commonDir), real(repo.commonDir))
        XCTAssertEqual(real(repo2.mainWorktreePath), real(d))
        let none = await GitRepository.discover(path: tmp)
        XCTAssertNil(none)
    }

    func testListDetachedLocked() async throws {
        let d = try await makeRepo()
        let repo = try await disc(d)
        let w1 = (tmp as NSString).appendingPathComponent("w1")
        let w2 = (tmp as NSString).appendingPathComponent("w2")
        _ = try await repo.createWorktree(WorktreeCreateRequest(mode: .detached("HEAD"), path: w1), settings: ProjectSettings())
        _ = try await repo.createWorktree(WorktreeCreateRequest(mode: .newBranch(name: "x", base: "main"), path: w2), settings: ProjectSettings())
        try await git(["worktree", "lock", "--reason", "r", w2], d)
        let list = try await repo.worktrees()
        XCTAssertEqual(list.count, 3)
        XCTAssertTrue(list[0].isMain)
        XCTAssertEqual(list[0].branch, "main")
        let det = try XCTUnwrap(list.first { real($0.path) == real(w1) })
        XCTAssertTrue(det.isDetached); XCTAssertNil(det.branch); XCTAssertEqual(det.displayName.count, 7)
        let locked = try XCTUnwrap(list.first { real($0.path) == real(w2) })
        XCTAssertTrue(locked.isLocked); XCTAssertEqual(locked.displayName, "x")
    }

    func testParseWorktreesText() {
        let t = "worktree /a\nHEAD abc\nbranch refs/heads/main\n\nworktree /b\nHEAD def\ndetached\nlocked why\nprunable gone\n\n"
        let l = GitRepository.parseWorktrees(t)
        XCTAssertEqual(l.count, 2)
        XCTAssertTrue(l[1].isLocked && l[1].isPrunable && l[1].isDetached && !l[1].isMain)
    }

    func testCreateModesAndRemoteAndRemove() async throws {
        let d = try await makeRepo()
        let repo = try await disc(d)
        try await git(["branch", "existing"], d)
        let p1 = tmp + "/e"
        let w = try await repo.createWorktree(WorktreeCreateRequest(mode: .existingBranch("existing"), path: p1), settings: ProjectSettings())
        XCTAssertEqual(w.branch, "existing")

        // remote
        let remote = tmp + "/origin.git"
        try await git(["init", "-q", "--bare", remote], tmp)
        try await git(["remote", "add", "origin", remote], d)
        try await git(["branch", "feature-x"], d)
        try await git(["push", "-q", "origin", "feature-x"], d)
        try await git(["branch", "-D", "feature-x"], d)
        try await git(["fetch", "-q", "origin"], d)
        let rb = try await repo.remoteBranches()
        XCTAssertTrue(rb.contains("origin/feature-x"))
        XCTAssertFalse(rb.contains { $0.hasSuffix("HEAD") })
        let p2 = tmp + "/r"
        let w2 = try await repo.createWorktree(WorktreeCreateRequest(mode: .remoteBranch("origin/feature-x"), path: p2), settings: ProjectSettings())
        XCTAssertEqual(w2.branch, "feature-x")
        let lb = try await repo.localBranches()
        XCTAssertTrue(lb.contains("feature-x"))
        let cb = await repo.currentBranch(in: p2)
        XCTAssertEqual(cb, "feature-x")
        let st = try await repo.status(in: p2)
        XCTAssertEqual(st.upstream, "origin/feature-x")

        try await repo.removeWorktree(path: p1, force: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: p1))
        let list = try await repo.worktrees()
        XCTAssertEqual(list.count, 2)
        try await repo.prune()

        do {
            _ = try await repo.createWorktree(WorktreeCreateRequest(mode: .existingBranch("nope"), path: tmp + "/z"), settings: ProjectSettings())
            XCTFail("expected error")
        } catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
    }

    func testDefaultPath() async throws {
        let d = try await makeRepo("myrepo")
        let repo = try await disc(d)
        let p = repo.defaultWorktreePath(branch: "feature/cart", settings: ProjectSettings())
        XCTAssertEqual(real(p), real(tmp + "/myrepo.worktrees/feature-cart"))
        var s = ProjectSettings(); s.worktreeDirectory = "wts"
        XCTAssertEqual(real(repo.defaultWorktreePath(branch: "a/b", settings: s)), real(tmp + "/wts/a-b"))
        s.worktreeDirectory = "/abs/dir"
        XCTAssertEqual(repo.defaultWorktreePath(branch: "a", settings: s), "/abs/dir/a")
    }

    func testCopyUntracked() async throws {
        let d = try await makeRepo()
        let repo = try await disc(d)
        try write(".env", "A=1", in: d)
        try write(".env.local", "B=1", in: d)
        try write("config/x.json", "{}", in: d)
        let dest = tmp + "/dest"
        try FileManager.default.createDirectory(atPath: dest, withIntermediateDirectories: true)
        try write(".env.local", "KEEP", in: dest)
        let copied = try repo.copyUntrackedFiles([".env", ".env.*", "config/*.json", "missing"], to: dest)
        XCTAssertEqual(Set(copied), [".env", "config/x.json"])
        XCTAssertEqual(try String(contentsOfFile: dest + "/.env.local"), "KEEP")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest + "/config/x.json"))
    }

    func testStatus() async throws {
        let d = try await makeRepo()
        let repo = try await disc(d)
        try write("a.txt", "changed\n", in: d)
        try write("new.txt", "n", in: d)
        try write("staged.txt", "s", in: d)
        try await git(["add", "staged.txt"], d)
        try await git(["mv", "sub/b.txt", "sub/c.txt"], d)
        var st = try await repo.status(in: d)
        XCTAssertEqual(st.branch, "main")
        XCTAssertEqual(st.files["a.txt"], .modified)
        XCTAssertEqual(st.files["new.txt"], .untracked)
        XCTAssertEqual(st.files["staged.txt"], .added)
        XCTAssertEqual(st.files["sub/c.txt"], .renamed)
        XCTAssertEqual(st.changedCount, 4)

        let remote = tmp + "/o.git"
        try await git(["init", "-q", "--bare", remote], tmp)
        try await git(["remote", "add", "origin", remote], d)
        try await git(["push", "-q", "-u", "origin", "main"], d)
        try await git(["add", "a.txt"], d)
        try await git(["commit", "-q", "-m", "two"], d)
        st = try await repo.status(in: d)
        XCTAssertEqual(st.ahead, 1); XCTAssertEqual(st.behind, 0); XCTAssertEqual(st.upstream, "origin/main")
    }

    func testHeadContent() async throws {
        let d = try await makeRepo()
        let repo = try await disc(d)
        try write("a.txt", "zzz\n", in: d)
        try write("u.txt", "u", in: d)
        let h = await repo.headContent(of: d + "/a.txt")
        XCTAssertEqual(h, "one\ntwo\nthree\n")
        let hs = await repo.headContent(of: d + "/sub/b.txt")
        XCTAssertEqual(hs, "b\n")
        let hu = await repo.headContent(of: d + "/u.txt")
        XCTAssertNil(hu)
    }

    func testSetupCommand() async throws {
        let r = try await runSetupCommand("echo hi > f.txt && cat f.txt", in: tmp)
        XCTAssertTrue(r.succeeded); XCTAssertEqual(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "hi")
    }

    // MARK: lineChanges
    func lc(_ o: String?, _ n: String) -> [LineChange] { GitRepository.lineChanges(old: o, new: n) }

    func testLineChanges() {
        let base = "a\nb\nc\nd\n"
        XCTAssertEqual(lc(base, base), [])
        XCTAssertEqual(lc(base, "x\na\nb\nc\nd\n"), [LineChange(line: 0, count: 1, kind: .added)])
        XCTAssertEqual(lc(base, "a\nb\nx\ny\nc\nd\n"), [LineChange(line: 2, count: 2, kind: .added)])
        XCTAssertEqual(lc(base, base + "e\n"), [LineChange(line: 4, count: 1, kind: .added)])
        XCTAssertEqual(lc(base, "a\nc\nd\n"), [LineChange(line: 1, count: 0, kind: .deleted)])
        XCTAssertEqual(lc(base, "b\nc\nd\n"), [LineChange(line: 0, count: 0, kind: .deleted)])
        XCTAssertEqual(lc(base, "a\nB\nc\nd\n"), [LineChange(line: 1, count: 1, kind: .modified)])
        XCTAssertEqual(lc(base, "A\nb\nc\nd\nE\nF\n"),
                       [LineChange(line: 0, count: 1, kind: .modified), LineChange(line: 4, count: 2, kind: .added)])
        XCTAssertEqual(lc(base, "a\nc\nZ\n"),
                       [LineChange(line: 1, count: 0, kind: .deleted), LineChange(line: 2, count: 1, kind: .modified)])
        XCTAssertEqual(lc(nil, "a\nb\n"), [LineChange(line: 0, count: 2, kind: .added)])
        XCTAssertEqual(lc(nil, ""), [])
        XCTAssertEqual(lc("a\n", ""), [LineChange(line: 0, count: 0, kind: .deleted)])
    }

    func testLineChangesPerf() {
        let old = (0..<5000).map { "line \($0)" }
        var new = old
        new.insert("inserted", at: 100)
        new.remove(at: 2000)
        new[4000] = "changed"
        let o = old.joined(separator: "\n") + "\n", n = new.joined(separator: "\n") + "\n"
        let start = Date()
        let r = lc(o, n)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.0)
        XCTAssertEqual(r.count, 3)
        // fully different
        let other = (0..<5000).map { "other \($0)" }.joined(separator: "\n")
        let s2 = Date()
        _ = lc(o, other)
        XCTAssertLessThan(Date().timeIntervalSince(s2), 2.0)
    }
}

final class FileCountTests: XCTestCase {
    func testCountsNameRenamedAndBinaryFiles() {
        let out = GitPatch.fileCounts("3\t1\tsrc/a b.php\0" + "0\t2\t\0old\tname.txt\0new.txt\0" + "-\t-\tlogo.png\0")
        XCTAssertEqual(out.map(\.path), ["src/a b.php", "new.txt", "logo.png"])
        XCTAssertEqual(out.map(\.oldPath), [nil, "old\tname.txt", nil])
        XCTAssertEqual(out.map(\.added), [3, 0, nil])
        XCTAssertEqual(out.map(\.isBinary), [false, false, true])
        XCTAssertEqual(GitPatch.fileCounts(""), [])
    }
}
