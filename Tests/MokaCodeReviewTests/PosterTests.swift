import XCTest
import MokaCore
import MokaReview
@testable import MokaCodeReview

/// Records what the poster asks the forge to do.
final class StubBackend: ReviewBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _lineComments: [(path: String, line: Int, body: String)] = []
    private var _revisions: (base: String?, head: String)
    var revisionsError: Error?
    var lineCommentError: Error?
    var provider: ReviewProvider = .github
    /// What `details` and `checks` report.
    var body = ""
    var comments: [ReviewComment] = []
    var detailsError: Error?
    var reviewChecks: [ReviewCheck] = []
    var checksError: Error?
    /// The requests `list` and `details` know about.
    var requests: [PullRequestSummary] = []

    init(base: String? = nil, head: String = "head") { _revisions = (base, head) }

    var lineComments: [(path: String, line: Int, body: String)] {
        lock.lock(); defer { lock.unlock() }; return _lineComments
    }

    func setRevisions(base: String?, head: String) {
        lock.lock(); _revisions = (base, head); lock.unlock()
    }

    func list(state: ReviewListFilter) async throws -> [PullRequestSummary] { requests }
    func summary(number: Int) async throws -> PullRequestSummary { throw ReviewError.failed("unused") }
    func details(number: Int) async throws -> PullRequestDetails {
        if let detailsError { throw detailsError }
        return (summary: requests.first { $0.number == number } ?? PullRequestSummary(number: number, title: "", author: "", sourceBranch: "", targetBranch: "",
                                            state: "open", isDraft: false, url: ""),
                body: body, comments: comments, files: [])
    }
    func checks(number: Int) async throws -> [ReviewCheck] {
        if let checksError { throw checksError }
        return reviewChecks
    }
    func diff(number: Int) async throws -> String { "" }
    func revisions(number: Int) async throws -> (base: String?, head: String) {
        if let revisionsError { throw revisionsError }
        lock.lock(); defer { lock.unlock() }
        return _revisions
    }
    func comment(number: Int, body: String) async throws {}
    func lineComment(number: Int, path: String, line: Int, body: String) async throws {
        if let lineCommentError { throw lineCommentError }
        lock.lock(); _lineComments.append((path, line, body)); lock.unlock()
    }
    func removedLineComment(number: Int, path: String, line: Int, body: String) async throws {
        if let lineCommentError { throw lineCommentError }
        lock.lock(); _removedLineComments.append((path, line, body)); lock.unlock()
    }
    var removedLineComments: [(path: String, line: Int, body: String)] {
        lock.lock(); defer { lock.unlock() }; return _removedLineComments
    }
    private var _removedLineComments: [(path: String, line: Int, body: String)] = []
    func approve(number: Int) async throws {}
    func merge(number: Int, method: MergeMethod) async throws {}
    func checkout(number: Int) async throws {}
    func createRequest(title: String, body: String, source: String, target: String) async throws -> String { "" }
    func status(number: Int) async throws -> PullRequestStatus {
        PullRequestStatus(state: .open, title: "", isDraft: false, reviewDecision: nil, checksStatus: nil,
                          hasConflicts: false, headSHA: "", unresolvedThreads: nil)
    }
    func close(number: Int) async throws {}
}

final class PosterTests: XCTestCase {
    private func finding(_ status: FindingStatus, anchored: Bool = true, title: String = "Title",
                         comment: String = "Comment", nextAction: String = "Fix it") -> ReviewFinding {
        ReviewFinding(id: "\(title)|\(status)|\(anchored)", file: "src/a.php", line: 12, title: title,
                      comment: comment, rationale: "", nextAction: nextAction, severity: .medium,
                      category: .correctness, anchored: anchored, status: status)
    }

    func testPostsOnlyAcceptedAndEditedAnchoredFindings() async throws {
        let backend = StubBackend(head: "head1")
        let outcomes = try await ReviewPoster(backend: backend).post(
            number: 7, headSHA: "head1",
            findings: [finding(.accepted), finding(.edited, title: "Second"), finding(.pending, title: "Third"),
                       finding(.rejected, title: "Fourth"), finding(.accepted, anchored: false, title: "Fifth"),
                       finding(.posted, title: "Sixth")])
        XCTAssertEqual(outcomes.count, 2)
        XCTAssertEqual(backend.lineComments.count, 2)
        XCTAssertEqual(backend.lineComments.map(\.path), ["src/a.php", "src/a.php"])
        XCTAssertEqual(backend.lineComments.map(\.line), [12, 12])
        XCTAssertEqual(backend.lineComments[0].body, "**Title**\n\nComment\n\nNext step: Fix it")
    }

