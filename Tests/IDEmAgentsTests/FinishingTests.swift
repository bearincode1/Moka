import AppKit
import XCTest
import IDEmCore
import IDEmGit
import IDEmGitUI
import IDEmReview
@testable import IDEmAgents

final class MockBackend: ReviewBackend, @unchecked Sendable {
    struct Call: Equatable { var title: String; var body: String; var source: String; var target: String }
    private let lock = NSLock()
    private var _calls: [Call] = []
    var calls: [Call] { lock.lock(); defer { lock.unlock() }; return _calls }
    var provider: ReviewProvider { .github }
    func list(state: ReviewListFilter) async throws -> [PullRequestSummary] { [] }
    func details(number: Int) async throws -> PullRequestDetails { throw ReviewError.failed("unused") }
    func diff(number: Int) async throws -> String { "" }
    func comment(number: Int, body: String) async throws {}
    func lineComment(number: Int, path: String, line: Int, body: String) async throws {}
    func approve(number: Int) async throws {}
    func merge(number: Int, method: MergeMethod) async throws {}
    func checkout(number: Int) async throws {}
    func createRequest(title: String, body: String, source: String, target: String) async throws -> String {
        lock.withLock { _calls.append(Call(title: title, body: body, source: source, target: target)) }
        return "https://example.com/pr/1"
    }
}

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

    func testChangedFilesIncludeUntracked() async throws {
        let m = try manager(); let id = try await session(m)
        let files = await SessionChanges.files(for: try XCTUnwrap(rec(m, id)))
        XCTAssertEqual(files.map(\.path), ["a.php"])
        XCTAssertEqual(files.first?.kind, .added)
    }

    func testShortReviewStartsAtTop() async throws {
        _ = NSApplication.shared
        let m = try manager(); let id = try await session(m)
        let root = try XCTUnwrap(rec(m, id)).worktreePath
        try "<?php\necho \"Welcome!\";\n".write(toFile: root + "/a.php", atomically: true, encoding: .utf8)
        await m.refreshReview(id)
        let view = ReviewChangesView(manager: m, sessionID: id, settings: AppSettings())
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 800), styleMask: [.borderless], backing: .buffered, defer: false)
        win.contentView = view
        win.appearance = NSAppearance(named: .darkAqua)
        await view.open(try XCTUnwrap(view.files.first))
        func descendants(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(descendants) }
        for _ in 0..<40 {
            if descendants(view).contains(where: { $0 is NSTextView }) { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        view.layoutSubtreeIfNeeded()
        let heading = try XCTUnwrap(descendants(view).compactMap { $0 as? NSTextField }.first { $0.stringValue == "Last turn" })
        XCTAssertLessThan(view.bounds.maxY - heading.convert(heading.bounds, to: view).maxY, 100)
        let texts = descendants(view).compactMap { $0 as? NSTextView }
        XCTAssertEqual(texts.count, 1, "A short addition needs one unified diff, not two editors")
        XCTAssertTrue(texts.first?.string.contains("Welcome!") == true)
        if let path = ProcessInfo.processInfo.environment["IDEM_REVIEW_SNAPSHOT"], let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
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
        var focusChanges: [Bool] = []
        view.onFocusChange = { focusChanges.append($0) }
        await view.focus(file)
        view.leaveFocus()
        XCTAssertEqual(focusChanges, [true, false])
        XCTAssertTrue(NSApp.windows.allSatisfy { existingWindows.contains(ObjectIdentifier($0)) })
        var edited: String?
        view.onEdit = { edited = $0 }
        view.edit(file)
        XCTAssertEqual(edited, try XCTUnwrap(rec(m, id)).worktreePath + "/a.php")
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

    func testPushWithRemoveWorktreeKeepsBranchAndRecord() async throws {
        let bare = tempRoot + "/origin.git"
        _ = try await Shell.output("git", ["init", "--bare", "-b", "main", bare], cwd: tempRoot)
        _ = try await git(["remote", "add", "origin", bare])
        let m = try manager(); let id = try await session(m)
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        try await f.commitPending(id, message: "x")
        _ = try await f.run(id, .pushAndOpenRequest(title: "t", body: "b"), removeWorktree: true)
        let branches = try await git(["branch", "--list", "agent/add-a-file"])
        XCTAssertTrue(branches.contains("agent/add-a-file"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: wt))
        XCTAssertEqual(rec(m, id)?.finish, .mrOpened("https://example.com/pr/1"))
        XCTAssertEqual(rec(m, id)?.worktreeRemoved, true)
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
}
