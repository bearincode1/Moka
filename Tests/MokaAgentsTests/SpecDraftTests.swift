import AppKit
import XCTest
import MokaCore
import MokaReview
@testable import MokaAgents

/// A workflow run's anchor session holding its spec in a draft pull request, then marking it ready at Finish.
@MainActor
final class SpecDraftTests: XCTestCase {
    private var tempRoot = ""
    private var repo = ""
    private var bare = ""
    private var managers: [SessionManager] = []

    override func setUp() async throws {
        tempRoot = canonicalPath(NSTemporaryDirectory() + "spec-\(UUID().uuidString)")
        repo = tempRoot + "/proj"
        bare = tempRoot + "/origin.git"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        for args in [["init", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@example.com"],
                     ["config", "commit.gpgsign", "false"]] {
            _ = try await git(args)
        }
        try "hello\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        _ = try await git(["add", "-A"]); _ = try await git(["commit", "-m", "init"])
        _ = try await Shell.output("git", ["init", "--bare", "-b", "main", bare], cwd: tempRoot)
        _ = try await git(["remote", "add", "origin", bare])
    }

    override func tearDown() async throws {
        for m in managers { m.shutdown() }
        managers = []
        try? await Task.sleep(nanoseconds: 300_000_000)
        try? FileManager.default.removeItem(atPath: tempRoot)
    }

    private func git(_ args: [String], cwd: String? = nil) async throws -> String {
        try await Shell.output("git", args, cwd: cwd ?? repo).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A finished session whose agent created a.php (uncommitted) in its worktree.
    private func session() async throws -> (SessionManager, UUID) {
        let path = try XCTUnwrap(Bundle.module.path(forResource: "fake_acp_agent", ofType: "py", inDirectory: "Fixtures"))
        let p = AgentProfile(id: "fake", name: "Fake", icon: "x", command: "/usr/bin/env", args: ["python3", path, "basic"])
        let m = SessionManager(projectRoot: repo, store: SessionStore(directory: URL(fileURLWithPath: tempRoot + "/store")),
                               settings: AppSettings(), projectSettings: ProjectSettings(), profiles: [p])
        managers.append(m)
        let id = try await m.start(title: "Add a file", prompt: "go", attachments: [], profileID: "fake")
        let end = Date().addingTimeInterval(15)
        while m.sessions.first(where: { $0.id == id })?.status != .doneUnreviewed {
            if Date() > end { XCTFail("timeout"); throw CancellationError() }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        return (m, id)
    }

    private func rec(_ m: SessionManager, _ id: UUID) -> AgentSessionRecord? { m.sessions.first { $0.id == id } }

    func testPublishSpecCommitsPushesAndOpensDraft() async throws {
        let (m, id) = try await session()
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        let mock = MockBackend(); mock.createdURL = "https://github.com/o/r/pull/7"
        let f = Finisher(manager: m, mainWorktree: repo, backend: mock)

        let first = try await f.publishSpec(id, title: "Spec: Add a file", body: "Spec under review.", message: "Spec: add-a-file")
        XCTAssertEqual(first.url, "https://github.com/o/r/pull/7")
        XCTAssertEqual(first.seen, [])
        let log = try await git(["log", "main..agent/add-a-file", "--format=%s"])
        XCTAssertEqual(log, "Spec: add-a-file")
        let remoteTip = try await git(["rev-parse", "agent/add-a-file"], cwd: bare)
        let localTip = try await git(["rev-parse", "agent/add-a-file"])
        XCTAssertEqual(remoteTip, localTip)
        XCTAssertEqual(mock.drafts, [.init(title: "Spec: Add a file", body: "Spec under review.", source: "agent/add-a-file",
                                           target: "main")])
        XCTAssertTrue(mock.calls.isEmpty, "a draft, not a ready request")
        var r = try XCTUnwrap(rec(m, id))
        XCTAssertEqual(r.pr?.number, 7)
        XCTAssertEqual(r.pr?.specDraft, true)
        XCTAssertEqual(r.pr?.watching, true)
        XCTAssertEqual(r.finish, FinishState.none, "a spec in review is not a finished session")
        XCTAssertEqual(SessionFormat.phaseText(r), "Spec in review")

        // The next revision: committed and pushed to the same draft.
        try "more\n".write(toFile: wt + "/more.txt", atomically: true, encoding: .utf8)
        _ = try await f.publishSpec(id, title: "Spec: Add a file", body: "b", message: "Spec: add-a-file (revision 2)")
        let pushed = try await git(["log", "-1", "--format=%s", "agent/add-a-file"], cwd: bare)
        XCTAssertEqual(pushed, "Spec: add-a-file (revision 2)")
        XCTAssertEqual(mock.drafts.count, 1)
        r = try XCTUnwrap(rec(m, id))
        let tip2 = try await git(["rev-parse", "agent/add-a-file"])
        XCTAssertEqual(r.tipCommit, tip2)

        // Nothing changed: no commit, still pushed.
        let before = try await git(["rev-parse", "agent/add-a-file"])
        _ = try await f.publishSpec(id, title: "t", body: "b", message: "Spec: add-a-file (revision 3)")
        let after = try await git(["rev-parse", "agent/add-a-file"])
        XCTAssertEqual(after, before)
    }

    func testPublishSpecReadsReviewsBeforePushing() async throws {
        let (m, id) = try await session()
        let mock = MockBackend(); mock.createdURL = "https://github.com/o/r/pull/7"
        let f = Finisher(manager: m, mainWorktree: repo, backend: mock)
        _ = try await f.publishSpec(id, title: "t", body: "b", message: "Spec: x")
        mock.reviewList = [PullRequestReview(id: "r1", author: "ana", state: .changesRequested),
                           PullRequestReview(id: "r2", author: "bo", state: .commented)]
        let again = try await f.publishSpec(id, title: "t", body: "b", message: "Spec: x (revision 2)")
        XCTAssertEqual(again.url, "https://github.com/o/r/pull/7")
        XCTAssertEqual(again.seen, ["r1", "r2"])

        // Only what was there when the gate was answered is seen; reviews made while the step revised are not.
        let answered = Date(timeIntervalSince1970: 1_000)
        mock.reviewList = [PullRequestReview(id: "r1", author: "ana", state: .changesRequested, submittedAt: answered.addingTimeInterval(-60)),
                           PullRequestReview(id: "r2", author: "bo", state: .changesRequested, submittedAt: answered.addingTimeInterval(60)),
                           PullRequestReview(id: "r3", author: "cy", state: .approved)]
        let third = try await f.publishSpec(id, title: "t", body: "b", message: "Spec: x (revision 3)", seenBefore: answered)
        XCTAssertEqual(third.seen, ["r1", "r3"], "a review with no time (GitLab) counts as seen")
    }

    func testClosedSpecDraftIsLetGoOf() async throws {
        let (m, id) = try await session()
        m.attachSpecRequest(id, url: "https://github.com/o/r/pull/7")
        let before = try XCTUnwrap(rec(m, id)).status
        m.updatePullRequest(id, status: .mock(.closed), error: nil, at: Date())
        let r = try XCTUnwrap(rec(m, id))
        XCTAssertNil(r.pr, "the run's gate is answered in Moka now: nothing left to follow or clean up")
        XCTAssertEqual(r.status, before, "the run's session is not done")
        XCTAssertEqual(r.finish, FinishState.none)

        // A normal request still makes its session done.
        m.markFinished(id, .mrOpened("https://github.com/o/r/pull/8"))
        m.updatePullRequest(id, status: .mock(.closed), error: nil, at: Date())
        XCTAssertEqual(rec(m, id)?.reviewPhase, .closed)
    }

    func testPushAndMarkReady() async throws {
        let (m, id) = try await session()
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        let mock = MockBackend(); mock.createdURL = "https://github.com/o/r/pull/7"
        let f = Finisher(manager: m, mainWorktree: repo, backend: mock)
        _ = try await f.publishSpec(id, title: "t", body: "b", message: "Spec: x")

        try "code\n".write(toFile: wt + "/code.txt", atomically: true, encoding: .utf8)
        try await f.commitPending(id, message: "The code")
        let state = try await f.run(id, .pushAndMarkReady(title: "Add a file", body: "## Summary"), removeWorktree: true)
        XCTAssertEqual(state, .mrOpened("https://github.com/o/r/pull/7"))
        let codePushed = try await git(["log", "-1", "--format=%s", "agent/add-a-file"], cwd: bare)
        XCTAssertEqual(codePushed, "The code")
        XCTAssertEqual(mock.edits.map(\.number), [7])
        XCTAssertEqual(mock.edits.first?.title, "Add a file")
        XCTAssertEqual(mock.edits.first?.body, "## Summary")
        XCTAssertEqual(mock.readied, [7])
        XCTAssertEqual(mock.drafts.count, 1)
        XCTAssertTrue(mock.calls.isEmpty)
        let r = try XCTUnwrap(rec(m, id))
        XCTAssertEqual(r.finish, FinishState.mrOpened("https://github.com/o/r/pull/7"))
        XCTAssertNil(r.pr?.specDraft)
        XCTAssertEqual(SessionFormat.phaseText(r), "In review")
        XCTAssertTrue(FileManager.default.fileExists(atPath: wt), "a push keeps the worktree")

        // Not a draft any more: marking ready again is refused.
        do { _ = try await f.run(id, .pushAndMarkReady(title: "t", body: "b"), removeWorktree: false); XCTFail("no draft") } catch {}
    }

    func testSheetOffersPushAndMarkReady() async throws {
        let (m, id) = try await session()
        m.attachSpecRequest(id, url: "https://github.com/o/r/pull/7")
        let calls = CallCount()
        let sheet = FinishSessionSheet(manager: m, sessionID: id, mainWorktree: repo, backend: MockBackend(), defaultAction: "merge")
        sheet.describe = { _ in
            calls.n += 1
            return (PRContext(request: "Add a file", agentName: "Fake"), FakeWriterAgent(reply: "TITLE: Add a.php\n---\n## Summary"))
        }
        let end = Date().addingTimeInterval(15)
        while sheet.selectedOption != .request || sheet.writing || sheet.titleText != "Add a.php" {
            if Date() > end { XCTFail("timeout"); return }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(calls.n, 1, "the writer runs for the code's description")
        XCTAssertFalse(sheet.mergeOptionVisible)
        XCTAssertEqual(sheet.requestOptionTitle, "Push and mark ready #7")
        XCTAssertTrue(sheet.requestFieldsVisible)
        XCTAssertFalse(sheet.removeOptionVisible)
        XCTAssertEqual(sheet.selectedAction.map { "\($0)" }?.hasPrefix("pushAndMarkReady"), true)

        // A session whose request is a normal one only pushes to it.
        m.markFinished(id, .mrOpened("https://github.com/o/r/pull/7"))
        let normal = FinishSessionSheet(manager: m, sessionID: id, mainWorktree: repo, backend: MockBackend(), defaultAction: "merge")
        let other = CallCount()
        normal.describe = { _ in other.n += 1; return (PRContext(request: "x", agentName: "Fake"), nil) }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(normal.requestOptionTitle, "Push changes to #7")
        XCTAssertFalse(normal.requestFieldsVisible)
        XCTAssertEqual(other.n, 0)
        XCTAssertEqual(normal.selectedAction.map { "\($0)" }, "pushToOpenRequest")
    }
}
