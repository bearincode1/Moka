import AppKit
import XCTest
import UserNotifications
import MokaCore
import MokaAgents
import MokaReview
import MokaWorkflows
@testable import MokaApp

private final class StatusBackend: ReviewBackend, @unchecked Sendable {
    var provider: ReviewProvider { .github }
    let result: PullRequestStatus
    private let lock = NSLock()
    private var _calls = 0
    var calls: Int { lock.withLock { _calls } }
    init(_ result: PullRequestStatus) { self.result = result }
    func status(number: Int) async throws -> PullRequestStatus { lock.withLock { _calls += 1 }; return result }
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

@MainActor
final class PullRequestWatchIntegrationTests: XCTestCase {
    private var root = ""
    private var storeDir: URL!
    private var controllers: [ProjectWindowController] = []
    private var managers: [SessionManager] = []

    override func setUp() async throws {
        root = NSTemporaryDirectory() + "moka-prwatch-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        storeDir = URL(fileURLWithPath: root + "-store", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for c in controllers { c.prWatcher?.stop(); c.close() }
        controllers = []
        for m in managers { m.shutdown() }
        managers = []
        try? FileManager.default.removeItem(atPath: root)
        try? FileManager.default.removeItem(at: storeDir)
    }

    /// A controller with a session manager holding one session whose PR #4 is open, and captured notifications.
    private func setUpWatch(_ backend: StatusBackend) -> (ProjectWindowController, SessionManager, UUID, () -> [(String, String)]) {
        var rec = AgentSessionRecord(title: "Add a file", profileID: "fake", worktreePath: root + "/wt", branch: "agent/x",
                                     baseBranch: "main", status: .idle, finish: .mrOpened("https://github.com/o/r/pull/4"))
        rec.pr = SessionPullRequest(url: "https://github.com/o/r/pull/4", number: 4)
        let sessionStore = URL(fileURLWithPath: root + "-sessions", isDirectory: true)
        try? FileManager.default.createDirectory(at: sessionStore, withIntermediateDirectories: true)
        SessionStore(directory: sessionStore).save([rec])
        let m = SessionManager(projectRoot: root, store: SessionStore(directory: sessionStore), settings: AppSettings(),
                               projectSettings: ProjectSettings(), profiles: [])
        managers.append(m)
        let environment = AppEnvironment(store: ProjectStore(baseURL: storeDir.appendingPathComponent("app-data")))
        let c = ProjectWindowController(project: ProjectRecord(name: "prwatch", rootPath: root), environment: environment)
        controllers.append(c)
        c.agentNotificationsOverride = true
        final class Box { var delivered: [(String, String)] = [] }
        let box = Box()
        c.agentCenter = AgentCenter { request in box.delivered.append((request.content.title, request.content.body)) }
        c.prBackendOverride = backend
        c.installPRWatcher(for: m)
        return (c, m, rec.id, { box.delivered })
    }

