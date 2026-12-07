import AppKit
import XCTest
import IDEmCore
import IDEmGit
@testable import IDEmAgents

final class SessionHistoryTests: SessionGitTestCase {
    /// A session with two committed files (a.php from the agent, b.txt added here) on its branch.
    private func committedSession(_ m: SessionManager) async throws -> UUID {
        let id = try await session(m)
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        try "b\n".write(toFile: wt + "/b.txt", atomically: true, encoding: .utf8)
        try await git(["add", "-A"], cwd: wt)
        try await git(["commit", "-m", "work"], cwd: wt)
        return id
    }

    private func sha(_ ref: String) async throws -> String {
        try await git(["rev-parse", ref]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func testHistoryRefName() {
        let id = UUID()
        XCTAssertEqual(SessionManager.historyRef(id), "refs/idem/sessions/\(id.uuidString)")
    }

    func testRemoveWorktreeSavesHistoryRef() async throws {
        let m = try manager(); let id = try await committedSession(m)
        let tip = try await sha("agent/add-a-file")
        _ = try await m.removeWorktree(id, branch: .force)
        let saved = try await sha(SessionManager.historyRef(id))
        XCTAssertEqual(saved, tip)
        XCTAssertEqual(rec(m, id)?.tipCommit, tip)
        let main = try await sha("main")
        XCTAssertEqual(rec(m, id)?.baseCommit, main)
        XCTAssertTrue(m.hasHistory(id))
    }

    func testHistorySurvivesSquashAndGC() async throws {
        let m = try manager(); let id = try await committedSession(m)
        try await git(["merge", "--squash", "agent/add-a-file"])
        try await git(["commit", "-m", "squashed"])
        _ = try await m.removeWorktree(id, branch: .force)
        try await git(["reflog", "expire", "--expire=now", "--all"])
        try await git(["gc", "--prune=now", "-q"])
        let filesMaybe = await m.historyFiles(id)
        let files = try XCTUnwrap(filesMaybe)
        XCTAssertEqual(files.map(\.path).sorted(), ["a.php", "b.txt"])
        XCTAssertEqual(Set(files.map(\.status)), ["A"])
        let cMaybe = await m.historyContents(id, path: "b.txt", oldPath: nil)
        let c = try XCTUnwrap(cMaybe)
        XCTAssertEqual(c.old, "")
        XCTAssertEqual(c.new, "b\n")
    }

    func testModifiedFileContents() async throws {
        let m = try manager(); let id = try await committedSession(m)
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        try "hello again\n".write(toFile: wt + "/README.md", atomically: true, encoding: .utf8)
        try await git(["commit", "-am", "readme"], cwd: wt)
        _ = try await m.removeWorktree(id, branch: .force)
        let filesMaybe = await m.historyFiles(id)
        let files = try XCTUnwrap(filesMaybe)
        XCTAssertEqual(files.first { $0.path == "README.md" }?.status, "M")
        let cMaybe = await m.historyContents(id, path: "README.md", oldPath: nil)
        let c = try XCTUnwrap(cMaybe)
        XCTAssertEqual(c.old, "hello\n")
        XCTAssertEqual(c.new, "hello again\n")
    }

    func testBaseComputedForOldRecord() async throws {
        let m = try manager(); let id = try await committedSession(m)
        m.setHistoryForTesting(id, base: nil, tip: nil)
        await m.saveHistory(id)
        let main = try await sha("main"), tip = try await sha("agent/add-a-file")
        XCTAssertEqual(rec(m, id)?.baseCommit, main)
        XCTAssertEqual(rec(m, id)?.tipCommit, tip)
    }

    func testNoHistoryForOldRemovedSession() async throws {
        let m = try manager(); let id = try await committedSession(m)
        _ = try await m.removeWorktree(id, branch: .force)
        m.setHistoryForTesting(id, base: nil, tip: nil)
        XCTAssertFalse(m.hasHistory(id))
        let files = await m.historyFiles(id)
        XCTAssertNil(files)
    }

    func testUnreadableCommitsGiveNoHistory() async throws {
        let m = try manager(); let id = try await committedSession(m)
        _ = try await m.removeWorktree(id, branch: .force)
        m.setHistoryForTesting(id, base: "1111111111111111111111111111111111111111", tip: "2222222222222222222222222222222222222222")
        let files = await m.historyFiles(id)
        XCTAssertNil(files)
        let c = await m.historyContents(id, path: "b.txt", oldPath: nil)
        XCTAssertNil(c)
    }

    func testDeleteRemovesHistoryRef() async throws {
        let m = try manager(); let id = try await committedSession(m)
        await m.saveHistory(id)
        _ = try await m.delete(id, removeWorktree: true)
        let out = try await Shell.run("git", ["rev-parse", "--verify", "-q", SessionManager.historyRef(id)], cwd: repo)
        XCTAssertFalse(out.succeeded)
    }

    func testHistoryFilesCached() async throws {
        let m = try manager(); let id = try await committedSession(m)
        _ = try await m.removeWorktree(id, branch: .force)
        let firstMaybe = await m.historyFiles(id)
        let first = try XCTUnwrap(firstMaybe)
        XCTAssertEqual(rec(m, id)?.historyFiles, first)
        m.setHistoryForTesting(id, base: "1111111111111111111111111111111111111111", tip: "2222222222222222222222222222222222222222")
        let second = await m.historyFiles(id)
        XCTAssertEqual(second, first)
    }
}
