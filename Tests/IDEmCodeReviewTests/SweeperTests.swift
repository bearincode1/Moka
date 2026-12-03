import XCTest
import IDEmCore
@testable import IDEmCodeReview

final class SweeperTests: XCTestCase {
    private var root = "", repo = ""
    private var worktreeRoot: URL { URL(fileURLWithPath: root + "/worktrees") }

    override func setUp() async throws {
        try await super.setUp()
        root = NSTemporaryDirectory() + "sweep-\(UUID().uuidString)"
        repo = root + "/proj"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        for args in [["init", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@example.com"],
                     ["config", "commit.gpgsign", "false"]] {
            _ = try await Shell.run("git", args, cwd: repo)
        }
        try "x\n".write(toFile: repo + "/a.txt", atomically: true, encoding: .utf8)
        _ = try await Shell.run("git", ["add", "-A"], cwd: repo)
        _ = try await Shell.run("git", ["commit", "-m", "init"], cwd: repo)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(atPath: root)
        try await super.tearDown()
    }

    private func makeDir(_ name: String, age: TimeInterval) throws -> String {
        let path = worktreeRoot.appendingPathComponent("project/\(name)").path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        try "x".write(toFile: path + "/f.txt", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)],
                                              ofItemAtPath: path)
        return path
    }

    func testRemovesAbandonedEntriesAndKeepsRecentOnes() async throws {
        let old = try makeDir("old", age: 7 * 3600)
        let fresh = try makeDir("fresh", age: 60)
        await ReviewWorktreeSweeper.sweep(projectRoot: repo, worktreeRoot: worktreeRoot, projectID: "project")
        XCTAssertFalse(FileManager.default.fileExists(atPath: old))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh))
    }

    func testRemovesRegisteredWorktreeAndPrunes() async throws {
        let path = worktreeRoot.appendingPathComponent("project/stale").path
        try FileManager.default.createDirectory(atPath: worktreeRoot.appendingPathComponent("project").path,
                                                withIntermediateDirectories: true)
        _ = try await Shell.run("git", ["worktree", "add", "--detach", path, "HEAD"], cwd: repo)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-7 * 3600)],
                                              ofItemAtPath: path)
        let before = try await Shell.run("git", ["worktree", "list", "--porcelain"], cwd: repo).stdout
        XCTAssertTrue(before.contains("stale"), before)
        await ReviewWorktreeSweeper.sweep(projectRoot: repo, worktreeRoot: worktreeRoot, projectID: "project")
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        let after = try await Shell.run("git", ["worktree", "list", "--porcelain"], cwd: repo).stdout
        XCTAssertFalse(after.contains("stale"), after)
    }

    func testReadOnlyLeftoverIsRemoved() async throws {
        let path = try makeDir("readonly", age: 7 * 3600)
        _ = try await Shell.run("chmod", ["-R", "a-w", path], cwd: nil)
        await ReviewWorktreeSweeper.sweep(projectRoot: repo, worktreeRoot: worktreeRoot, projectID: "project")
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testMissingDirectoryIsHarmless() async {
        await ReviewWorktreeSweeper.sweep(projectRoot: repo, worktreeRoot: worktreeRoot, projectID: "nothing-here")
    }
}