    private func waitFor(_ what: String, _ cond: () -> Bool) async throws {
        let end = Date().addingTimeInterval(10)
        while !cond() {
            if Date() > end { XCTFail("timeout waiting for \(what)"); throw CancellationError() }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    /// A project opened with a PR to follow starts following it at once, without the Agents tool being shown.
    func testWatcherStartsWithTheWindowWhenAPRIsFollowed() throws {
        let environment = AppEnvironment(store: ProjectStore(baseURL: storeDir.appendingPathComponent("app-data")))
        let project = ProjectRecord(name: "prwatch", rootPath: root)
        var rec = AgentSessionRecord(title: "Add a file", profileID: "fake", worktreePath: root + "/wt", branch: "agent/x",
                                     baseBranch: "main", status: .idle, finish: .mrOpened("https://github.com/o/r/pull/4"))
        rec.pr = SessionPullRequest(url: "https://github.com/o/r/pull/4", number: 4)
        let dir = environment.store.baseURL.appendingPathComponent("projects/\(project.id.uuidString)-agents", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        SessionStore(directory: dir).save([rec])
        let c = ProjectWindowController(project: project, environment: environment)
        controllers.append(c)
        try XCTSkipUnless(c.agentsEnabled, "the agents plugin is switched off in Settings")
        XCTAssertNotNil(c.agentManager)
        XCTAssertNotNil(c.prWatcher)
    }

    func testWatcherGivesRoundsTheRunner() throws {
        let backend = StatusBackend(PullRequestStatus(state: .open, title: "T", isDraft: false, reviewDecision: nil,
                                                      checksStatus: nil, hasConflicts: false, headSHA: "h", unresolvedThreads: 0))
        let (c, _, _, _) = setUpWatch(backend)
        XCTAssertNotNil(c.prWatcher?.fixRounds?.runs, "rounds can ask the window's runner")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let r = WorkflowRunner(store: WorkflowStore(directory: dir), sessions: FakeHost(), reviewer: FakeReviewer(),
                               git: FakeGit(), commands: FakeCommands(), roles: { _ in nil })
        c.workflowRunner = r
        XCTAssertTrue((c.prWatcher?.fixRounds?.runs?() as? WorkflowRunner) === r)
    }

    func testMergedEventNotifiesAndMarksDone() async throws {
        let backend = StatusBackend(PullRequestStatus(state: .merged, title: "T", isDraft: false, reviewDecision: nil,
                                                      checksStatus: nil, hasConflicts: false, headSHA: "h", unresolvedThreads: 0))
        let (c, m, id, delivered) = setUpWatch(backend)
        await c.prWatcher?.pollNow(force: true)
        try await waitFor("merged") { m.sessions.first { $0.id == id }?.status == .done }
        try await waitFor("notification") { !delivered().isEmpty }
        XCTAssertEqual(delivered().count, 1)
        XCTAssertEqual(delivered().first?.0, "Add a file")
        XCTAssertEqual(delivered().first?.1, "#4 was merged")
    }

    func testWindowFocusPolls() async throws {
        let backend = StatusBackend(PullRequestStatus(state: .open, title: "T", isDraft: false, reviewDecision: nil,
                                                      checksStatus: nil, hasConflicts: false, headSHA: "h", unresolvedThreads: 0))
        let (c, _, _, _) = setUpWatch(backend)
        try await waitFor("start poll") { backend.calls == 1 && c.prWatcher?.isPolling == false }
        c.pullRequestsNeedRefresh()
        try await waitFor("focus poll") { backend.calls == 2 }
    }

    func testNotificationBodies() {
        XCTAssertEqual(AgentCenter.pullRequestBody(.changesRequested, number: 4, base: "main"), "Changes requested on #4")
        XCTAssertEqual(AgentCenter.pullRequestBody(.checksFailed, number: 4, base: "main"), "Checks failed on #4")
        XCTAssertEqual(AgentCenter.pullRequestBody(.conflict, number: 4, base: "main"), "#4 conflicts with main")
        XCTAssertEqual(AgentCenter.pullRequestBody(.newComments(1), number: 4, base: "main"), "1 new comment on #4")
        XCTAssertEqual(AgentCenter.pullRequestBody(.newComments(3), number: 4, base: "main"), "3 new comments on #4")
        XCTAssertEqual(AgentCenter.pullRequestBody(.merged, number: 4, base: "main"), "#4 was merged")
        XCTAssertEqual(AgentCenter.pullRequestBody(.closed, number: 4, base: "main"), "#4 was closed")
        XCTAssertNil(AgentCenter.pullRequestBody(.approved, number: 4, base: "main"))
    }

    func testPullRequestBodiesForFixes() {
        XCTAssertEqual(AgentCenter.pullRequestBody(.fixesReady("2 comments"), number: 4, base: "main"), "Fixes ready on #4 · 2 comments")
        XCTAssertEqual(AgentCenter.pullRequestBody(.fixesPushed("a1b2c3d"), number: 4, base: "main"), "Pushed review fixes to #4 (a1b2c3d)")
        XCTAssertEqual(AgentCenter.pullRequestBody(.needsYou("Conflict markers left in a.php."), number: 4, base: "main"),
                       "#4 needs you: Conflict markers left in a.php.")
    }
}
