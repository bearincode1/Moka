import AppKit
import XCTest
import MokaCore
import MokaGit
import MokaGitUI
@testable import MokaAgents

/// Regression tests for the final whole-branch review.
@MainActor
final class FinalReviewTests: XCTestCase {
    private var tempRoot = ""
    private var repo = ""
    private var storeDir = ""
    private var managers: [SessionManager] = []

    override func setUp() async throws {
        tempRoot = canonicalPath(NSTemporaryDirectory() + "fr-\(UUID().uuidString)")
        repo = tempRoot + "/proj"
        storeDir = tempRoot + "/store"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: storeDir, withIntermediateDirectories: true)
        for args in [["init", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@example.com"],
                     ["config", "commit.gpgsign", "false"]] {
            _ = try await Shell.output("git", args, cwd: repo)
        }
        try "hello\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        try "old\n".write(toFile: repo + "/old.txt", atomically: true, encoding: .utf8)
        _ = try await Shell.output("git", ["add", "-A"], cwd: repo)
        _ = try await Shell.output("git", ["commit", "-m", "init"], cwd: repo)
    }

    override func tearDown() async throws {
        for m in managers { m.shutdown() }
        managers = []
        try? await Task.sleep(nanoseconds: 300_000_000)
        try? FileManager.default.removeItem(atPath: tempRoot)
    }

    private func manager(_ scenario: String = "basic", limit: Int = 6, dir: String? = nil) throws -> SessionManager {
        let path = try XCTUnwrap(Bundle.module.path(forResource: "fake_acp_agent", ofType: "py", inDirectory: "Fixtures"))
        let p = AgentProfile(id: "fake", name: "Fake", icon: "x", command: "/usr/bin/env", args: ["python3", path, scenario])
        var s = AppSettings(); s.maxConcurrentAgents = limit
        let m = SessionManager(projectRoot: repo, store: SessionStore(directory: URL(fileURLWithPath: dir ?? storeDir)),
                               settings: s, projectSettings: ProjectSettings(), profiles: [p])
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

    private func rec(_ m: SessionManager, _ id: UUID) -> AgentSessionRecord? { m.sessions.first { $0.id == id } }
    private func git(_ args: [String], cwd: String? = nil) async throws -> String { try await Shell.output("git", args, cwd: cwd ?? repo) }

    private func finishedSession(_ m: SessionManager) async throws -> UUID {
        let id = try await m.start(title: "Add a file", prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("done") { self.rec(m, id)?.status == .doneUnreviewed }
        return id
    }

    // MARK: B3 credentials

    func testFinishNeverCommitsCopiedEnvFile() async throws {
        try "SECRET=1\n".write(toFile: repo + "/.env", atomically: true, encoding: .utf8)   // untracked, not ignored
        let m = try manager(); let id = try await finishedSession(m)
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        XCTAssertTrue(FileManager.default.fileExists(atPath: wt + "/.env"), "setup: .env was copied")
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        let listed = try await f.pendingPaths(try XCTUnwrap(rec(m, id)))
        XCTAssertEqual(listed, ["a.php"])
        try await f.commitPending(id, message: "agent work")
        let files = try await git(["show", "--name-only", "--format=", "HEAD"], cwd: wt).split(separator: "\n").map(String.init)
        XCTAssertEqual(files, ["a.php"])
        XCTAssertEqual(try String(contentsOfFile: wt + "/.env", encoding: .utf8), "SECRET=1\n", ".env untouched on disk")
        // Pushing/merging are not blocked by the leftover untracked credential file.
        _ = try await f.run(id, .mergeLocally(strategy: .merge), removeWorktree: false)
        let tracked = try await git(["ls-files"])
        XCTAssertFalse(tracked.contains(".env"))
    }

    func testFinishSheetListsFilesToCommit() async throws {
        _ = NSApplication.shared
        try "SECRET=1\n".write(toFile: repo + "/.env", atomically: true, encoding: .utf8)
        let m = try manager(); let id = try await finishedSession(m)
        let sheet = FinishSessionSheet(manager: m, sessionID: id, mainWorktree: repo, backend: MockBackend())
        try await waitFor("file list") { !sheet.filesToCommit.isEmpty }
        XCTAssertEqual(sheet.filesToCommit, ["a.php"])
        XCTAssertTrue(sheet.filesListText.contains("a.php"), sheet.filesListText)
        XCTAssertFalse(sheet.filesListText.contains("  .env"), sheet.filesListText)
        XCTAssertEqual(sheet.finishKeyEquivalent, "", "Return must not push and open a pull request")
    }


    /// Renders a sheet's content in light and dark into MOKA_SNAPSHOT_DIR (no-op otherwise).
    func snapshotSheet(_ v: NSView, _ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["MOKA_SNAPSHOT_DIR"] else { return }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        for dark in [false, true] {
            let ap = NSAppearance(named: dark ? .darkAqua : .aqua)
            v.window?.appearance = ap; v.appearance = ap
            v.layoutSubtreeIfNeeded(); v.displayIfNeeded()
            guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir + "/\(name)\(dark ? "-dark" : "").png"))
        }
        v.window?.appearance = nil; v.appearance = nil
    }

