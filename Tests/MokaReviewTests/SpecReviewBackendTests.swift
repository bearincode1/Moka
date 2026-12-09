import Foundation
import XCTest
import MokaCore
@testable import MokaReview

final class SpecReviewBackendTests: XCTestCase {
    func testGitHubDraftEditReadyArguments() async throws {
        let r = FakeRunner()
        r.on(["pr", "create"], stdout: "https://github.com/o/r/pull/7\n")
        let gh = GitHubBackend(worktree: "/w", runner: r)
        let url = try await gh.createDraftRequest(title: "T", body: "B", source: "s", target: "t")
        XCTAssertEqual(url, "https://github.com/o/r/pull/7")
        try await gh.editRequest(number: 7, title: "T2", body: "B2")
        try await gh.markReady(number: 7)
        XCTAssertEqual(r.calls.map(\.args), [
            ["pr", "create", "--title", "T", "--body", "B", "--head", "s", "--base", "t", "--draft"],
            ["pr", "edit", "7", "--title", "T2", "--body", "B2"],
            ["pr", "ready", "7"],
        ])
    }

    static let ghReviewsJSON = """
    {"reviews":[
     {"id":"R1","author":{"login":"ana"},"state":"CHANGES_REQUESTED","submittedAt":"2026-12-08T10:00:00Z","body":"Fix the scope"},
     {"id":"R2","author":{"login":"bo"},"state":"COMMENTED","submittedAt":"2026-12-08T10:05:00Z","body":"nit"},
     {"id":"R3","author":{"login":"ana"},"state":"APPROVED","submittedAt":"2026-12-08T11:00:00Z","body":""},
     {"id":"R4","author":{"login":"cy"},"state":"DISMISSED","submittedAt":"2026-12-08T11:30:00Z","body":"old"}]}
    """

    func testGitHubParsesReviews() async throws {
        let r = FakeRunner()
        r.on(["pr", "view", "7", "--json", "reviews"], stdout: Self.ghReviewsJSON)
        let reviews = try await GitHubBackend(worktree: "/w", runner: r).reviews(number: 7)
        XCTAssertEqual(reviews.map(\.id), ["R1", "R2", "R3", "R4"])
        XCTAssertEqual(reviews.map(\.author), ["ana", "bo", "ana", "cy"])
        XCTAssertEqual(reviews.map(\.state), [.changesRequested, .commented, .approved, .dismissed])
        XCTAssertEqual(reviews[0].body, "Fix the scope")
        XCTAssertEqual(reviews[2].submittedAt, ISO8601DateFormatter().date(from: "2026-12-08T11:00:00Z"))
    }

    func testGitLabDraftEditReadyArguments() async throws {
        let r = FakeRunner()
        r.on(["mr", "create"], stdout: "Creating merge request\nhttps://gitlab.com/g/r/-/merge_requests/7\n")
        let gl = GitLabBackend(worktree: "/w", runner: r)
        let url = try await gl.createDraftRequest(title: "T", body: "B", source: "s", target: "t")
        XCTAssertEqual(url, "https://gitlab.com/g/r/-/merge_requests/7")
        try await gl.editRequest(number: 7, title: "T2", body: "B2")
        try await gl.markReady(number: 7)
        XCTAssertEqual(r.calls.map(\.args), [
            ["mr", "create", "--title", "T", "--description", "B", "--source-branch", "s", "--target-branch", "t", "--draft", "--yes"],
            ["mr", "update", "7", "--title", "T2", "--description", "B2"],
            ["mr", "update", "7", "--ready"],
        ])
    }

    static let glReviewersJSON = """
    [{"user":{"username":"ana"},"state":"approved"},
     {"user":{"username":"bo"},"state":"requested_changes"},
     {"user":{"username":"cy"},"state":"unreviewed"},
     {"user":{"username":"di"},"state":"reviewed"}]
    """

    func testGitLabParsesReviewers() async throws {
        let r = FakeRunner()
        r.on(["api", "projects/:id/merge_requests/7/reviewers"], stdout: Self.glReviewersJSON)
        let reviews = try await GitLabBackend(worktree: "/w", runner: r).reviews(number: 7)
        XCTAssertEqual(reviews.map(\.author), ["ana", "bo", "di"])
        XCTAssertEqual(reviews.map(\.state), [.approved, .changesRequested, .commented])
        XCTAssertEqual(reviews.map(\.id), ["ana:approved", "bo:requested_changes", "di:reviewed"])
        XCTAssertNil(reviews[0].submittedAt)
    }

    func testDefaultsRefuse() async {
        struct Bare: ReviewBackend {
            var provider: ReviewProvider { .github }
            func list(state: ReviewListFilter) async throws -> [PullRequestSummary] { [] }
            func summary(number: Int) async throws -> PullRequestSummary { throw ReviewError.failed("x") }
            func details(number: Int) async throws -> PullRequestDetails { throw ReviewError.failed("x") }
            func diff(number: Int) async throws -> String { "" }
            func revisions(number: Int) async throws -> (base: String?, head: String) { (nil, "") }
            func comment(number: Int, body: String) async throws {}
            func lineComment(number: Int, path: String, line: Int, body: String) async throws {}
            func approve(number: Int) async throws {}
            func merge(number: Int, method: MergeMethod) async throws {}
            func checkout(number: Int) async throws {}
            func createRequest(title: String, body: String, source: String, target: String) async throws -> String { "" }
            func status(number: Int) async throws -> PullRequestStatus { throw ReviewError.failed("x") }
            func close(number: Int) async throws {}
        }
        do { _ = try await Bare().reviews(number: 1); XCTFail("expected an error") } catch {}
        do { try await Bare().markReady(number: 1); XCTFail("expected an error") } catch {}
    }
}
