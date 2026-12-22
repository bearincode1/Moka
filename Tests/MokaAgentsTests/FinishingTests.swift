import AppKit
import XCTest
import MokaCore
import MokaGit
import MokaGitUI
import MokaReview
@testable import MokaAgents

final class MockBackend: ReviewBackend, @unchecked Sendable {
    struct Call: Equatable { var title: String; var body: String; var source: String; var target: String }
    private let lock = NSLock()
    private var _calls: [Call] = []
    var calls: [Call] { lock.lock(); defer { lock.unlock() }; return _calls }
    var provider: ReviewProvider { .github }
    func list(state: ReviewListFilter) async throws -> [PullRequestSummary] { [] }
    func summary(number: Int) async throws -> PullRequestSummary { throw ReviewError.failed("unused") }
    /// What `details` returns: the request's comments, by `requestAuthor`. Throws while nil.
    var comments: [ReviewComment]?
    var requestAuthor = "me"
    func details(number: Int) async throws -> PullRequestDetails {
        guard let comments = lock.withLock({ self.comments }) else { throw ReviewError.failed("unused") }
        return (PullRequestSummary(number: number, title: "T", author: requestAuthor, sourceBranch: "s", targetBranch: "main",
                                   state: "open", isDraft: false, url: "u"), "", comments, [])
    }
    /// What `checks` returns.
    var checkList: [ReviewCheck] = []
    func checks(number: Int) async throws -> [ReviewCheck] { checkList }
    private var _replies: [(id: String, body: String)] = []
    var replies: [(id: String, body: String)] { lock.withLock { _replies } }
    func postReply(number: Int, to comment: ReviewComment, body: String) async throws {
        lock.withLock { _replies.append((comment.id, body)) }
    }
    func diff(number: Int) async throws -> String { "" }
    func revisions(number: Int) async throws -> (base: String?, head: String) { (nil, "head") }
    func comment(number: Int, body: String) async throws {}
    func lineComment(number: Int, path: String, line: Int, body: String) async throws {}
    func approve(number: Int) async throws {}
    func merge(number: Int, method: MergeMethod) async throws {}
    func checkout(number: Int) async throws {}
    func createRequest(title: String, body: String, source: String, target: String) async throws -> String {
        lock.withLock { _calls.append(Call(title: title, body: body, source: source, target: target)) }
        return createdURL
    }
    /// The URL `createRequest` returns.
    var createdURL = "https://example.com/pr/1"
    /// What `status` returns (or throws), in order; the last one repeats.
    var statuses: [Result<PullRequestStatus, Error>] = [.success(.mock())]
    private var _statusCalls = 0
    var statusCalls: Int { lock.withLock { _statusCalls } }
    private var _closed: [Int] = []
    var closed: [Int] { lock.withLock { _closed } }
    /// Delay inside `status`, to observe overlapping calls.
    var statusDelay: UInt64 = 0
    private var _inFlight = 0, _maxInFlight = 0
    var maxInFlight: Int { lock.withLock { _maxInFlight } }
    func status(number: Int) async throws -> PullRequestStatus {
        let r: Result<PullRequestStatus, Error> = lock.withLock {
            _statusCalls += 1
            _inFlight += 1; _maxInFlight = max(_maxInFlight, _inFlight)
            return statuses.count > 1 ? statuses.removeFirst() : statuses[0]
        }
        if statusDelay > 0 { try? await Task.sleep(nanoseconds: statusDelay) }
        lock.withLock { _inFlight -= 1 }
        return try r.get()
    }
    func close(number: Int) async throws { lock.withLock { _closed.append(number) } }

    // Spec review in a draft request.
    private var _drafts: [Call] = [], _edits: [(number: Int, title: String, body: String)] = [], _readied: [Int] = []
    var drafts: [Call] { lock.withLock { _drafts } }
    var edits: [(number: Int, title: String, body: String)] { lock.withLock { _edits } }
    var readied: [Int] { lock.withLock { _readied } }
    /// What `reviews` returns.
    var reviewList: [PullRequestReview] = []
    func createDraftRequest(title: String, body: String, source: String, target: String) async throws -> String {
        lock.withLock { _drafts.append(Call(title: title, body: body, source: source, target: target)) }
        return createdURL
    }
    func editRequest(number: Int, title: String, body: String) async throws {
        lock.withLock { _edits.append((number, title, body)) }
    }
    func markReady(number: Int) async throws { lock.withLock { _readied.append(number) } }
    func reviews(number: Int) async throws -> [PullRequestReview] { reviewList }
}

extension PullRequestStatus {
    static func mock(_ state: State = .open, decision: String? = nil, checks: String? = nil, conflicts: Bool = false,
                     unresolved: Int? = 0, head: String = "h") -> PullRequestStatus {
        PullRequestStatus(state: state, title: "T", isDraft: false, reviewDecision: decision, checksStatus: checks,
                          hasConflicts: conflicts, headSHA: head, unresolvedThreads: unresolved)
    }
}

final class CallCount { var n = 0 }

@MainActor
final class FinishingTests: XCTestCase {
    private var tempRoot = ""
    private var repo = ""
    private var storeDir = ""
    private var managers: [SessionManager] = []

    override func setUp() async throws {
        tempRoot = canonicalPath(NSTemporaryDirectory() + "fin-\(UUID().uuidString)")
        repo = tempRoot + "/proj"
        storeDir = tempRoot + "/store"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: storeDir, withIntermediateDirectories: true)
        for args in [["init", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@example.com"],
                     ["config", "commit.gpgsign", "false"]] {
            _ = try await Shell.output("git", args, cwd: repo)
        }
        try "hello\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        _ = try await Shell.output("git", ["add", "-A"], cwd: repo)
        _ = try await Shell.output("git", ["commit", "-m", "init"], cwd: repo)
    }

    override func tearDown() async throws {
        for m in managers { m.shutdown() }
        managers = []
        try? await Task.sleep(nanoseconds: 300_000_000)
        try? FileManager.default.removeItem(atPath: tempRoot)
    }

    private func manager() throws -> SessionManager {
        let path = try XCTUnwrap(Bundle.module.path(forResource: "fake_acp_agent", ofType: "py", inDirectory: "Fixtures"))
        let p = AgentProfile(id: "fake", name: "Fake", icon: "x", command: "/usr/bin/env", args: ["python3", path, "basic"])
        let m = SessionManager(projectRoot: repo, store: SessionStore(directory: URL(fileURLWithPath: storeDir)),
                               settings: AppSettings(), projectSettings: ProjectSettings(), profiles: [p])
        managers.append(m)
        return m
    }