    func testFinishSheetSnapshot() async throws {
        _ = NSApplication.shared
        let m = try manager(); let id = try await finishedSession(m)
        let sheet = FinishSessionSheet(manager: m, sessionID: id, mainWorktree: repo, backend: MockBackend())
        try await waitFor("file list") { !sheet.filesToCommit.isEmpty }
        snapshotSheet(sheet.snapshotView, "sheet-finish")
    }

    func testReviewScanExcludesCopiedCredentialFiles() async throws {
        try "SECRET=hunter2\n".write(toFile: repo + "/.env", atomically: true, encoding: .utf8)
        let m = try manager(); let id = try await finishedSession(m)
        XCTAssertEqual(m.pendingFiles(id).map(\.path), ["a.php"])
        await m.keepAll(id)
        let data = try Data(contentsOf: URL(fileURLWithPath: storeDir + "/\(id.uuidString)/review.json"))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("hunter2"))
        let attrs = try FileManager.default.attributesOfItem(atPath: storeDir + "/\(id.uuidString)/review.json")
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    // MARK: B1 permission context

    func testPermissionTitleAppearsInRowAndNotification() {
        var r = AgentSessionRecord(title: "Fix", profileID: "p", worktreePath: "/w", branch: "agent/x", baseBranch: "main", status: .needsApproval)
        r.lastActivity = Date()
        let cmd = "rm -rf ~/projects/important"
        XCTAssertTrue(SessionFormat.rowSubtitle(r, agent: "Claude", permissionTitle: cmd).contains(cmd))
        XCTAssertFalse(SessionFormat.rowSubtitle(r, agent: "Claude", permissionTitle: nil).contains("rm -rf"))
        let long = String(repeating: "x", count: 500)
        XCTAssertLessThanOrEqual(SessionFormat.permissionTitle(long)?.count ?? 999, 100)
        XCTAssertEqual(SessionFormat.permissionTitle("a\n  b"), "a b")
        XCTAssertNil(SessionFormat.permissionTitle("  \n "), "no title: no shortcut buttons")
    }

    // MARK: B2 in-place target

