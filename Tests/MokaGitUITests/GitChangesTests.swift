import XCTest
import MokaGit
@testable import MokaGitUI

/// Partial commits, the history of a file and conflicts, against real repositories.
final class GitChangesTests: XCTestCase {
    private var dir = ""
    private var ops: GitOperations!

    override func setUp() async throws {
        let base = NSTemporaryDirectory() + "moka-git-changes-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        dir = (base as NSString).resolvingSymlinksInPath
        ops = GitOperations(root: dir)
        for a in [["init", "-q", "-b", "main"], ["config", "user.email", "t@example.com"], ["config", "user.name", "Tester"],
                  ["config", "commit.gpgsign", "false"]] { try await ops.git(a) }
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(atPath: dir) }

    private func write(_ name: String, _ text: String) throws { try text.write(toFile: dir + "/" + name, atomically: true, encoding: .utf8) }
    private func read(_ name: String) -> String? { try? String(contentsOfFile: dir + "/" + name, encoding: .utf8) }
    private func commit(_ name: String, _ text: String, _ message: String) async throws {
        try write(name, text)
        try await ops.stage([name])
        try await ops.commit(message: message)
    }
    /// main and feature both changed a.txt; feature is not merged yet.
    private func diverge() async throws {
        try await commit("a.txt", "1\n2\n3\n", "base")
        try await ops.createBranch(name: "feature")
        try await commit("a.txt", "1\ntheirs\n3\n", "feature change")
        try await ops.checkout(branch: "main")
        try await commit("a.txt", "1\nmine\n3\n", "main change")
    }
    private func failing(_ work: () async throws -> Void) async { do { try await work(); XCTFail("stops at the conflict") } catch {} }

    // MARK: Part of a file

    func testPartOfAFileIsCommittedAndTheRestStays() async throws {
        try await commit("a.sh", "a\nb\nc\n", "first")
        try await ops.git(["update-index", "--chmod=+x", "a.sh"])
        try await ops.commit(message: "runs")
        try write("a.sh", "A\nb\nC\n")
        try await ops.stagePartially("a.sh", text: "A\nb\nc\n")
        let staged = await ops.versionAt(ref: "", path: "a.sh")
        XCTAssertEqual(staged, "A\nb\nc\n")
        XCTAssertEqual(read("a.sh"), "A\nb\nC\n", "the file itself is not touched")
        let mode = try await ops.git(["ls-files", "--stage", "--", "a.sh"])
        XCTAssertTrue(mode.hasPrefix("100755 "), mode)
        try await ops.commit(message: "part")
        let head = await ops.fileAt(ref: "HEAD", path: "a.sh")
        XCTAssertEqual(head, "A\nb\nc\n")
        let left = try await ops.status()
        XCTAssertEqual(left.map(\.worktree), ["M"])
    }

    func testPartOfANewFile() async throws {
        try await commit("a.txt", "a\n", "first")
        try write("new file.txt", "x\ny\n")
        try await ops.stagePartially("new file.txt", text: "x\n")
        let entry = try await ops.status().first
        XCTAssertEqual(entry.map { "\($0.index)\($0.worktree)" }, "AM")
        XCTAssertEqual(read("new file.txt"), "x\ny\n")
    }

    func testWindowsEndingsOnDiskOnlyDoNotReachTheIndex() async throws {
        try await commit(".gitattributes", "*.txt text eol=crlf\n", "attributes")
        try await commit("a.txt", "a\r\nb\r\n", "first")
        try write("a.txt", "A\r\nb\r\nc\r\n")
        try await ops.stagePartially("a.txt", text: "A\nb\n")
        let staged = await ops.versionAt(ref: "", path: "a.txt")
        XCTAssertEqual(staged, "A\nb\n")
    }

    func testFilesThatCannotBeSplit() async throws {
        try await commit(".gitattributes", "*.bin filter=lfs\n", "attributes")
        try write("a.bin", "x\n"); try write("a.txt", "x\n")
        try Data([0xFF, 0xFE, 0x0A]).write(to: URL(fileURLWithPath: dir + "/latin.txt"))
        try FileManager.default.createSymbolicLink(atPath: dir + "/link", withDestinationPath: "a.txt")
        for (name, can) in [("a.txt", true), ("a.bin", false), ("latin.txt", false), ("link", false), ("gone.txt", false)] {
            let answer = await ops.canStagePartially(name)
            XCTAssertEqual(answer, can, name)
        }
    }

    // MARK: History

    func testHistoryFollowsRenames() async throws {
        let text = (1...20).map { "line \($0)\n" }.joined()
        try await commit("old name.txt", text, "one")
        try await commit("other.txt", "x\n", "unrelated")
        try await ops.git(["mv", "old name.txt", "new.txt"])
        try await ops.commit(message: "two\n\nwith a body")
        try await commit("new.txt", text + "more\n", "three")
        let all = try await ops.fileHistory("new.txt", limit: 10)
        XCTAssertEqual(all.map(\.commit.subject), ["three", "two", "one"])
        XCTAssertEqual(all.map(\.file.path), ["new.txt", "new.txt", "old name.txt"])
        XCTAssertEqual(all.map(\.file.oldPath), [nil, "old name.txt", nil])
        XCTAssertEqual(all.map(\.file.kind), [.modified, .renamed, .added])
        XCTAssertEqual(all[1].commit.body, "with a body")
        let two = try await ops.fileHistory("new.txt", limit: 2)
        XCTAssertEqual(two.count, 2)

        // Renamed and not committed yet: the history is the one of the name it had.
        try await ops.git(["mv", "new.txt", "newest.txt"])
        let renamed = try await ops.fileHistory(dir + "/newest.txt", limit: 10)
        XCTAssertEqual(renamed.count, 3)
        try write("fresh.txt", "x\n")
        let none = try await ops.fileHistory("fresh.txt", limit: 10)
        XCTAssertEqual(none.count, 0)
    }