    private func waitFor(_ what: String, timeout: Double = 15, _ cond: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { XCTFail("timeout waiting for \(what)"); throw CancellationError() }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    /// A finished session whose agent created a.php (uncommitted) in its worktree.
    private func session(_ m: SessionManager, title: String = "Add a file") async throws -> UUID {
        let id = try await m.start(title: title, prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("done") { m.sessions.first { $0.id == id }?.status == .doneUnreviewed }
        return id
    }

    private func git(_ args: [String], cwd: String? = nil) async throws -> String {
        try await Shell.output("git", args, cwd: cwd ?? repo)
    }

    private func rec(_ m: SessionManager, _ id: UUID) -> AgentSessionRecord? { m.sessions.first { $0.id == id } }

    func testReviewShowsSelectedFileAsHighlightedDiff() async throws {
        _ = NSApplication.shared
        let m = try manager(); let id = try await session(m)
        let root = try XCTUnwrap(rec(m, id)).worktreePath
        try "<?php\necho \"Welcome!\";\n".write(toFile: root + "/a.php", atomically: true, encoding: .utf8)
        try "<?php\nfunction b() { return 1; }\n".write(toFile: root + "/b.php", atomically: true, encoding: .utf8)
        await m.refreshReview(id)
        let view = ReviewChangesView(manager: m, sessionID: id, settings: AppSettings())
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
        win.contentView = view
        win.appearance = NSAppearance(named: .darkAqua)
        let a = try XCTUnwrap(view.files.first { $0.path == "a.php" })
        await view.open(a)
        XCTAssertEqual(view.selectedFile, a)
        func descendants(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(descendants) }
        view.layoutSubtreeIfNeeded()
        let texts = descendants(view).compactMap { $0 as? NSTextView }.filter { !$0.isHiddenOrHasHiddenAncestor }
        XCTAssertEqual(texts.count, FileDiffView.preferredMode == .sideBySide ? 2 : 1)
        XCTAssertTrue(texts.contains { $0.string.contains("Welcome!") })
        // Both files are listed; nothing is kept by viewing them.
        let table = try XCTUnwrap(descendants(view).compactMap { $0 as? NSTableView }.first)
        XCTAssertEqual(table.numberOfRows, 2 + Set(view.files.map(\.isLastTurn)).count, "a heading per group and two files")
        XCTAssertEqual(m.pendingFiles(id).count, 2)
        if let path = ProcessInfo.processInfo.environment["MOKA_REVIEW_SNAPSHOT"], let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
    }

    func testKeepMovesToTheNextFile() async throws {
        _ = NSApplication.shared
        let m = try manager(); let id = try await session(m)
        let root = try XCTUnwrap(rec(m, id)).worktreePath
        try "<?php\n".write(toFile: root + "/b.php", atomically: true, encoding: .utf8)
        await m.refreshReview(id)
        let view = ReviewChangesView(manager: m, sessionID: id, settings: AppSettings())
        let a = try XCTUnwrap(view.files.first { $0.path == "a.php" })
        await view.open(a)
        await view.keep(a)
        try await waitFor("next file selected") { view.selectedFile?.path == "b.php" }
        XCTAssertEqual(m.pendingFiles(id).map(\.path), ["b.php"])
    }

    func testReviewKeepsOnlyOnExplicitAction() async throws {
        _ = NSApplication.shared
        let m = try manager(); let id = try await session(m)
        let view = ReviewChangesView(manager: m, sessionID: id, settings: AppSettings())
        let file = try XCTUnwrap(view.files.first)
        XCTAssertEqual(file.path, "a.php")
        let existingWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        defer { NSApp.windows.filter { !existingWindows.contains(ObjectIdentifier($0)) }.forEach { $0.close() } }
        await view.open(file)
        XCTAssertTrue(NSApp.windows.allSatisfy { existingWindows.contains(ObjectIdentifier($0)) }, "Review should stay inline")
        var maximized: [Bool] = []
        view.onMaximizeChange = { maximized.append($0) }
        view.setMaximized(true)
        view.setMaximized(false)
        XCTAssertEqual(maximized, [true, false])
        XCTAssertTrue(NSApp.windows.allSatisfy { existingWindows.contains(ObjectIdentifier($0)) })
        var edited: String?
        view.onEdit = { edited = "\($0):\($1)" }
        view.edit(file)
        XCTAssertEqual(edited, try XCTUnwrap(rec(m, id)).worktreePath + "/a.php:1")
        XCTAssertEqual(view.files, [file])
        XCTAssertEqual(rec(m, id)?.status, .doneUnreviewed)
        await view.keep(file)
        XCTAssertTrue(view.files.isEmpty)
    }

    func testCommitAndMergeLocally() async throws {
        let m = try manager(); let id = try await session(m)
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        try await f.commitPending(id, message: "Add a file")
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        let v1 = try await git(["status", "--porcelain"], cwd: wt)
        XCTAssertEqual(v1, "")
        let state = try await f.run(id, .mergeLocally(strategy: .merge), removeWorktree: true)
        XCTAssertEqual(state, .merged)
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo + "/a.php"))
        XCTAssertEqual(rec(m, id)?.finish, .merged)   // the record stays as history
        XCTAssertEqual(rec(m, id)?.status, .done)
        XCTAssertEqual(rec(m, id)?.worktreeRemoved, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: wt))
        let v2 = try await git(["branch", "--list", "agent/add-a-file"])
        XCTAssertFalse(v2.contains("agent/"))
        let v3 = try await git(["log", "--merges", "--oneline"])
        XCTAssertTrue(v3.contains("Merge"))
    }

    func testSquashMakesOneCommitWithSessionTitle() async throws {
        let m = try manager(); let id = try await session(m, title: "Squash me")
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        try "x".write(toFile: wt + "/b.txt", atomically: true, encoding: .utf8)
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        try await f.commitPending(id, message: "one")
        try "y".write(toFile: wt + "/c.txt", atomically: true, encoding: .utf8)
        try await f.commitPending(id, message: "two")
        _ = try await f.run(id, .mergeLocally(strategy: .squash), removeWorktree: false)
        let v4 = try await git(["rev-list", "--count", "main"])
        XCTAssertEqual(v4.trimmingCharacters(in: .whitespacesAndNewlines), "2")
        let v5 = try await git(["log", "-1", "--format=%s"])
        XCTAssertEqual(v5.trimmingCharacters(in: .whitespacesAndNewlines), "Squash me")
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo + "/c.txt"))
        XCTAssertEqual(rec(m, id)?.finish, .merged)
        XCTAssertEqual(rec(m, id)?.status, .done)
    }

    func testCherryPick() async throws {
        let m = try manager(); let id = try await session(m)
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        try await f.commitPending(id, message: "one")
        try "y".write(toFile: wt + "/c.txt", atomically: true, encoding: .utf8)
        try await f.commitPending(id, message: "two")
        let state = try await f.run(id, .mergeLocally(strategy: .cherryPick), removeWorktree: false)
        XCTAssertEqual(state, .merged)
        let v6 = try await git(["rev-list", "--count", "main"])
        XCTAssertEqual(v6.trimmingCharacters(in: .whitespacesAndNewlines), "3")
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo + "/a.php"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo + "/c.txt"))
    }

    func testMergeRequiresCleanMainWorktree() async throws {
        let m = try manager(); let id = try await session(m)
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        try await f.commitPending(id, message: "x")
        try "dirty".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        do { _ = try await f.run(id, .mergeLocally(strategy: .merge), removeWorktree: true); XCTFail("should throw") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo + "/a.php"))
        XCTAssertEqual(rec(m, id)?.finish, FinishState.none)
    }

    func testMergeConflictThrowsAndKeepsSession() async throws {
        let m = try manager(); let id = try await session(m)
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        try "agent version".write(toFile: wt + "/a.php", atomically: true, encoding: .utf8)
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        try await f.commitPending(id, message: "agent")
        try "main version".write(toFile: repo + "/a.php", atomically: true, encoding: .utf8)
        _ = try await git(["add", "-A"]); _ = try await git(["commit", "-m", "main a"])
        do { _ = try await f.run(id, .mergeLocally(strategy: .merge), removeWorktree: true); XCTFail("should throw") }
        catch { XCTAssertTrue(error is GitError, "\(error)") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo + "/.git/MERGE_HEAD"))
        XCTAssertNotNil(rec(m, id))
        XCTAssertEqual(rec(m, id)?.finish, FinishState.none)
        XCTAssertNotEqual(rec(m, id)?.status, .done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: wt))
    }

    func testDiscardRemovesEverything() async throws {
        let m = try manager(); let id = try await session(m)
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        let state = try await f.run(id, .discard, removeWorktree: true)
        XCTAssertEqual(state, .discarded)
        XCTAssertNil(rec(m, id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: wt))
        let v7 = try await git(["branch", "--list", "agent/add-a-file"])
        XCTAssertFalse(v7.contains("agent/"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo + "/a.php"))
    }

    func testPushAndRequestUsesBackend() async throws {
        let bare = tempRoot + "/origin.git"
        _ = try await Shell.output("git", ["init", "--bare", "-b", "main", bare], cwd: tempRoot)
        _ = try await git(["remote", "add", "origin", bare])
        _ = try await git(["push", "-u", "origin", "main"])
        let m = try manager(); let id = try await session(m)
        let mock = MockBackend()
        let f = Finisher(manager: m, mainWorktree: repo, backend: mock)
        try await f.commitPending(id, message: "x")
        let state = try await f.run(id, .pushAndOpenRequest(title: "My title", body: "My body"), removeWorktree: false)
        XCTAssertEqual(state, .mrOpened("https://example.com/pr/1"))
        XCTAssertEqual(mock.calls, [.init(title: "My title", body: "My body", source: "agent/add-a-file", target: "main")])
        let v8 = try await git(["branch", "--list", "agent/add-a-file"], cwd: bare)
        XCTAssertTrue(v8.contains("agent/add-a-file"))
        XCTAssertEqual(rec(m, id)?.finish, .mrOpened("https://example.com/pr/1"))
        XCTAssertEqual(rec(m, id)?.status, .done)
    }

    /// A session started from a local branch the server has never seen: the request goes to origin's default branch,
    /// not to a branch that does not exist there (GitLab then shows no changes and a conflict).
    func testRequestTargetsTheDefaultBranchWhenTheBaseWasNeverPushed() async throws {
        let bare = tempRoot + "/origin.git"
        _ = try await Shell.output("git", ["init", "--bare", "-b", "main", bare], cwd: tempRoot)
        _ = try await git(["remote", "add", "origin", bare])
        _ = try await git(["push", "-u", "origin", "main"])
        _ = try await git(["checkout", "-b", "feature/local-only"])
        let m = try manager(); let id = try await session(m)
        XCTAssertEqual(rec(m, id)?.baseBranch, "feature/local-only")
        let mock = MockBackend()
        let f = Finisher(manager: m, mainWorktree: repo, backend: mock)
        try await f.commitPending(id, message: "x")
        _ = try await f.run(id, .pushAndOpenRequest(title: "T", body: "B"), removeWorktree: false)
        XCTAssertEqual(mock.calls.map(\.target), ["main"])
    }

    /// A base the server has keeps being the target.
    func testRequestTargetsThePushedBase() async throws {
        let bare = tempRoot + "/origin.git"
        _ = try await Shell.output("git", ["init", "--bare", "-b", "main", bare], cwd: tempRoot)
        _ = try await git(["remote", "add", "origin", bare])
        _ = try await git(["push", "-u", "origin", "main"])
        _ = try await git(["checkout", "-b", "release/1"])
        _ = try await git(["push", "origin", "release/1"])
        let m = try manager(); let id = try await session(m)
        let mock = MockBackend()
        let f = Finisher(manager: m, mainWorktree: repo, backend: mock)
        try await f.commitPending(id, message: "x")
        _ = try await f.run(id, .pushAndOpenRequest(title: "T", body: "B"), removeWorktree: false)
        XCTAssertEqual(mock.calls.map(\.target), ["release/1"])
    }

    func testRequestWithNoCommitsIsRefusedBeforePushing() async throws {
        let bare = tempRoot + "/origin.git"
        _ = try await Shell.output("git", ["init", "--bare", "-b", "main", bare], cwd: tempRoot)
        _ = try await git(["remote", "add", "origin", bare])
        _ = try await git(["push", "-u", "origin", "main"])
        let m = try manager(); let id = try await session(m)
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        _ = try await git(["clean", "-fd"], cwd: wt)   // the agent's work is dropped: the branch is main's tip
        let mock = MockBackend()
        let f = Finisher(manager: m, mainWorktree: repo, backend: mock)
        do {
            _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: false)
            XCTFail("a branch with no commits beyond its base has nothing to request")
        } catch {
            XCTAssertEqual(error.localizedDescription,
                           "'agent/add-a-file' has no commits beyond 'main', so there is nothing to open a pull/merge request for. Nothing was pushed.")
        }
        XCTAssertTrue(mock.calls.isEmpty)
        let remote = try await git(["branch", "--list", "agent/add-a-file"], cwd: bare)
        XCTAssertFalse(remote.contains("agent/add-a-file"), "nothing pushed")
        XCTAssertEqual(rec(m, id)?.finish, FinishState.none, "not finished")
    }

    func testPushNeverRemovesWorktree() async throws {
        let bare = tempRoot + "/origin.git"
        _ = try await Shell.output("git", ["init", "--bare", "-b", "main", bare], cwd: tempRoot)
        _ = try await git(["remote", "add", "origin", bare])
        let m = try manager(); let id = try await session(m)
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        let mock = MockBackend(); mock.createdURL = "https://github.com/o/r/pull/1"
        let f = Finisher(manager: m, mainWorktree: repo, backend: mock)
        try await f.commitPending(id, message: "x")
        _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: wt))
        XCTAssertEqual(rec(m, id)?.worktreeRemoved, false)
        XCTAssertEqual(rec(m, id)?.reviewPhase, .inReview)
        let tip = try await git(["rev-parse", "agent/add-a-file"]).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(rec(m, id)?.tipCommit, tip)
    }

    func testPushToOpenRequestPushesWithoutCreating() async throws {
        let bare = tempRoot + "/origin.git"
        _ = try await Shell.output("git", ["init", "--bare", "-b", "main", bare], cwd: tempRoot)
        _ = try await git(["remote", "add", "origin", bare])
        let m = try manager(); let id = try await session(m)
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        let opener = MockBackend(); opener.createdURL = "https://github.com/o/r/pull/1"
        try await Finisher(manager: m, mainWorktree: repo, backend: opener).commitPending(id, message: "x")
        _ = try await Finisher(manager: m, mainWorktree: repo, backend: opener).run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: false)
        try "more\n".write(toFile: wt + "/more.txt", atomically: true, encoding: .utf8)
        let mock = MockBackend()
        let f = Finisher(manager: m, mainWorktree: repo, backend: mock)
        try await f.commitPending(id, message: "more")
        let state = try await f.run(id, .pushToOpenRequest, removeWorktree: true)
        XCTAssertEqual(state, .mrOpened("https://github.com/o/r/pull/1"))
        XCTAssertTrue(mock.calls.isEmpty)
        let local = try await git(["rev-parse", "agent/add-a-file"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let remote = try await git(["rev-parse", "agent/add-a-file"], cwd: bare).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(local, remote)
        XCTAssertEqual(rec(m, id)?.tipCommit, local)
        XCTAssertTrue(FileManager.default.fileExists(atPath: wt))
        XCTAssertEqual(rec(m, id)?.reviewPhase, .inReview)
    }

    func testPushToOpenRequestWithoutPRFails() async throws {
        let bare = tempRoot + "/origin.git"
        _ = try await Shell.output("git", ["init", "--bare", "-b", "main", bare], cwd: tempRoot)
        _ = try await git(["remote", "add", "origin", bare])
        let m = try manager(); let id = try await session(m)
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        try await f.commitPending(id, message: "x")
        do { _ = try await f.run(id, .pushToOpenRequest, removeWorktree: false); XCTFail("must refuse without a PR") } catch {}
        let branches = try await git(["branch", "--list", "agent/add-a-file"], cwd: bare)
        XCTAssertFalse(branches.contains("agent/add-a-file"))
    }

    func testSheetHidesRemoveWorktreeForPush() async throws {
        let m = try manager(); let id = try await session(m)
        let sheet = FinishSessionSheet(manager: m, sessionID: id, mainWorktree: repo, backend: MockBackend(), defaultAction: "mr")
        try await waitFor("request option") { sheet.selectedOption == .request }
        XCTAssertFalse(sheet.removeOptionVisible)
        sheet.chooseForTesting(.merge)
        XCTAssertTrue(sheet.removeOptionVisible)
        sheet.chooseForTesting(.request)
        XCTAssertFalse(sheet.removeOptionVisible)
    }

    func testFinishSheetShowsTheRunsFixMode() async throws {
        let bare = tempRoot + "/origin.git"
        _ = try await Shell.output("git", ["init", "--bare", "-b", "main", bare], cwd: tempRoot)
        _ = try await git(["remote", "add", "origin", bare])
        let m = try manager()
        let id = try await m.start(title: "Run", prompt: "go", attachments: [], profileID: "fake", origin: .workflow)
        try await waitFor("done") { m.sessions.first { $0.id == id }?.status == .doneUnreviewed }
        let sheet = FinishSessionSheet(manager: m, sessionID: id, mainWorktree: repo, backend: MockBackend(), defaultAction: "mr")
        sheet.initialFixMode = .auto
        try await waitFor("request option") { sheet.selectedOption == .request }
        XCTAssertTrue(sheet.fixModeVisible, "a run's Finish offers Review fixes too")
        XCTAssertEqual(sheet.chosenFixMode, .auto, "set to the mode chosen when the run was launched")
    }

    func testFinishSheetFixMode() async throws {
        let bare = tempRoot + "/origin.git"
        _ = try await Shell.output("git", ["init", "--bare", "-b", "main", bare], cwd: tempRoot)
        _ = try await git(["remote", "add", "origin", bare])
        _ = try await git(["push", "-q", "origin", "main"])
        let m = try manager(); let id = try await session(m)
        let mock = MockBackend(); mock.createdURL = "https://github.com/o/r/pull/4"
        try await Finisher(manager: m, mainWorktree: repo, backend: mock).commitPending(id, message: "work")
        let sheet = FinishSessionSheet(manager: m, sessionID: id, mainWorktree: repo, backend: mock, defaultAction: "mr")
        try await waitFor("request option") { sheet.selectedOption == .request }
        XCTAssertTrue(sheet.fixModeVisible)
        XCTAssertEqual(sheet.chosenFixMode, .prepare)
        sheet.chooseForTesting(.merge)
        XCTAssertFalse(sheet.fixModeVisible)
        sheet.chooseForTesting(.request)
        sheet.chooseFixModeForTesting(.auto)
        sheet.typeTitleForTesting("Add a file")
        sheet.finishForTesting()
        try await waitFor("finished") { self.rec(m, id)?.pr != nil || !sheet.errorText.isEmpty }
        XCTAssertEqual(sheet.errorText, "")
        XCTAssertEqual(rec(m, id)?.pr?.mode, .auto)
        let again = FinishSessionSheet(manager: m, sessionID: id, mainWorktree: repo, backend: mock, defaultAction: "mr")
        try await waitFor("request option") { again.selectedOption == .request }
        XCTAssertFalse(again.fixModeVisible, "already in review: the mode is on the Pull request section")
    }

    func testSheetOffersOnlyPushAndDiscardWhileInReview() async throws {
        let m = try manager(); let id = try await session(m)
        m.markFinished(id, .mrOpened("https://github.com/o/r/pull/7"))
        let sheet = FinishSessionSheet(manager: m, sessionID: id, mainWorktree: repo, backend: MockBackend(), defaultAction: "merge")
        try await waitFor("request option") { sheet.selectedOption == .request }
        XCTAssertFalse(sheet.mergeOptionVisible)
        XCTAssertEqual(sheet.requestOptionTitle, "Push changes to #7")
        XCTAssertFalse(sheet.requestFieldsVisible)
        XCTAssertFalse(sheet.removeOptionVisible)
        XCTAssertEqual(sheet.selectedAction.map { "\($0)" }, "pushToOpenRequest")
    }

    // MARK: Generated description

    private func describingSheet(_ m: SessionManager, _ id: UUID, agent: FakeWriterAgent,
                                 calls: CallCount? = nil) -> FinishSessionSheet {
        let sheet = FinishSessionSheet(manager: m, sessionID: id, mainWorktree: repo, backend: MockBackend(), defaultAction: "mr")
        sheet.describe = { _ in
            calls?.n += 1
            return (PRContext(request: "Add a file", agentName: "Fake"), agent)
        }
        return sheet
    }

    func testSheetWritesDescription() async throws {
        let m = try manager(); let id = try await session(m)
        let sheet = describingSheet(m, id, agent: FakeWriterAgent(reply: "TITLE: Add a.php\n---\n## Summary\nAdds a file."))
        try await waitFor("draft") { !sheet.writing && sheet.titleText == "Add a.php" }
        XCTAssertTrue(sheet.bodyText.hasPrefix("## Summary\nAdds a file."))
        XCTAssertEqual(sheet.writerNote, "")
        XCTAssertEqual(sheet.selectedAction.map { "\($0)" }?.contains("Add a.php"), true)
    }

    func testUserEditsAreKept() async throws {
        let m = try manager(); let id = try await session(m)
        let sheet = describingSheet(m, id, agent: FakeWriterAgent(reply: "TITLE: Drafted\n---\nDrafted body", delay: 0.5))
        XCTAssertTrue(sheet.writing)
        sheet.typeBodyForTesting("My own words")
        try await waitFor("draft") { !sheet.writing }
        XCTAssertEqual(sheet.bodyText, "My own words")
        XCTAssertEqual(sheet.titleText, "Drafted")
        sheet.regenerateForTesting()
        try await waitFor("regenerated") { !sheet.writing && sheet.bodyText.hasPrefix("Drafted body") }
    }

    func testFallbackNoteShown() async throws {
        struct Boom: LocalizedError { var errorDescription: String? { "boom" } }
        let m = try manager(); let id = try await session(m)
        let sheet = describingSheet(m, id, agent: FakeWriterAgent(error: Boom()))
        try await waitFor("fallback") { !sheet.writing }
        XCTAssertTrue(sheet.writerNote.hasPrefix("Written without an agent"), sheet.writerNote)
        XCTAssertTrue(sheet.bodyText.contains("## Summary"))
    }

    func testNoWriterWhileInReview() async throws {
        let m = try manager(); let id = try await session(m)
        m.markFinished(id, .mrOpened("https://github.com/o/r/pull/7"))
        let calls = CallCount()
        let sheet = describingSheet(m, id, agent: FakeWriterAgent(reply: "TITLE: x\n---\ny"), calls: calls)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(sheet.writing)
        XCTAssertEqual(calls.n, 0)
    }

    func testCloseStopsWriter() async throws {
        let m = try manager(); let id = try await session(m)
        let agent = FakeWriterAgent(reply: "TITLE: Late\n---\nLate body", delay: 2)
        let sheet = describingSheet(m, id, agent: agent)
        try await Task.sleep(nanoseconds: 100_000_000)
        let before = sheet.titleText
        sheet.cancelForTesting()
        try await waitFor("stopped") { agent.stopped >= 1 }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(sheet.titleText, before)
        XCTAssertEqual(rec(m, id)?.finish, FinishState.none)
    }

    func testFinishStopsWriter() async throws {
        let m = try manager(); let id = try await session(m)
        let agent = FakeWriterAgent(reply: "TITLE: Late\n---\nLate body", delay: 2)
        let sheet = describingSheet(m, id, agent: agent)
        sheet.chooseForTesting(.merge)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(sheet.writing)
        let before = sheet.titleText
        sheet.finishForTesting()
        try await waitFor("stopped") { agent.stopped >= 1 }
        XCTAssertFalse(sheet.writing)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(sheet.titleText, before, "nothing is written after finishing")
    }

    func testMergeRefusesDetachedProjectRoot() async throws {
        let m = try manager(); let id = try await session(m)
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        try await f.commitPending(id, message: "x")
        _ = try await git(["checkout", "--detach"])
        do { _ = try await f.run(id, .mergeLocally(strategy: .merge), removeWorktree: false); XCTFail("should throw") }
        catch { XCTAssertTrue("\(error.localizedDescription)".contains("detached"), "\(error)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo + "/a.php"))
    }

    func testMergeWithRemoteBaseComparesAgainstLocalBranch() async throws {
        let bare = tempRoot + "/origin.git"
        _ = try await Shell.output("git", ["init", "--bare", "-b", "main", bare], cwd: tempRoot)
        _ = try await git(["remote", "add", "origin", bare])
        _ = try await git(["push", "-u", "origin", "main"])
        let m = try manager(); let id = try await session(m)
        m.setBaseBranchForTesting(id, "origin/main")
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        try await f.commitPending(id, message: "x")
        _ = try await git(["checkout", "-b", "other"])
        do { _ = try await f.run(id, .mergeLocally(strategy: .merge), removeWorktree: false); XCTFail("should throw") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo + "/a.php"))
        _ = try await git(["checkout", "main"])
        let state = try await f.run(id, .mergeLocally(strategy: .merge), removeWorktree: false)
        XCTAssertEqual(state, .merged)
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo + "/a.php"))
    }

    func testMergeWithShaBaseIsRefused() async throws {
        let m = try manager(); let id = try await session(m)
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        try await f.commitPending(id, message: "x")
        let sha = try await git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        m.setBaseBranchForTesting(id, sha)
        do { _ = try await f.run(id, .mergeLocally(strategy: .merge), removeWorktree: false); XCTFail("should throw") } catch {}
        XCTAssertEqual(rec(m, id)?.finish, FinishState.none)
    }

    func testSendAndResumeOnRemovedWorktreeDoNotLaunchAgent() async throws {
        let m = try manager(); let id = try await session(m)
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        try await f.commitPending(id, message: "x")
        _ = try await f.run(id, .mergeLocally(strategy: .merge), removeWorktree: true)
        let before = m.transcript(id).items.count
        await m.send(id, prompt: "more", attachments: [])
        XCTAssertEqual(rec(m, id)?.status, .done)
        XCTAssertEqual(m.queuedCount(id), 0)
        XCTAssertFalse(m.isConnecting(id))
        let items = m.transcript(id).items
        XCTAssertEqual(items.count, before + 1)
        if case .error(_, let t)? = items.last { XCTAssertTrue(t.contains("worktree was removed")) } else { XCTFail("expected error item") }
        do { try await m.resume(id); XCTFail("should throw") } catch {}
        XCTAssertFalse(m.isConnecting(id))
        XCTAssertEqual(rec(m, id)?.status, .done)
    }

    func testDiscardOfRemovedSessionStillDeletesBranch() async throws {
        let bare = tempRoot + "/origin.git"
        _ = try await Shell.output("git", ["init", "--bare", "-b", "main", bare], cwd: tempRoot)
        _ = try await git(["remote", "add", "origin", bare])
        let m = try manager(); let id = try await session(m)
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        try await f.commitPending(id, message: "x")
        _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: true)   // keeps the branch
        _ = try await f.run(id, .discard, removeWorktree: true)
        let b = try await git(["branch", "--list", "agent/add-a-file"])
        XCTAssertFalse(b.contains("agent/"))
        XCTAssertNil(rec(m, id))
    }

    private func removedAfterMR(_ m: SessionManager, _ id: UUID) async throws -> Finisher {
        let bare = tempRoot + "/origin.git"
        _ = try await Shell.output("git", ["init", "--bare", "-b", "main", bare], cwd: tempRoot)
        _ = try await git(["remote", "add", "origin", bare])
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        try await f.commitPending(id, message: "x")
        _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: true)
        // Pushing keeps the worktree now; remove it as cleanup would (branch kept), for the removed-worktree cases.
        _ = try await m.removeWorktree(id, branch: .keep)
        return f
    }

    func testFinishRefusedForRemovedWorktree() async throws {
        let m = try manager(); let id = try await session(m)
        let f = try await removedAfterMR(m, id)
        do { _ = try await f.run(id, .mergeLocally(strategy: .merge), removeWorktree: false); XCTFail("should throw") } catch {}
        do { _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: false); XCTFail("should throw") } catch {}
        XCTAssertEqual(rec(m, id)?.finish, .mrOpened("https://example.com/pr/1"))
    }

    func testBranchDeletionFailureIsReported() async throws {
        let m = try manager(); let id = try await session(m)
        let f = try await removedAfterMR(m, id)
        // The branch is checked out elsewhere, so `git branch -D` fails.
        _ = try await git(["worktree", "add", tempRoot + "/other", "agent/add-a-file"])
        let r = try await f.runReporting(id, .discard, removeWorktree: true)
        XCTAssertEqual(r.state, .discarded)
        XCTAssertEqual(r.warnings.count, 1)
        XCTAssertTrue(r.warnings[0].contains("agent/add-a-file"), "\(r.warnings)")
    }

    func testMissingBranchIsNotAWarning() async throws {
        let m = try manager(); let id = try await session(m)
        let f = try await removedAfterMR(m, id)
        _ = try await git(["branch", "-D", "agent/add-a-file"])
        let r = try await f.runReporting(id, .discard, removeWorktree: true)
        XCTAssertEqual(r.warnings, [])
    }

    func testDefaultOptionSelection() {
        XCTAssertEqual(FinishSessionSheet.defaultOption(setting: "mr", requestAvailable: true), .request)
        XCTAssertEqual(FinishSessionSheet.defaultOption(setting: "merge", requestAvailable: true), .merge)
        XCTAssertEqual(FinishSessionSheet.defaultOption(setting: "mr", requestAvailable: false), .merge)
        XCTAssertEqual(FinishSessionSheet.defaultOption(setting: "garbage", requestAvailable: true), .request)
    }

    func testPushWithShaBaseThrows() async throws {
        let m = try manager(); let id = try await session(m)
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        try await f.commitPending(id, message: "x")
        let sha = try await git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        m.setBaseBranchForTesting(id, sha)
        do { _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: false); XCTFail("should throw") } catch {}
    }

    // MARK: Review hardening

    private func reviewJSON(_ id: UUID) -> URL { URL(fileURLWithPath: storeDir).appendingPathComponent(id.uuidString).appendingPathComponent("review.json") }

    func testLargeAndBinaryFilesAreListedButNotStored() async throws {
        let m = try manager(); let id = try await session(m)
        let root = try XCTUnwrap(rec(m, id)).worktreePath
        try Data(repeating: 0x61, count: 2 << 20).write(to: URL(fileURLWithPath: root + "/big.txt"))
        try Data([0x89, 0x50, 0, 0x47, 1, 2, 3]).write(to: URL(fileURLWithPath: root + "/bin.dat"))
        await m.refreshReview(id)
        let files = m.pendingFiles(id)
        XCTAssertEqual(Set(files.map(\.path)), ["a.php", "big.txt", "bin.dat"])
        let big = try XCTUnwrap(files.first { $0.path == "big.txt" }), bin = try XCTUnwrap(files.first { $0.path == "bin.dat" })
        guard case .notShown(.tooLarge(let n)) = await m.reviewSides(id, file: big) else { return XCTFail("expected tooLarge") }
        XCTAssertEqual(n, 2 << 20)
        guard case .notShown(.binary) = await m.reviewSides(id, file: bin) else { return XCTFail("expected binary") }
        await m.keepFile(id, file: big); await m.keepFile(id, file: bin)
        XCTAssertEqual(Set(m.pendingFiles(id).map(\.path)), ["a.php"])
        let json = try Data(contentsOf: reviewJSON(id))
        XCTAssertLessThan(json.count, 20_000, "review.json must not hold the large file")
        let review = try JSONDecoder().decode(FileReview.self, from: json)
        XCTAssertNil(review.kept["big.txt"]?.bytes)
        XCTAssertNil(review.kept["bin.dat"]?.bytes)
        XCTAssertEqual(review.kept["big.txt"]?.skip, .tooLarge)
        // A later change of the large file is still detected.
        try Data(repeating: 0x62, count: 2 << 20).write(to: URL(fileURLWithPath: root + "/big.txt"))
        await m.refreshReview(id)
        XCTAssertTrue(m.pendingFiles(id).contains { $0.path == "big.txt" })
    }

    func testFifoDoesNotWedgeReview() async throws {
        let m = try manager(); let id = try await session(m)
        let root = try XCTUnwrap(rec(m, id)).worktreePath
        XCTAssertEqual(mkfifo(root + "/pipe", 0o644), 0)
        try "x".write(toFile: root + "/ok.txt", atomically: true, encoding: .utf8)
        XCTAssertEqual(try ReviewSnapshot.read(root: root, path: "pipe").skip, .unreadable)
        await m.refreshReview(id)
        XCTAssertTrue(m.pendingFiles(id).contains { $0.path == "ok.txt" })
        // A kept path that later becomes a fifo does not abort the scan either.
        let a = try XCTUnwrap(m.pendingFiles(id).first { $0.path == "a.php" })
        await m.keepFile(id, file: a)
        try FileManager.default.removeItem(atPath: root + "/a.php")
        XCTAssertEqual(mkfifo(root + "/a.php", 0o644), 0)
        await m.refreshReview(id)
        XCTAssertTrue(m.pendingFiles(id).contains { $0.path == "ok.txt" })
        for f in m.pendingFiles(id) { await m.keepFile(id, file: f) }
        try await waitFor("idle") { self.rec(m, id)?.status == .idle }
        XCTAssertFalse(m.transcript(id).items.contains { if case .error = $0 { return true } else { return false } })
    }

    func testReviewOnlyUpdatesKeepActivityAndFinishedSessionsDropReview() async throws {
        let m = try manager(); let id = try await session(m)
        try await waitFor("diff stat") { self.rec(m, id)?.diffStat != nil }
        let before = try XCTUnwrap(rec(m, id)).lastActivity
        let root = try XCTUnwrap(rec(m, id)).worktreePath
        try "more".write(toFile: root + "/b.txt", atomically: true, encoding: .utf8)
        await m.refreshReview(id)
        XCTAssertEqual(rec(m, id)?.lastActivity, before)
        for f in m.pendingFiles(id) { await m.keepFile(id, file: f) }
        XCTAssertEqual(rec(m, id)?.status, .idle)
        XCTAssertEqual(rec(m, id)?.lastActivity, before)
        try "again".write(toFile: root + "/b.txt", atomically: true, encoding: .utf8)
        await m.refreshReview(id)
        XCTAssertEqual(rec(m, id)?.status, .doneUnreviewed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: reviewJSON(id).path))
        _ = try await m.removeWorktree(id, branch: .force)
        XCTAssertTrue(m.pendingFiles(id).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: reviewJSON(id).path))
    }

    func testRestoredIdleSessionWithPendingReviewBecomesReady() async throws {
        let m = try manager(); let id = try await session(m)
        m.shutdown()
        var sessions = SessionStore(directory: URL(fileURLWithPath: storeDir)).load()
        sessions[0].status = .idle
        SessionStore(directory: URL(fileURLWithPath: storeDir)).save(sessions)
        let restored = try manager()
        XCTAssertEqual(rec(restored, id)?.status, .doneUnreviewed)
    }

    func testBinaryFileShowsReasonInsteadOfDiff() async throws {
        _ = NSApplication.shared
        let m = try manager(); let id = try await session(m)
        let root = try XCTUnwrap(rec(m, id)).worktreePath
        try Data([0, 1, 2, 0]).write(to: URL(fileURLWithPath: root + "/bin.dat"))
        await m.refreshReview(id)
        let view = ReviewChangesView(manager: m, sessionID: id, settings: AppSettings())
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 800), styleMask: [.borderless], backing: .buffered, defer: false)
        win.contentView = view
        let bin = try XCTUnwrap(view.files.first { $0.path == "bin.dat" })
        await view.open(bin)
        XCTAssertEqual(view.selectedFile, bin, "a binary file is still selected, so it can be kept or reverted")
        func descendants(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(descendants) }
        let diff = try XCTUnwrap(descendants(view).compactMap { $0 as? FileDiffView }.first)
        XCTAssertEqual(diff.messageForTesting, UncomparedFile.binary.message)
    }

    /// Every changed-files list shows the lines added and removed, counted against what the review compares with.
    func testPendingFilesCountTheirLines() async throws {
        let m = try manager(); let id = try await session(m)
        let root = try XCTUnwrap(rec(m, id)).worktreePath
        func stats(_ path: String) -> ChangedFileItem.Stats? { m.pendingFiles(id).first { $0.path == path }?.stats }
        try "one\ntwo\nthree\n".write(toFile: root + "/new.txt", atomically: true, encoding: .utf8)
        try Data([0, 1]).write(to: URL(fileURLWithPath: root + "/bin.dat"))
        await m.refreshReview(id)
        XCTAssertEqual(stats("new.txt"), .init(added: 3, removed: 0))
        XCTAssertNil(stats("bin.dat"))
        await m.keepFile(id, file: try XCTUnwrap(m.pendingFiles(id).first { $0.path == "new.txt" }))
        try "one\n2\nthree\nfour\n".write(toFile: root + "/new.txt", atomically: true, encoding: .utf8)
        await m.refreshReview(id)
        XCTAssertEqual(stats("new.txt"), .init(added: 2, removed: 1), "since the kept version")
        await m.refreshReview(id)
        XCTAssertEqual(stats("new.txt"), .init(added: 2, removed: 1))
    }

    /// The agents' review reads like every other: the same list and header, and F7 runs through all files.
    func testTheReviewStepsThroughItsFilesAndFeedbackNamesTheLine() async throws {
        _ = NSApplication.shared
        let m = try manager(); let id = try await session(m)
        let root = try XCTUnwrap(rec(m, id)).worktreePath
        try "one\ntwo\n".write(toFile: root + "/b.txt", atomically: true, encoding: .utf8)
        await m.refreshReview(id)
        let view = ReviewChangesView(manager: m, sessionID: id, settings: AppSettings())
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
        win.contentView = view
        func descendants(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(descendants) }
        let list = try XCTUnwrap(descendants(view).compactMap { $0 as? ChangedFileList }.first)
        let diff = try XCTUnwrap(descendants(view).compactMap { $0 as? FileDiffView }.first)
        XCTAssertEqual(list.files.map(\.path), ["a.php", "b.txt"])
        XCTAssertEqual(list.files.last?.stats, .init(added: 2, removed: 0))

        await view.open(try XCTUnwrap(view.files.first { $0.path == "a.php" }))
        await diff.settleForTesting()
        diff.nextChange()
        try await waitFor("the next file") { diff.headerPathForTesting == "b.txt" }
        await diff.settleForTesting()
        XCTAssertEqual(list.selectedIndex, 1)

        XCTAssertEqual(view.feedbackTargetForTesting, "b.txt")
        XCTAssertTrue(diff.reveal(newLine: 2))
        XCTAssertEqual(view.feedbackTargetForTesting, "b.txt:2")
        XCTAssertEqual(ReviewChangesView.feedbackPrompt("why?", files: view.files, preferred: view.feedbackTargetForTesting), "b.txt:2: why?")
    }

    func testRevertRefreshesReviewAndKeepWorksAfterEdit() async throws {
        _ = NSApplication.shared
        let m = try manager(); let id = try await session(m)
        let root = try XCTUnwrap(rec(m, id)).worktreePath
        let view = ReviewChangesView(manager: m, sessionID: id, settings: AppSettings())
        let a = try XCTUnwrap(view.files.first)
        // Edit (as the editor would) and keep once: the displayed version may be stale, but one Keep must settle it.
        try "edited".write(toFile: root + "/a.php", atomically: true, encoding: .utf8)
        await m.refreshReview(id)
        view.reload()
        await view.keep(try XCTUnwrap(view.files.first))
        XCTAssertTrue(view.files.isEmpty, "first Keep after a refreshed edit must clear the file")
        // Revert of a file refreshes the review without any turn.
        try "<?php\n".write(toFile: root + "/c.php", atomically: true, encoding: .utf8)
        await m.refreshReview(id)
        view.reload()
        let c = try XCTUnwrap(view.files.first { $0.path == "c.php" })
        await view.revert(c.change)
        XCTAssertFalse(view.files.contains { $0.path == "c.php" })
        XCTAssertFalse(m.pendingFiles(id).contains { $0.path == "c.php" })
        _ = a
    }

    func testRevertGoesBackToTheLastKeptVersionNotToTheBase() async throws {
        _ = NSApplication.shared
        let m = try manager(); let id = try await session(m)
        let root = try XCTUnwrap(rec(m, id)).worktreePath
        let view = ReviewChangesView(manager: m, sessionID: id, settings: AppSettings())
        func review(_ path: String, _ text: String?) async throws -> PendingReviewFile {
            if let text { try text.write(toFile: root + "/" + path, atomically: true, encoding: .utf8) } else { try FileManager.default.removeItem(atPath: root + "/" + path) }
            await m.refreshReview(id)
            view.reload()
            return try XCTUnwrap(view.files.first { $0.path == path })
        }
        await view.keep(try await review("a.php", "<?php // kept\n"))
        var error = await view.revert(try await review("a.php", "<?php // worse\n").change)
        XCTAssertNil(error)
        XCTAssertEqual(try String(contentsOfFile: root + "/a.php", encoding: .utf8), "<?php // kept\n")
        XCTAssertFalse(view.files.contains { $0.path == "a.php" }, "it is what the user kept, so there is nothing to review")

        // Deleted after it was kept: it comes back.
        error = await view.revert(try await review("a.php", nil).change)
        XCTAssertNil(error)
        XCTAssertEqual(try String(contentsOfFile: root + "/a.php", encoding: .utf8), "<?php // kept\n")

        // The deletion was kept: a file that comes back goes away again.
        await view.keep(try await review("a.php", nil))
        error = await view.revert(try await review("a.php", "<?php // back\n").change)
        XCTAssertNil(error)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/a.php"))
    }

    func testRevertToAKeptVersionThatWasNotStoredChangesNothing() async throws {
        _ = NSApplication.shared
        let m = try manager(); let id = try await session(m)
        let root = try XCTUnwrap(rec(m, id)).worktreePath
        let view = ReviewChangesView(manager: m, sessionID: id, settings: AppSettings())
        let file = URL(fileURLWithPath: root + "/logo.dat")
        for (i, bytes) in [Data([0, 1]), Data([0, 2])].enumerated() {
            try bytes.write(to: file)
            await m.refreshReview(id)
            view.reload()
            let logo = try XCTUnwrap(view.files.first { $0.path == "logo.dat" })
            if i == 0 { await view.keep(logo); continue }
            let error = await view.revert(logo.change)
            XCTAssertTrue(try XCTUnwrap(error).contains("kept version"), error ?? "")
            XCTAssertEqual(try Data(contentsOf: file), bytes, "the file is left as it was")
        }
    }

    func testWritingASnapshotKeepsItsModeAndNeverFollowsALink() throws {
        let root = tempRoot + "/snapshots"
        try FileManager.default.createDirectory(atPath: root + "/outside", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root + "/work", withIntermediateDirectories: true)
        let work = root + "/work"
        let script = ReviewSnapshot(mode: 0o100755, bytes: Data("#!/bin/sh\n".utf8))
        try script.write(root: work, path: "bin/run.sh")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: work + "/bin/run.sh"))
        try ReviewSnapshot(mode: 0o120000, bytes: Data("bin/run.sh".utf8)).write(root: work, path: "run")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: work + "/run"), "bin/run.sh")
        // Writing over a link replaces the link, not what it points to; a linked folder is refused.
        try ReviewSnapshot(mode: 0o100644, bytes: Data("text".utf8)).write(root: work, path: "run")
        XCTAssertEqual(try String(contentsOfFile: work + "/bin/run.sh", encoding: .utf8), "#!/bin/sh\n")
        try FileManager.default.createSymbolicLink(atPath: work + "/link", withDestinationPath: root + "/outside")
        XCTAssertThrowsError(try script.write(root: work, path: "link/run.sh"))
        XCTAssertThrowsError(try script.write(root: work, path: "../outside/run.sh"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root + "/outside"), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: work).sorted(), ["bin", "link", "run"], "no temporary file is left behind")
    }

    func testFeedbackBecomesNextPromptWithFileReference() async throws {
        _ = NSApplication.shared
        let m = try manager(); let id = try await session(m)
        let view = ReviewChangesView(manager: m, sessionID: id, settings: AppSettings())
        XCTAssertEqual(ReviewChangesView.feedbackPrompt("  ", files: view.files, preferred: nil), nil)
        XCTAssertEqual(ReviewChangesView.feedbackPrompt("a.php:3 bad", files: view.files, preferred: nil), "a.php:3 bad")
        let before = m.transcript(id).items.count
        await view.sendFeedback("validate input")
        try await waitFor("feedback sent") {
            m.transcript(id).items.contains { if case .user(_, let t, _) = $0 { return t == "a.php: validate input" } else { return false } }
        }
        XCTAssertGreaterThan(m.transcript(id).items.count, before)
    }

    // MARK: Current-worktree (non-isolated) sessions

    func testInPlaceSessionRunsInProjectAndDeleteKeepsWorkspace() async throws {
        let m = try manager()
        let branchesBefore = try await git(["branch", "--list"])
        let id = try await m.start(title: "inplace", prompt: "go", attachments: [], profileID: "fake", isolate: false)
        try await waitFor("done") { self.rec(m, id)?.status == .doneUnreviewed }
        let r = try XCTUnwrap(rec(m, id))
        XCTAssertEqual(r.worktreePath, repo)
        XCTAssertEqual(r.branch, "main")
        XCTAssertTrue(m.isInPlace(r))
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo + "/a.php"), "the agent worked in the project root")
        let branchesAfter = try await git(["branch", "--list"])
        XCTAssertEqual(branchesAfter, branchesBefore, "no session branch is created")
        let worktrees = try await git(["worktree", "list"])
        XCTAssertEqual(worktrees.split(separator: "\n").count, 1, "no worktree is created")
        // Follow-ups keep working.
        await m.send(id, prompt: "again", attachments: [])
        try await waitFor("second turn") { self.rec(m, id)?.status == .doneUnreviewed && m.transcript(id).items.filter { if case .user = $0 { return true } else { return false } }.count == 2 }
        // Discard / delete only drops the record.
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        let result = try await f.runReporting(id, .discard, removeWorktree: true)
        XCTAssertEqual(result.warnings.count, 1)
        XCTAssertTrue(result.warnings[0].contains("only the session record was removed"))
        XCTAssertNil(rec(m, id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo + "/README.md"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo + "/a.php"))
        let after = try await git(["branch", "--list"])
        XCTAssertTrue(after.contains("main"))
    }

    func testInPlaceSessionCannotMergeLocallyAndRemoveWorktreeIsIgnored() async throws {
        let m = try manager()
        let id = try await m.start(title: "inplace", prompt: "go", attachments: [], profileID: "fake", isolate: false)
        try await waitFor("done") { self.rec(m, id)?.status == .doneUnreviewed }
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        do { _ = try await f.run(id, .mergeLocally(strategy: .merge), removeWorktree: true); XCTFail("merge must be refused") } catch {}
        _ = try await m.removeWorktree(id, branch: .force)
        XCTAssertEqual(rec(m, id)?.worktreeRemoved, false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo + "/README.md"))
        let sheet = FinishSessionSheet(manager: m, sessionID: id, mainWorktree: repo, backend: MockBackend(), defaultAction: "merge")
        XCTAssertFalse(sheet.mergeOptionEnabled)
        XCTAssertFalse(sheet.removeOptionEnabled)
        XCTAssertNil(sheet.selectedOption, "nothing is preselected for an in-place session")
        XCTAssertFalse(sheet.requestOptionEnabled)
        XCTAssertFalse(sheet.finishEnabled)
        XCTAssertFalse(sheet.discardTitle.contains("delete worktree"))
        
    }

    func testInPlaceFinishNeverCommitsOrPushesProjectWork() async throws {
        let m = try manager()
        let id = try await m.start(title: "inplace", prompt: "go", attachments: [], profileID: "fake", isolate: false)
        try await waitFor("done") { self.rec(m, id)?.status == .doneUnreviewed }
        try "unrelated wip".write(toFile: repo + "/wip.txt", atomically: true, encoding: .utf8)
        let headBefore = try await git(["rev-parse", "HEAD"])
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        do { try await f.commitPending(id, message: "x"); XCTFail("must refuse to commit in the project") } catch {}
        do { _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: false); XCTFail("must refuse") } catch {
            XCTAssertTrue(error.localizedDescription.contains("itself"))
        }
        let headAfter = try await git(["rev-parse", "HEAD"])
        XCTAssertEqual(headBefore, headAfter)
        let status = try await git(["status", "--porcelain"])
        XCTAssertTrue(status.contains("wip.txt") && status.contains("a.php"), "nothing was staged or committed")
        XCTAssertFalse(status.contains("A "))
        XCTAssertEqual(rec(m, id)?.finish, FinishState.none)
    }

    func testBaseEqualsBranchPushThrowsBeforeAnyGitWrite() async throws {
        let m = try manager(); let id = try await session(m)
        m.setBaseBranchForTesting(id, try XCTUnwrap(rec(m, id)).branch)
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        let before = try await git(["status", "--porcelain"], cwd: wt)
        do { _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: false); XCTFail("must throw") } catch {}
        let after = try await git(["status", "--porcelain"], cwd: wt)
        XCTAssertEqual(before, after)
    }

    func testOldFormatReviewJSONStillDecodes() throws {
        let old = #"{"kept":{"a.php":{"mode":33188,"bytes":"aGVsbG8="},"gone":{"mode":0,"bytes":""}},"pending":{}}"#
        let review = try JSONDecoder().decode(FileReview.self, from: Data(old.utf8))
        XCTAssertEqual(review.kept["a.php"]?.bytes, Data("hello".utf8))
        let dir = tempRoot + "/oldfmt"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try "hello".write(toFile: dir + "/a.php", atomically: true, encoding: .utf8)
        let now = try ReviewSnapshot.read(root: dir, path: "a.php")
        XCTAssertEqual(review.kept["a.php"], now, "an unchanged kept file stays kept after the upgrade")
        XCTAssertEqual(review.kept["gone"], ReviewSnapshot.missing)
    }

    func testRevertAndDeleteCopyMentionInPlaceRisk() {
        XCTAssertTrue(ReviewChangesView.revertMessage(baseBranch: "main", inPlace: true).contains("your own edits"))
        XCTAssertFalse(ReviewChangesView.revertMessage(baseBranch: "main", inPlace: false).contains("your own edits"))
        let kept = ReviewChangesView.revertMessage(baseBranch: "main", inPlace: false, toKept: true)
        XCTAssertTrue(kept.contains("the version you last kept"), kept)
        XCTAssertFalse(kept.contains("main"), kept)
        XCTAssertTrue(AgentsPanel.deleteMessage(branch: "main", inPlace: true).contains("kept"))
        XCTAssertFalse(AgentsPanel.deleteMessage(branch: "main", inPlace: true).contains("worktree"))
        XCTAssertTrue(AgentsPanel.deleteMessage(branch: "agent/x", inPlace: false).contains("worktree and branch agent/x"))
    }

    func testKeepAllUsesOneUpdateAndCaptions() async throws {
        let m = try manager(); let id = try await session(m)
        let root = try XCTUnwrap(rec(m, id)).worktreePath
        try "1".write(toFile: root + "/b.txt", atomically: true, encoding: .utf8)
        try "2".write(toFile: root + "/c.txt", atomically: true, encoding: .utf8)
        await m.refreshReview(id)
        XCTAssertEqual(m.pendingFiles(id).count, 3)
        await m.keepAll(id)
        XCTAssertTrue(m.pendingFiles(id).isEmpty)
        XCTAssertEqual(rec(m, id)?.status, .idle)
    }
}
