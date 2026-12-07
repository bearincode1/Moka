import Foundation
import XCTest
import IDEmCore
@testable import IDEmReview

final class PullRequestStatusTests: XCTestCase {
    func testNumberFromURL() {
        XCTAssertEqual(PullRequestRef.number(fromURL: "https://github.com/o/r/pull/42"), 42)
        XCTAssertEqual(PullRequestRef.number(fromURL: "https://gitlab.example.org/g/r/-/merge_requests/7"), 7)
        XCTAssertEqual(PullRequestRef.number(fromURL: "https://gitlab.com/g/r/merge_requests/8"), 8)
        XCTAssertEqual(PullRequestRef.number(fromURL: "https://github.com/o/r/pull/42/files"), 42)
        XCTAssertNil(PullRequestRef.number(fromURL: "https://example.com/x"))
        XCTAssertNil(PullRequestRef.number(fromURL: "https://example.com/pr/1"))
    }

    static let ghStatusJSON = """
    {"state":"MERGED","title":"T","isDraft":false,"reviewDecision":"APPROVED","mergeable":"CONFLICTING","headRefOid":"abc",
     "statusCheckRollup":[{"__typename":"CheckRun","status":"COMPLETED","conclusion":"FAILURE","name":"lint"}]}
    """
    static let ghThreadsJSON = """
    {"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[{"isResolved":false},{"isResolved":true},{"isResolved":false}]}}}}}
    """

    func testGitHubStatusParsing() async throws {
        let r = FakeRunner()
        r.on(["pr", "view", "5"], stdout: Self.ghStatusJSON)
        r.on(["api", "graphql"], stdout: Self.ghThreadsJSON)
        let s = try await GitHubBackend(worktree: "/w", runner: r).status(number: 5)
        XCTAssertEqual(s.state, .merged)
        XCTAssertEqual(s.title, "T")
        XCTAssertFalse(s.isDraft)
        XCTAssertEqual(s.reviewDecision, "approved")
        XCTAssertEqual(s.checksStatus, "failure")
        XCTAssertTrue(s.hasConflicts)
        XCTAssertEqual(s.headSHA, "abc")
        XCTAssertEqual(s.unresolvedThreads, 2)
        let graphql = try XCTUnwrap(r.calls.first { $0.args.starts(with: ["api", "graphql"]) })
        XCTAssertTrue(graphql.args.contains("number=5"))
    }

    func testGitHubStatusWithoutGraphQL() async throws {
        let r = FakeRunner()
        r.on(["pr", "view", "5"], stdout: Self.ghStatusJSON)
        r.on(["api", "graphql"], stdout: "", code: 1, stderr: "boom")
        let s = try await GitHubBackend(worktree: "/w", runner: r).status(number: 5)
        XCTAssertNil(s.unresolvedThreads)
        XCTAssertEqual(s.state, .merged)
        XCTAssertEqual(s.headSHA, "abc")
    }

    func testGitHubOpenAndClosedStates() throws {
        XCTAssertEqual(try GitHubBackend.parseStatus(#"{"state":"OPEN","headRefOid":"a","mergeable":"MERGEABLE"}"#, unresolved: nil).state, .open)
        XCTAssertEqual(try GitHubBackend.parseStatus(#"{"state":"CLOSED","headRefOid":"a"}"#, unresolved: nil).state, .closed)
        XCTAssertFalse(try GitHubBackend.parseStatus(#"{"state":"OPEN","headRefOid":"a","mergeable":"UNKNOWN"}"#, unresolved: nil).hasConflicts)
    }

    func testGitLabStatusParsing() async throws {
        let r = FakeRunner()
        r.on(["mr", "view", "5"], stdout: """
        {"iid":5,"title":"T","state":"opened","draft":true,"has_conflicts":false,"sha":"def","head_pipeline":{"status":"running"}}
        """)
        r.on(["api"], stdout: """
        [{"id":1,"body":"a","system":false,"author":{"username":"x"},"resolvable":true,"resolved":false},
         {"id":2,"body":"b","system":false,"author":{"username":"x"},"resolvable":true,"resolved":false},
         {"id":3,"body":"c","system":false,"author":{"username":"x"},"resolvable":true,"resolved":true},
         {"id":4,"body":"d","system":false,"author":{"username":"x"},"resolvable":false}]
        """)
        let s = try await GitLabBackend(worktree: "/w", runner: r).status(number: 5)
        XCTAssertEqual(s.state, .open)
        XCTAssertTrue(s.isDraft)
        XCTAssertEqual(s.checksStatus, "pending")
        XCTAssertFalse(s.hasConflicts)
        XCTAssertEqual(s.headSHA, "def")
        XCTAssertEqual(s.unresolvedThreads, 2)
    }

    func testGitLabMergedAndConflict() throws {
        let s = try GitLabBackend.parseStatus(#"{"iid":5,"state":"merged","has_conflicts":true,"sha":"x"}"#, notesJSON: nil)
        XCTAssertEqual(s.state, .merged)
        XCTAssertTrue(s.hasConflicts)
        XCTAssertNil(s.unresolvedThreads)
        // `locked` is GitLab's transient state while an MR is being merged: still open.
        XCTAssertEqual(try GitLabBackend.parseStatus(#"{"iid":5,"state":"locked","sha":"x"}"#, notesJSON: nil).state, .open)
    }

    func testCloseArguments() async throws {
        let gh = FakeRunner()
        try await GitHubBackend(worktree: "/w", runner: gh).close(number: 5)
        XCTAssertEqual(gh.calls.map(\.args), [["pr", "close", "5"]])
        let gl = FakeRunner()
        try await GitLabBackend(worktree: "/w", runner: gl).close(number: 5)
        XCTAssertEqual(gl.calls.map(\.args), [["mr", "close", "5"]])
    }

    func testStatusCodable() throws {
        let s = PullRequestStatus(state: .open, title: "T", isDraft: false, reviewDecision: nil, checksStatus: "pending",
                                  hasConflicts: false, headSHA: "a", unresolvedThreads: 1)
        let back = try JSONDecoder().decode(PullRequestStatus.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back, s)
    }
}