    // MARK: Conflicts

    func testAMergeIsResolvedAndGoesOn() async throws {
        try await diverge()
        let quiet = await ops.operation()
        XCTAssertNil(quiet)
        await failing { try await ops.merge(branch: "feature") }
        let operation = await ops.operation()
        XCTAssertEqual(operation, GitOperation(kind: .merge, name: "feature"))
        let entry = try await ops.status().first
        XCTAssertEqual(entry?.isConflicted, true)
        XCTAssertEqual(ConflictText.conflicts(in: read("a.txt") ?? "").count, 1)
        try write("a.txt", "1\nboth\n3\n")
        try await ops.stage(["a.txt"])
        try await ops.continueOperation(.merge)
        let after = await ops.operation()
        XCTAssertNil(after)
        let head = try await ops.log(limit: 1).first
        XCTAssertEqual(head?.parents.count, 2)
        XCTAssertEqual(head?.subject, "Merge branch 'feature'")
    }

    func testAMergeIsAborted() async throws {
        try await diverge()
        await failing { try await ops.merge(branch: "feature") }
        try await ops.abortOperation(.merge)
        XCTAssertEqual(read("a.txt"), "1\nmine\n3\n")
        let after = await ops.operation()
        XCTAssertNil(after)
    }

    func testARebaseNamesItsBranchAndItsStep() async throws {
        try await diverge()
        try await ops.checkout(branch: "feature")
        await failing { try await ops.git(["rebase", "main"]) }
        let operation = await ops.operation()
        XCTAssertEqual(operation, GitOperation(kind: .rebase, name: "feature", step: 1, steps: 1))
        try write("a.txt", "1\nboth\n3\n")
        try await ops.stage(["a.txt"])
        try await ops.continueOperation(.rebase)
        let subjects = try await ops.log(limit: 5).map(\.subject)
        XCTAssertEqual(subjects, ["feature change", "main change", "base"])
        let branch = await ops.currentBranch()
        XCTAssertEqual(branch, "feature")
    }

    /// Taking your own side whole leaves nothing of the commit: Git wants to be told to skip it.
    func testACherryPickThatBecomesEmptyEnds() async throws {
        try await diverge()
        await failing { try await ops.git(["cherry-pick", "feature"]) }
        let operation = await ops.operation()
        XCTAssertEqual(operation, GitOperation(kind: .cherryPick, name: "feature change"))
        try await ops.resolve("a.txt", taking: .ours)
        XCTAssertEqual(read("a.txt"), "1\nmine\n3\n")
        try await ops.continueOperation(.cherryPick)
        let after = await ops.operation()
        XCTAssertNil(after)
        let first = try await ops.log(limit: 1).first?.subject
        XCTAssertEqual(first, "main change")
    }

    func testAFileOneSideDeleted() async throws {
        try await commit("a.txt", "1\n", "base"); try await commit("b.txt", "1\n", "base 2")
        try await ops.createBranch(name: "feature")
        try await ops.git(["rm", "-q", "a.txt"]); try await ops.commit(message: "delete a")
        try await commit("b.txt", "theirs\n", "change b")
        try await ops.checkout(branch: "main")
        try await commit("a.txt", "mine\n", "change a")
        try await ops.git(["rm", "-q", "b.txt"]); try await ops.commit(message: "delete b")
        await failing { try await ops.merge(branch: "feature") }
        let kinds = try await ops.status().filter(\.isConflicted).map { [$0.path, "\($0.deletedBy.map { "\($0)" } ?? "nobody")"] }
        XCTAssertEqual(kinds, [["a.txt", "theirs"], ["b.txt", "ours"]])
        try await ops.resolve("a.txt", taking: .theirs)
        XCTAssertNil(read("a.txt"), "their side has no such file")
        try await ops.resolve("b.txt", taking: .theirs)
        XCTAssertEqual(read("b.txt"), "theirs\n")
        let left = try await ops.status().filter(\.isConflicted)
        XCTAssertEqual(left, [])
    }

    func testAConflictInAnotherWorktreeIsItsOwn() async throws {
        try await diverge()
        let other = dir + "-other"
        defer { try? FileManager.default.removeItem(atPath: other) }
        try await ops.git(["worktree", "add", "-q", "-b", "second", other, "main"])
        await failing { try await GitOperations(root: other).merge(branch: "feature") }
        let here = await ops.operation(), there = await GitOperations(root: other).operation()
        XCTAssertNil(here)
        XCTAssertEqual(there?.kind, .merge)
    }
}
