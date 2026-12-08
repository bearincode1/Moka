import XCTest
import AppKit
import MokaCore
@testable import MokaGitUI

/// Git Blame's "open this commit in the Log": select a commit by sha, paging through history as needed.
@MainActor
final class LogRevealTests: XCTestCase {
    private var dir = ""
    private var firstSha = ""

    override func setUp() async throws {
        let base = NSTemporaryDirectory() + "moka-log-reveal-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        dir = (base as NSString).resolvingSymlinksInPath
        let ops = GitOperations(root: dir)
        for a in [["init", "-q", "-b", "main"], ["config", "user.email", "t@example.com"], ["config", "user.name", "Tester"],
                  ["config", "commit.gpgsign", "false"]] {
            _ = try await ops.git(a)
        }
        for (i, (name, text)) in [("a.txt", "1\n"), ("b.txt", "2\n"), ("b.txt", "3\n")].enumerated() {
            try text.write(toFile: dir + "/" + name, atomically: true, encoding: .utf8)
            try await ops.stage([name])
            try await ops.commit(message: "c\(i)")
            if i == 0 { firstSha = try await ops.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        _ = NSApplication.shared
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(atPath: dir) }

    private func waitUntil(_ cond: () -> Bool) async throws {
        for _ in 0..<40 where !cond() { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertTrue(cond())
    }

    func testRevealPagesUntilFoundAndSelectsFile() async throws {
        let w = GitToolWindow(worktreePath: dir, settings: AppSettings())
        w.logPanelForTests.revealPageSize = 1
        let found = await w.showCommit(sha: firstSha, path: "a.txt")
        XCTAssertEqual(w.logPanelForTests.revealPagesLoaded, 3, "pages until the oldest commit is loaded")
        XCTAssertTrue(found)
        XCTAssertEqual(w.logPanelForTests.selectedCommitSha, firstSha)
        try await waitUntil { w.logPanelForTests.selectedFilePath == "a.txt" }
    }

    func testRevealUnknownShaReportsNotFound() async throws {
        let w = GitToolWindow(worktreePath: dir, settings: AppSettings())
        w.logPanelForTests.pageSize = 1
        let found = await w.showCommit(sha: String(repeating: "f", count: 40), path: nil)
        XCTAssertFalse(found)
        XCTAssertEqual(w.statusTextForTests, "Commit not found in current history")
        XCTAssertEqual(w.logPanelForTests.revealPagesLoaded, 0, "a commit outside HEAD's history is known without paging")
    }
}
