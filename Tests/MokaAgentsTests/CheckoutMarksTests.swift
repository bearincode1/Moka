import XCTest
import MokaCore
@testable import MokaAgents

/// Marks of a checkout's files, and going from one to another: what undoing a turn is made of.
@MainActor
final class CheckoutMarksTests: SessionGitTestCase {
    private var marks: CheckoutMarks { CheckoutMarks(root: repo, objects: tempRoot + "/objects", excluding: CopiedFileSet(paths: [".env"], patterns: [])) }

    private func write(_ path: String, _ text: String) throws { try write(path, Data(text.utf8)) }
    private func write(_ path: String, _ data: Data) throws {
        let url = URL(fileURLWithPath: repo + "/" + path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }
    private func text(_ path: String) -> String? { try? String(contentsOfFile: repo + "/" + path, encoding: .utf8) }
    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: repo + "/" + path) }
    private func remove(_ path: String) throws { try FileManager.default.removeItem(atPath: repo + "/" + path) }
    private func commit(_ message: String) async throws { try await git(["add", "-A"]); try await git(["commit", "-qm", message]) }
    private func status() async throws -> String { try await Shell.output("git", ["status", "--porcelain"], cwd: repo) }
    private func head() async throws -> String { try await git(["rev-parse", "HEAD"]) }
    private func subject() async throws -> String { try await git(["log", "-1", "--format=%s"]).trimmingCharacters(in: .newlines) }

    /// Marks the files, makes the changes, marks them again and goes back.
    @discardableResult
    private func undo(overwriting: Set<String> = [], since: () async throws -> Void = {},
                      _ turn: () async throws -> Void) async throws -> CheckoutMarks.Outcome {
        let before = try await marks.mark()
        try await turn()
        let after = try await marks.mark()
        try await since()
        return try await marks.move(marks.plan(from: after, to: before), overwriting: overwriting)
    }

    func testEveryKindOfChangeGoesBack() async throws {
        let binary = Data([0, 1, 2, 255, 0, 10])
        try write("edited.php", "one\n"); try write("deleted.php", "gone\n"); try write("image.bin", binary)
        try write("run.sh", "#!/bin/sh\n"); try write("dir/ñ and\ttab.txt", "odd\n")
        try FileManager.default.createSymbolicLink(atPath: repo + "/link", withDestinationPath: "edited.php")
        try await commit("files")
        try write("edited.php", "one\nmine, not committed\n")
        try write("mine.txt", "untracked\n")
        let mine = try await status()

        let done = try await undo {
            try write("edited.php", "agent\n"); try remove("deleted.php"); try write("image.bin", Data([9, 0, 9]))
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: repo + "/run.sh")
            try write("dir/ñ and\ttab.txt", "agent\n")
            try remove("link"); try FileManager.default.createSymbolicLink(atPath: repo + "/link", withDestinationPath: "run.sh")
            try write("mine.txt", "agent\n"); try write("new/deep/file.php", "new\n")
        }

        XCTAssertEqual(done.failures, [])
        XCTAssertEqual(done.files.count, 8)
        XCTAssertEqual(text("edited.php"), "one\nmine, not committed\n")
        XCTAssertEqual(text("deleted.php"), "gone\n")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: repo + "/image.bin")), binary)
        XCTAssertFalse(FileManager.default.isExecutableFile(atPath: repo + "/run.sh"))
        XCTAssertEqual(text("dir/ñ and\ttab.txt"), "odd\n")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: repo + "/link"), "edited.php")
        XCTAssertEqual(text("mine.txt"), "untracked\n")
        XCTAssertFalse(exists("new"), "the folders the turn made go with their files")
        let now = try await status()
        XCTAssertEqual(now, mine)
    }

    func testItGoesForwardAgain() async throws {
        try write("a.php", "one\n"); try await commit("a")
        let before = try await marks.mark()
        try write("a.php", "two\n"); try write("b.php", "new\n")
        let after = try await marks.mark()
        let undone = try await marks.move(marks.plan(from: after, to: before))
        XCTAssertEqual(text("a.php"), "one\n"); XCTAssertFalse(exists("b.php"))
        let redone = try await marks.move(marks.plan(from: undone.result, to: undone.now))
        XCTAssertEqual(redone.files, ["a.php", "b.php"])
        XCTAssertEqual(text("a.php"), "two\n"); XCTAssertEqual(text("b.php"), "new\n")
    }

    func testAFileChangedSinceIsKeptUnlessTheUserSaysSo() async throws {
        try write("a.php", "one\n"); try write("b.php", "one\n"); try await commit("a")
        let before = try await marks.mark()
        try write("a.php", "agent\n"); try write("b.php", "agent\n"); try write("c.php", "agent\n")
        let after = try await marks.mark()
        try write("b.php", "agent\nmine\n"); try write("c.php", "mine\n"); try write("other.php", "mine\n")

        let plan = try await marks.plan(from: after, to: before)
        XCTAssertEqual(plan.files, ["a.php"])
        XCTAssertEqual(plan.changedSince, ["b.php", "c.php"])
        let done = try await marks.move(plan, overwriting: ["c.php"])
        XCTAssertEqual(done.files, ["a.php", "c.php"])
        XCTAssertEqual(done.kept, ["b.php"])
        XCTAssertEqual(text("a.php"), "one\n")
        XCTAssertEqual(text("b.php"), "agent\nmine\n")
        XCTAssertFalse(exists("c.php"))
        XCTAssertEqual(text("other.php"), "mine\n")

        try await marks.move(marks.plan(from: done.result, to: done.now))
        XCTAssertEqual(text("c.php"), "mine\n", "what was overwritten comes back too")
    }

    func testAFileTheUserPutBackThemselfIsNoConflict() async throws {
        try write("a.php", "one\n"); try await commit("a")
        let before = try await marks.mark()
        try write("a.php", "agent\n"); try write("b.php", "agent\n")
        let after = try await marks.mark()
        try write("a.php", "one\n")
        let plan = try await marks.plan(from: after, to: before)
        XCTAssertEqual(plan.files, ["b.php"]); XCTAssertEqual(plan.changedSince, [])
    }

    func testAFolderInPlaceOfAFileAndTheOtherWayRound() async throws {
        try write("a", "file\n"); try write("b/inside.txt", "in\n"); try await commit("a")
        let done = try await undo {
            try remove("a"); try write("a/inside.txt", "agent\n")
            try remove("b"); try write("b", "agent\n")
        }
        XCTAssertEqual(done.failures, [])
        XCTAssertEqual(text("a"), "file\n"); XCTAssertEqual(text("b/inside.txt"), "in\n")
        let now = try await status()
        XCTAssertEqual(now, "")
    }

    // MARK: Commits and what is staged

    func testCommitsOfTheTurnComeOffTheBranch() async throws {
        try write("a.php", "one\n"); try await commit("a")
        try write("a.php", "one\nmine\n"); try write("staged.php", "mine\n"); try await git(["add", "staged.php"])
        let start = try await head(), mine = try await status()
        let done = try await undo {
            try write("a.php", "agent\n"); try write("b.php", "agent\n")
            try await commit("agent 1")
            try write("b.php", "agent 2\n"); try await commit("agent 2")
        }
        XCTAssertEqual(done.commits, .moved(2))
        let end = try await head(), now = try await status()
        XCTAssertEqual(end, start)
        XCTAssertEqual(now, mine, "staged and not staged as before")
        XCTAssertEqual(text("a.php"), "one\nmine\n"); XCTAssertFalse(exists("b.php"))

        try await marks.move(marks.plan(from: done.result, to: done.now))
        let subject = try await subject(), again = try await status()
        XCTAssertEqual(subject, "agent 2"); XCTAssertEqual(again, ""); XCTAssertEqual(text("b.php"), "agent 2\n")
    }

    func testPushedCommitsStay() async throws {
        _ = try await addOrigin()
        let done = try await undo {
            try write("b.php", "agent\n"); try await commit("agent")
            try await git(["push", "-q", "origin", "main"])
        }
        XCTAssertEqual(done.commits, .stay)
        let subject = try await subject(), now = try await status()
        XCTAssertEqual(subject, "agent")
        XCTAssertFalse(exists("b.php")); XCTAssertEqual(now, " D b.php\n")
    }

    func testCommitsMadeSinceStay() async throws {
        let done = try await undo(since: { try await self.commit("mine") }) { try write("b.php", "agent\n") }
        XCTAssertEqual(done.commits, .stay)
        let subject = try await subject()
        XCTAssertEqual(subject, "mine"); XCTAssertFalse(exists("b.php"))
    }

    func testWhatTheTurnStagedIsNoLongerStaged() async throws {
        try write("a.php", "one\n"); try await commit("a")
        try write("a.php", "one\nmine\n")
        try await undo { try await git(["add", "a.php"]) }
        let now = try await status()
        XCTAssertEqual(now, " M a.php\n")
    }

    // MARK: What it leaves alone

    func testFilesGitIgnoresAreNotTouched() async throws {
        try write(".gitignore", "vendor/\n"); try await commit("ignore")
        let done = try await undo { try write("vendor/x.php", "agent\n"); try write("a.php", "agent\n") }
        XCTAssertEqual(done.files, ["a.php"]); XCTAssertEqual(text("vendor/x.php"), "agent\n")
    }

    func testFilesTooLargeAndCredentialsAreLeftAndNamed() async throws {
        try write(".env", "KEY=mine\n")
        let done = try await undo {
            try write(".env", "KEY=agent\n"); try write("a.php", "agent\n")
            try write("dump.sql", Data(count: CheckoutMarks.largestFile + 1))
        }
        XCTAssertEqual(done.left, [".env", "dump.sql"]); XCTAssertEqual(done.files, ["a.php"])
        XCTAssertEqual(text(".env"), "KEY=agent\n"); XCTAssertTrue(exists("dump.sql"))
    }

    func testMarksWriteNothingToTheRepository() async throws {
        try write("a.php", "one\n"); try await commit("a")
        func objects() async throws -> String { try await git(["count-objects", "-v"]) }
        let index = try Data(contentsOf: URL(fileURLWithPath: repo + "/.git/index")), count = try await objects()
        try write("a.php", "two\n"); try write("b.php", "new\n")
        _ = try await marks.mark()
        let after = try await objects()
        XCTAssertEqual(after, count)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: repo + "/.git/index")), index)
    }

    // MARK: When it cannot

    func testNothingIsTouchedWhenTheOldFilesAreLost() async throws {
        try write("a.php", "one\n"); try await commit("a")
        try write("a.php", "mine\n")
        let before = try await marks.mark()
        try write("a.php", "agent\n"); try await commit("agent")
        let after = try await marks.mark(), tip = try await head()
        let blob = try await Shell.output("git", ["hash-object", "--stdin"], cwd: repo, stdin: "mine\n").trimmingCharacters(in: .newlines)
        try FileManager.default.removeItem(atPath: tempRoot + "/objects/\(blob.prefix(2))/\(blob.dropFirst(2))")
        do { try await marks.move(marks.plan(from: after, to: before)); XCTFail("must fail") } catch {}
        let now = try await head()
        XCTAssertEqual(text("a.php"), "agent\n"); XCTAssertEqual(now, tip)
    }

    func testNotInTheMiddleOfAMergeNorOnAnotherBranch() async throws {
        let before = try await marks.mark()
        try write("a.php", "agent\n")
        let after = try await marks.mark()
        try await git(["checkout", "-q", "-b", "other"])
        do { _ = try await marks.plan(from: after, to: before); XCTFail("another branch") }
        catch { XCTAssertTrue(error.localizedDescription.contains("branch"), error.localizedDescription) }
        try await git(["checkout", "-q", "main"])
        try write(".git/MERGE_HEAD", try await head())
        do { _ = try await marks.mark(); XCTFail("a merge") }
        catch { XCTAssertTrue(error.localizedDescription.contains("merge"), error.localizedDescription) }
    }

    func testChangesCountLines() async throws {
        try write("a.php", "one\ntwo\n"); try await commit("a")
        let before = try await marks.mark()
        try write("a.php", "one\n2\n3\n"); try write("b.php", "x\n")
        let after = try await marks.mark()
        let files = try await marks.changes(from: before, to: after)
        XCTAssertEqual(files, [TurnFile(path: "a.php", added: 2, removed: 1), TurnFile(path: "b.php", added: 1)])
    }
}
