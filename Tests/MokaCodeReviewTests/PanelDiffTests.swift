import XCTest
import AppKit
import MokaAgents
import MokaCore
import MokaReview
@testable import MokaCodeReview

/// The diff the panel shows, against a real repository with a local `origin`.
@MainActor
final class PanelDiffTests: XCTestCase {
    private var root = "", repo = ""
    private let request = PullRequestSummary(number: 7, title: "Add app", author: "dev", sourceBranch: "feature",
                                             targetBranch: "main", state: "open", isDraft: false, url: "https://example.com")

    override func setUp() async throws {
        try await super.setUp()
        root = NSTemporaryDirectory() + "review-panel-diff-\(UUID().uuidString)"
        repo = root + "/proj"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        _ = try await Shell.run("git", ["init", "--bare", "-b", "main", root + "/origin.git"], cwd: root)
        for args in [["init", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@example.com"],
                     ["config", "commit.gpgsign", "false"], ["remote", "add", "origin", root + "/origin.git"]] {
            _ = try await git(args)
        }
        _ = try await commit("base.php", "<?php\n")
        _ = try await git(["push", "-u", "origin", "main"])
        _ = try await git(["checkout", "-b", "feature"])
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(atPath: root)
        try await super.tearDown()
    }

    @discardableResult
    private func git(_ args: [String]) async throws -> String {
        let r = try await Shell.run("git", args, cwd: repo)
        XCTAssertTrue(r.succeeded, "git \(args.joined(separator: " ")): \(r.stderr)")
        return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func commit(_ file: String, _ text: String) async throws -> String {
        try text.write(toFile: repo + "/" + file, atomically: true, encoding: .utf8)
        try await git(["add", "-A"])
        try await git(["commit", "-m", "change \(file)"])
        return try await git(["rev-parse", "HEAD"])
    }

    private func wait(_ what: String, _ done: () -> Bool) async throws {
        for _ in 0..<500 where !done() { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(done(), what)
    }

    func testRefreshReloadsTheDiffAndWhatIsReadFromItWhenTheRequestMoves() async throws {
        let first = try await commit("app.php", "<?php\n$a = 1;\n")
        try await git(["push", "-u", "origin", "feature"])
        let backend = StubBackend(head: first)
        backend.requests = [request]
        let panel = CodeReviewPanel(worktreePath: repo, projectID: "project", settings: AppSettings(),
                                    storeDirectory: URL(fileURLWithPath: root + "/store"))
        panel.frame = NSRect(x: 0, y: 0, width: 1000, height: 600)
        panel.useBackend(backend)
        try await wait("the list loads") { panel.automationState().contains("requests=1") }
        panel.selectRequest(at: 0)
        panel.selectTab(1)
        try await wait("the diff loads") { panel.changesForTesting.shownTextForTesting.contains("$a = 1;") }
        XCTAssertEqual(panel.diffRevisionsForTesting?.head, first)

        let second = try await commit("app.php", "<?php\n$a = 1;\n$b = 2;\n")
        try await git(["push", "origin", "feature"])
        backend.setRevisions(base: nil, head: second)
        panel.refreshForTesting()
        XCTAssertEqual(panel.changesForTesting.fileCount, 1, "the diff on screen stays until the new one is ready")
        try await wait("the diff follows the request") { panel.diffRevisionsForTesting?.head == second }
        XCTAssertEqual(panel.diffFile(for: "app.php")?.additions, 3)
        try await wait("and so does the open file") { panel.changesForTesting.shownTextForTesting.contains("$b = 2;") }
        XCTAssertTrue(panel.automationState().contains("head=\(second)"), panel.automationState())
    }

    func testALineCommentGoesToTheRevisionItWasWrittenOn() async throws {
        let first = try await commit("app.php", "<?php\n$a = 1;\n")
        try await git(["push", "-u", "origin", "feature"])
        let backend = StubBackend(head: first)
        backend.requests = [request]
        let panel = CodeReviewPanel(worktreePath: repo, projectID: "project", settings: AppSettings(),
                                    storeDirectory: URL(fileURLWithPath: root + "/store"))
        panel.useBackend(backend)
        try await wait("the list loads") { panel.automationState().contains("requests=1") }
        panel.selectRequest(at: 0)
        try await wait("the diff loads") { panel.diffRevisionsForTesting?.head == first }

        // The request moved: the line on screen may be another one there.
        backend.setRevisions(base: nil, head: "0000000000000000000000000000000000000000")
        do {
            try await panel.postLineComment(file: "app.php", line: 2, body: "Why?")
            XCTFail("posted a comment on a revision nobody looked at")
        } catch ReviewPostError.stale(let reviewed, _) {
            XCTAssertEqual(reviewed, first)
        }
        XCTAssertTrue(backend.lineComments.isEmpty)
    }
}
