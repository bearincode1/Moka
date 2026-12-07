import XCTest
import MokaCore
@testable import MokaReview

final class RevisionsTests: XCTestCase {
    func testGitHubRevisionsUseHeadRefOid() async throws {
        let runner = FakeRunner()
        runner.on(GitHubBackend.headShaArguments(42), stdout: "abc123\n")
        let revisions = try await GitHubBackend(worktree: "/repo", runner: runner).revisions(number: 42)
        XCTAssertEqual(revisions.head, "abc123")
        XCTAssertNil(revisions.base)
        XCTAssertEqual(runner.calls.first?.exe, "gh")
        XCTAssertEqual(runner.calls.first?.args, ["pr", "view", "42", "--json", "headRefOid", "-q", ".headRefOid"])
    }

    func testGitLabRevisionsReadDiffRefs() async throws {
        let runner = FakeRunner()
        runner.on(GitLabBackend.viewArguments(15),
                  stdout: #"{"iid":15,"diff_refs":{"base_sha":"base1","head_sha":"head1","start_sha":"start1"}}"#)
        let revisions = try await GitLabBackend(worktree: "/repo", runner: runner).revisions(number: 15)
        XCTAssertEqual(revisions.head, "head1")
        XCTAssertEqual(revisions.base, "base1")
        XCTAssertEqual(runner.calls.first?.exe, "glab")
        XCTAssertEqual(runner.calls.first?.args, ["mr", "view", "15", "-F", "json"])
    }

    func testGitLabRevisionsWithoutDiffRefsFail() async {
        let runner = FakeRunner()
        runner.on(GitLabBackend.viewArguments(15), stdout: #"{"iid":15}"#)
        do {
            _ = try await GitLabBackend(worktree: "/repo", runner: runner).revisions(number: 15)
            XCTFail("expected a failure")
        } catch {
            XCTAssertTrue("\(error)".contains("diff refs"), "\(error)")
        }
    }
}