    func testInPlaceUsesTheViewedWorktree() async throws {
        let wtPath = tempRoot + "/proj.worktrees/feature"
        _ = try await git(["worktree", "add", "-b", "feature", wtPath])
        let w = canonicalPath(wtPath)
        let m = try manager()
        let id = try await m.start(title: "inplace", prompt: "go", attachments: [], profileID: "fake", isolate: false, inPlaceRoot: wtPath)
        try await waitFor("done") { self.rec(m, id)?.status == .doneUnreviewed }
        let r = try XCTUnwrap(rec(m, id))
        XCTAssertEqual(r.worktreePath, w)
        XCTAssertEqual(r.branch, "feature"); XCTAssertEqual(r.baseBranch, "feature")
        XCTAssertTrue(m.isInPlace(r))
        XCTAssertTrue(FileManager.default.fileExists(atPath: w + "/a.php"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo + "/a.php"), "the main checkout is untouched")
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        do { try await f.commitPending(id, message: "x"); XCTFail("must not commit in place") } catch {}
        let res = try await f.runReporting(id, .discard, removeWorktree: true)
        XCTAssertTrue(res.warnings.first?.contains("only the session record was removed") ?? false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: w + "/a.php"), "the worktree is kept")
        let branches = try await git(["branch", "--list", "feature"])
        XCTAssertTrue(branches.contains("feature"))
    }

    // MARK: 1 JSON-RPC

    func testNoSignalAfterGroupObservedEmpty() async throws {
        let c = try JSONRPCConnection(executable: "/usr/bin/true", args: [], cwd: NSTemporaryDirectory(), env: [:])
        let end = Date().addingTimeInterval(10)
        while c.probeGroup(), Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertFalse(c.probeGroup(), "group must be observed empty")
        c.terminate()   // pgid may belong to someone else now: must send nothing
        XCTAssertFalse(c.signalGroup(SIGKILL))
        XCTAssertEqual(c.groupSignalCount, 0)
    }

    // MARK: 2 resume through the queue

    func testResumeGoesThroughTheQueue() async throws {
        let m = try manager("load")
        var ids: [UUID] = []
        for i in 0..<2 {
            let id = try await m.start(title: "s\(i)", prompt: "go", attachments: [], profileID: "fake")
            ids.append(id)
        }
        try await waitFor("both done") { ids.allSatisfy { self.rec(m, $0)?.status == .doneUnreviewed } }
        for id in ids { m.stop(id) }
        try await waitFor("stopped") { ids.allSatisfy { !(self.rec(m, $0)?.status.isActive ?? true) } }
        let m2 = try manager("load", limit: 1)
        let tasks = ids.map { id in Task { try await m2.resume(id) } }
        var maxConnecting = 0
        var finished = 0
        let end = Date().addingTimeInterval(20)
        while finished < tasks.count, Date() < end {
            maxConnecting = max(maxConnecting, ids.filter { m2.isConnecting($0) }.count)
            finished = 0
            for (i, id) in ids.enumerated() where m2.isLive(id) { _ = i; finished += 1 }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        for t in tasks { try await t.value }
        XCTAssertLessThanOrEqual(maxConnecting, 1, "limit 1: agents connect one at a time")
        XCTAssertTrue(ids.allSatisfy { m2.isLive($0) })
    }

    // MARK: 3 revert

    func testRevertRenamedRestoresOldAndRemovesNew() async throws {
        _ = NSApplication.shared
        let m = try manager(); let id = try await finishedSession(m)
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        _ = try await git(["mv", "old.txt", "new.txt"], cwd: wt)
        await m.refreshReview(id)
        let view = ReviewChangesView(manager: m, sessionID: id, settings: AppSettings())
        let c = try XCTUnwrap(view.files.first { $0.change.kind == .renamed })
        let err = await view.revert(c.change)
        XCTAssertNil(err)
        XCTAssertTrue(FileManager.default.fileExists(atPath: wt + "/old.txt"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: wt + "/new.txt"))
    }

    /// The review of an agent's work, drawn in both appearances when snapshots are asked for.
    func testReviewShowsTheFilesBesideTheDiffInBothAppearances() async throws {
        _ = NSApplication.shared
        let m = try manager(); let id = try await finishedSession(m)
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        _ = try await git(["mv", "old.txt", "new.txt"], cwd: wt)
        try (1...30).map { "note \($0)" }.joined(separator: "\n").write(toFile: wt + "/notes.md", atomically: true, encoding: .utf8)
        await m.refreshReview(id)
        for dark in [false, true] {
            let view = ReviewChangesView(manager: m, sessionID: id, settings: AppSettings())
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = view
            for _ in 0..<30 { view.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 20_000_000) }
            XCTAssertGreaterThanOrEqual(view.files.count, 2)
            ViewSnapshot.write(view, size: NSSize(width: 1000, height: 560), dark: dark, name: "agent-review-\(dark ? "dark" : "light")")
        }
    }

    func testRevertFailureIsReported() async throws {
        _ = NSApplication.shared
        let m = try manager(); let id = try await finishedSession(m)
        let view = ReviewChangesView(manager: m, sessionID: id, settings: AppSettings())
        let err = await view.revert(SessionChange(path: "does/not/exist.txt", oldPath: nil, kind: .modified))
        XCTAssertNotNil(err)
    }

    // MARK: 4 squash conflict message

    func testSquashConflictMessageSaysResetHardIsSafe() async throws {
        let m = try manager(); let id = try await finishedSession(m)
        let f = Finisher(manager: m, mainWorktree: repo, backend: MockBackend())
        try await f.commitPending(id, message: "agent a.php")
        try "<?php // main\n".write(toFile: repo + "/a.php", atomically: true, encoding: .utf8)
        _ = try await git(["add", "-A"]); _ = try await git(["commit", "-m", "main a.php"])
        do { _ = try await f.run(id, .mergeLocally(strategy: .squash), removeWorktree: false); XCTFail("expected a conflict") }
        catch { XCTAssertTrue(error.localizedDescription.contains("git reset --hard"), error.localizedDescription) }
    }

    // MARK: 6 aggregate review budget

    func testKeptBytesHaveAnAggregateBudget() {
        var review = FileReview()
        let chunk = Data(repeating: 0x61, count: 600_000)
        var snaps: [String: ReviewSnapshot] = [:]
        for i in 0..<20 {
            let s = ReviewSnapshot(mode: 0o100644, size: chunk.count, digest: "d\(i)", bytes: chunk)
            snaps["f\(i)"] = s
            review.keep("f\(i)", s)
        }
        XCTAssertLessThanOrEqual(review.storedBytes, ReviewSnapshot.maxStoredBytes)
        XCTAssertNil(review.kept["f19"]?.bytes, "past the budget only the digest is stored")
        XCTAssertEqual(review.kept["f19"], snaps["f19"], "identity (digest) is preserved so the file is not re-listed")
    }
}
