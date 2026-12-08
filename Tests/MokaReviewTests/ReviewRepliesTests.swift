import Foundation
import XCTest
import MokaCore
@testable import MokaReview

final class ReviewRepliesTests: XCTestCase {
    static let restComments = """
    [{"id":11,"user":{"login":"ana"},"body":"x","path":"a.php","line":3,"pull_request_review_id":900},
     {"id":12,"user":{"login":"bo"},"body":"y","path":"a.php","line":3,"in_reply_to_id":11,"pull_request_review_id":901},
     {"id":13,"user":{"login":"cy"},"body":"z","path":"b.php","line":1,"pull_request_review_id":902}]
    """
    static let threads = """
    {"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[
      {"isResolved":true,"comments":{"nodes":[{"databaseId":11},{"databaseId":12}]}},
      {"isResolved":false,"comments":{"nodes":[{"databaseId":13}]}}]}}}}}
    """
    static let view = """
    {"number":7,"title":"T","author":{"login":"me"},"headRefName":"s","baseRefName":"main","state":"OPEN","isDraft":false,
     "url":"u","body":"B","files":[],
     "comments":[{"id":"IC_1","author":{"login":"dee"},"body":"general","createdAt":"2026-12-08T10:00:00Z"}],
     "reviews":[{"id":"PRR_1","author":{"login":"ana"},"state":"CHANGES_REQUESTED","body":"Fix it","submittedAt":"2026-12-08T10:00:00Z"}]}
    """

    func testGitHubReviewCommentsCarryThreadAndReview() throws {
        let c = GitHubBackend.parseReviewComments(Self.restComments)
        XCTAssertEqual(c.map(\.threadID), ["11", "11", "13"])
        XCTAssertEqual(c.map(\.reviewID), ["900", "901", "902"])
        let d = try GitHubBackend.parseDetails(Self.view)
        let general = try XCTUnwrap(d.comments.first { $0.id == "IC_1" })
        XCTAssertNil(general.threadID); XCTAssertNil(general.reviewID)
        let review = try XCTUnwrap(d.comments.first { $0.id == "PRR_1" })
        XCTAssertEqual(review.reviewID, "PRR_1")
    }

    func testGitHubResolvedCommentIDs() throws {
        XCTAssertEqual(GitHubBackend.resolvedCommentIDs(Self.threads), ["11", "12"])
        XCTAssertEqual(GitHubBackend.parseUnresolvedThreads(Self.threads), 1)
    }

    func testGitHubDetailsMarksResolvedInlineComments() async throws {
        let r = FakeRunner()
        r.on(GitHubBackend.viewArguments(7), stdout: Self.view)
        r.on(GitHubBackend.reviewCommentsArguments(7), stdout: Self.restComments)
        r.on(GitHubBackend.threadsArguments(7), stdout: Self.threads)
        let d = try await GitHubBackend(worktree: "/w", runner: r).details(number: 7)
        XCTAssertEqual(d.comments.first { $0.id == "11" }?.isResolved, true)
        XCTAssertEqual(d.comments.first { $0.id == "13" }?.isResolved, false)
        XCTAssertNil(try XCTUnwrap(d.comments.first { $0.id == "IC_1" }).isResolved)
    }

    func testGitHubBotCommentsMarked() async throws {
        let view = """
        {"number":7,"title":"T","author":{"login":"me"},"headRefName":"s","baseRefName":"main","state":"OPEN","isDraft":false,
         "url":"u","body":"B","files":[],
         "comments":[{"id":"IC_1","author":{"login":"github-actions"},"body":"Preview ready"},
                     {"id":"IC_2","author":{"login":"dee"},"body":"general"}],
         "reviews":[{"id":"PRR_1","author":{"login":"vercel"},"state":"COMMENTED","body":"Deployed"},
                    {"id":"PRR_2","author":{"login":"ana"},"state":"COMMENTED","body":"Fix it"}]}
        """
        let r = FakeRunner()
        r.on(GitHubBackend.viewArguments(7), stdout: view)
        r.on(GitHubBackend.botsArguments(7)[0], stdout: "github-actions[bot]\n")
        r.on(GitHubBackend.botsArguments(7)[1], stdout: "vercel[bot]\n")
        let d = try await GitHubBackend(worktree: "/w", runner: r).details(number: 7)
        XCTAssertEqual(d.comments.map(\.author), ["github-actions[bot]", "dee", "vercel[bot]", "ana"])
    }

    func testGitHubReplyGoesToThreadOrQuotes() async throws {
        let r = FakeRunner()
        let gh = GitHubBackend(worktree: "/w", runner: r)
        let inline = ReviewComment(id: "12", author: "bo", body: "y", path: "a.php", line: 3, threadID: "11")
        let general = ReviewComment(id: "IC_1", author: "dee", body: "general")
        try await gh.postReply(number: 7, to: inline, body: "Done.")
        try await gh.postReply(number: 7, to: general, body: "Done.")
        XCTAssertEqual(r.calls.map(\.args), [
            ["api", "-X", "POST", "repos/{owner}/{repo}/pulls/7/comments/11/replies", "-f", "body=Done."],
            ["pr", "comment", "7", "--body", ReviewReply.quoted(general, "Done.")],
        ])
    }

    func testGitLabReplyFindsDiscussion() async throws {
        let json = #"[{"id":"d1","notes":[{"id":5}]},{"id":"d2","notes":[{"id":6},{"id":7}]}]"#
        XCTAssertEqual(GitLabBackend.discussionID(containing: "7", in: json), "d2")
        XCTAssertNil(GitLabBackend.discussionID(containing: "9", in: json))
        let r = FakeRunner()
        r.on(GitLabBackend.discussionsArguments(4), stdout: json)
        let gl = GitLabBackend(worktree: "/w", runner: r)
        try await gl.postReply(number: 4, to: ReviewComment(id: "7", author: "ana", body: "x"), body: "Done.")
        let missing = ReviewComment(id: "9", author: "ana", body: "x")
        try await gl.postReply(number: 4, to: missing, body: "Done.")
        XCTAssertEqual(r.calls.map(\.args), [
            GitLabBackend.discussionsArguments(4),
            ["api", "-X", "POST", "projects/:id/merge_requests/4/discussions/d2/notes", "-f", "body=Done."],
            GitLabBackend.discussionsArguments(4),
            ["mr", "note", "4", "-m", ReviewReply.quoted(missing, "Done.")],
        ])
    }

    func testQuotedReply() {
        XCTAssertEqual(ReviewReply.quoted(ReviewComment(id: "1", author: "ana", body: "Rename this\nplease"), "Done."),
                       "> @ana: Rename this\n\nDone.")
        let long = String(repeating: "a", count: 130)
        XCTAssertEqual(ReviewReply.quoted(ReviewComment(id: "1", author: "ana", body: long), "Ok"),
                       "> @ana: " + String(repeating: "a", count: 120) + "…\n\nOk")
    }
}