    /// A finding about removed code is commented on the removed line, not on whatever stands next to it now.
    func testAFindingAboutRemovedCodeIsPostedOnTheRemovedLine() async throws {
        let backend = StubBackend(head: "head1")
        var removed = finding(.accepted)
        removed.oldLine = 9
        let outcomes = try await ReviewPoster(backend: backend).post(number: 7, headSHA: "head1", findings: [removed])
        XCTAssertEqual(outcomes.count, 1)
        XCTAssertTrue(backend.lineComments.isEmpty)
        XCTAssertEqual(backend.removedLineComments.map(\.line), [9])
    }

    func testBodyOmitsEmptyParts() {
        XCTAssertEqual(ReviewPoster.body(for: finding(.accepted, title: "", comment: "Only comment", nextAction: "")),
                       "Only comment")
    }

    func testStaleRevisionRefusesToPost() async {
        let backend = StubBackend(head: "newhead")
        do {
            _ = try await ReviewPoster(backend: backend).post(number: 7, headSHA: "oldhead", findings: [finding(.accepted)])
            XCTFail("expected a stale error")
        } catch let error as ReviewPostError {
            guard case .stale(let reviewed, let current) = error else { return XCTFail("wrong case") }
            XCTAssertEqual(reviewed, "oldhead")
            XCTAssertEqual(current, "newhead")
        } catch { XCTFail("unexpected error \(error)") }
        XCTAssertTrue(backend.lineComments.isEmpty)
    }

    func testPostsASingleComment() async throws {
        let backend = StubBackend(head: "head1")
        try await ReviewPoster(backend: backend).postComment(number: 7, headSHA: "head1", path: "src/a.php", line: 4,
                                                             body: "  Please rename this.\n")
        XCTAssertEqual(backend.lineComments.count, 1)
        XCTAssertEqual(backend.lineComments[0].path, "src/a.php")
        XCTAssertEqual(backend.lineComments[0].line, 4)
        XCTAssertEqual(backend.lineComments[0].body, "Please rename this.")
    }

    func testSingleCommentRefusesStaleHeadAndEmptyBodies() async {
        let backend = StubBackend(head: "newhead")
        do {
            try await ReviewPoster(backend: backend).postComment(number: 7, headSHA: "oldhead", path: "a", line: 1, body: "x")
            XCTFail("expected a stale error")
        } catch let error as ReviewPostError {
            guard case .stale = error else { return XCTFail("wrong case") }
        } catch { XCTFail("unexpected error \(error)") }
        do {
            try await ReviewPoster(backend: StubBackend(head: "h")).postComment(number: 7, headSHA: "h", path: "a", line: 1, body: "  \n")
            XCTFail("expected an empty-comment error")
        } catch { }
        XCTAssertTrue(backend.lineComments.isEmpty)
    }

    func testSingleCommentFailurePropagates() async {
        let backend = StubBackend(head: "h")
        backend.lineCommentError = ReviewError.failed("nope")
        do {
            try await ReviewPoster(backend: backend).postComment(number: 7, headSHA: "h", path: "a", line: 1, body: "x")
            XCTFail("expected an error")
        } catch { }
    }

    func testPerFindingFailuresAreCollected() async throws {
        let backend = StubBackend(head: "head1")
        backend.lineCommentError = ReviewError.failed("nope")
        let outcomes = try await ReviewPoster(backend: backend).post(number: 7, headSHA: "head1",
                                                                     findings: [finding(.accepted)])
        XCTAssertEqual(outcomes.count, 1)
        if case .success = outcomes.values.first { XCTFail("expected a failure") }
    }

    func testRevisionLookupFailurePropagates() async {
        let backend = StubBackend(head: "head1")
        backend.revisionsError = ReviewError.notAuthenticated(.github)
        do {
            _ = try await ReviewPoster(backend: backend).post(number: 7, headSHA: "head1", findings: [finding(.accepted)])
            XCTFail("expected an error")
        } catch let error as ReviewError {
            XCTAssertEqual(error, .notAuthenticated(.github))
        } catch {
            XCTFail("unexpected \(error)")
        }
    }
}
