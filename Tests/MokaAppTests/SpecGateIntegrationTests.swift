import AppKit
import XCTest
import MokaCore
import MokaAgents
import MokaReview
import MokaWorkflows
@testable import MokaApp

/// The app's part in spec review: the runner gets a publisher over the anchor's Finisher, and every poll of a watched
/// request reaches the runner, which answers a spec gate from it (`SpecGateTests` covers the answers).
@MainActor
final class SpecGateIntegrationTests: XCTestCase {
    private var root = ""
    private var controllers: [ProjectWindowController] = []
    private var managers: [SessionManager] = []

    override func setUp() async throws {
        root = NSTemporaryDirectory() + "moka-specgate-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for c in controllers { c.prWatcher?.stop(); c.close() }
        controllers = []
        for m in managers { m.shutdown() }
        managers = []
        try? FileManager.default.removeItem(atPath: root)
        try? FileManager.default.removeItem(atPath: root + "-store")
    }

    private func controller() -> ProjectWindowController {
        let environment = AppEnvironment(store: ProjectStore(baseURL: URL(fileURLWithPath: root + "-store/app-data")))
        let c = ProjectWindowController(project: ProjectRecord(name: "specgate", rootPath: root), environment: environment)
        controllers.append(c)
        return c
    }

    func testRunnerGetsAPublisherAndPollsReachIt() async throws {
        let c = controller()
        let store = WorkflowStore(directory: URL(fileURLWithPath: root + "-store/runs"))
        let runner = WorkflowRunner(store: store, sessions: FakeHost(), reviewer: FakeReviewer(), git: FakeGit(),
                                    commands: FakeCommands(), roles: { _ in nil })
        c.installWorkflows(runner, library: WorkflowLibrary(projectRoot: root, userDirectory: URL(fileURLWithPath: root + "-store/user")),
                           git: FakeGit())
        XCTAssertTrue(runner.specPublisher is FinisherSpecPublisher)

        // The watcher hands each poll to the runner (no gate waits here: nothing is read from the request).
        let m = SessionManager(projectRoot: root, store: SessionStore(directory: URL(fileURLWithPath: root + "-store/sessions")),
                               settings: AppSettings(), projectSettings: ProjectSettings(), profiles: [])
        managers.append(m)
        c.installPRWatcher(for: m)
        XCTAssertNotNil(c.prWatcher?.fixRounds, "review fix rounds follow every poll")
        let onPolled = try XCTUnwrap(c.prWatcher?.onPolled)
        let backend = CountingBackend()
        await onPolled(UUID(), PullRequestStatus(state: .open, title: "T", isDraft: true, reviewDecision: "approved",
                                                 checksStatus: nil, hasConflicts: false, headSHA: "h", unresolvedThreads: 0),
                       backend)
        XCTAssertEqual(backend.reviewCalls, 0)
    }
}

private final class CountingBackend: ReviewBackend, @unchecked Sendable {
    var reviewCalls = 0
    var provider: ReviewProvider { .github }
    func reviews(number: Int) async throws -> [PullRequestReview] { reviewCalls += 1; return [] }
    func status(number: Int) async throws -> PullRequestStatus { throw ReviewError.failed("unused") }
    func close(number: Int) async throws {}
    func list(state: ReviewListFilter) async throws -> [PullRequestSummary] { [] }
    func summary(number: Int) async throws -> PullRequestSummary { throw ReviewError.failed("unused") }
    func details(number: Int) async throws -> PullRequestDetails { throw ReviewError.failed("unused") }
    func diff(number: Int) async throws -> String { "" }
    func revisions(number: Int) async throws -> (base: String?, head: String) { (nil, "") }
    func comment(number: Int, body: String) async throws {}
    func lineComment(number: Int, path: String, line: Int, body: String) async throws {}
    func approve(number: Int) async throws {}
    func merge(number: Int, method: MergeMethod) async throws {}
    func checkout(number: Int) async throws {}
    func createRequest(title: String, body: String, source: String, target: String) async throws -> String { "" }
}
