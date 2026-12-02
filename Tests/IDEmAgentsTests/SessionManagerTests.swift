import XCTest
import IDEmCore
import IDEmGit
import IDEmGitUI
@testable import IDEmAgents

@MainActor
final class SessionManagerTests: XCTestCase {
    private var tempRoot = ""
    private var repo = ""
    private var storeDir = ""
    private var managers: [SessionManager] = []

    override func setUp() async throws {
        tempRoot = canonicalPath(NSTemporaryDirectory() + "sm-\(UUID().uuidString)")
        repo = tempRoot + "/proj"
        storeDir = tempRoot + "/store"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: storeDir, withIntermediateDirectories: true)
        for args in [["init", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@example.com"],
                     ["config", "commit.gpgsign", "false"]] {
            _ = try await Shell.output("git", args, cwd: repo)
        }
        try "hello".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        _ = try await Shell.output("git", ["add", "-A"], cwd: repo)
        _ = try await Shell.output("git", ["commit", "-m", "init"], cwd: repo)
    }

    override func tearDown() async throws {
        for m in managers { m.shutdown() }
        managers = []
        try? await Task.sleep(nanoseconds: 300_000_000)
        try? FileManager.default.removeItem(atPath: tempRoot)
    }

    private func profile(_ scenario: String) throws -> AgentProfile {
        let path = try XCTUnwrap(Bundle.module.path(forResource: "fake_acp_agent", ofType: "py", inDirectory: "Fixtures"))
        return AgentProfile(id: "fake", name: "Fake", icon: "x", command: "/usr/bin/env", args: ["python3", path, scenario])
    }

    private func manager(_ scenario: String, limit: Int = 6, project: ProjectSettings = ProjectSettings()) throws -> SessionManager {
        var s = AppSettings()
        s.maxConcurrentAgents = limit
        let m = SessionManager(projectRoot: repo, store: SessionStore(directory: URL(fileURLWithPath: storeDir)),
                               settings: s, projectSettings: project, profiles: [try profile(scenario)])
        managers.append(m)
        return m
    }

    private func status(_ m: SessionManager, _ id: UUID) -> SessionStatus? { m.sessions.first { $0.id == id }?.status }

    private func waitFor(_ what: String, timeout: Double = 15, _ cond: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { XCTFail("timeout waiting for \(what)"); throw CancellationError() }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    private func texts(_ t: Transcript) -> (user: Int, agent: Int, tool: Int, errors: [String], agentText: String) {
        var u = 0, a = 0, tl = 0, errs: [String] = [], at = ""
        for i in t.items {
            switch i {
            case .user: u += 1
            case .agent(_, let s): a += 1; at += s
            case .tool: tl += 1
            case .error(_, let s): errs.append(s)
            default: break
            }
        }
        return (u, a, tl, errs, at)
    }

    func testStartCreatesWorktreeAndRunsTurn() async throws {
        let m = try manager("basic")
        let id = try await m.start(title: nil, prompt: "Add a file\nsecond line", attachments: [], profileID: "fake", isolate: true)
        let rec = try XCTUnwrap(m.sessions.first { $0.id == id })
        XCTAssertEqual(rec.title, "Add a file")
        XCTAssertEqual(rec.branch, "agent/add-a-file")
        XCTAssertEqual(rec.baseBranch, "main")
        XCTAssertTrue(FileManager.default.fileExists(atPath: rec.worktreePath + "/.git"))
        XCTAssertNotEqual(rec.worktreePath, canonicalPath(repo))
        let b = try await Shell.output("git", ["symbolic-ref", "--short", "HEAD"], cwd: rec.worktreePath)
        XCTAssertEqual(b.trimmingCharacters(in: .whitespacesAndNewlines), "agent/add-a-file")
        try await waitFor("doneUnreviewed") { status(m, id) == .doneUnreviewed }
        XCTAssertTrue(FileManager.default.fileExists(atPath: rec.worktreePath + "/a.php"))
        let t = texts(m.transcript(id))
        XCTAssertEqual(t.user, 1)
        XCTAssertEqual(t.agentText, "Hello from fake agent")
        XCTAssertEqual(t.tool, 1)
        XCTAssertEqual(m.counts.working, 0)
        // persisted transcript rebuilds the same items
        let m2 = try manager("basic")
        let t2 = texts(m2.transcript(id))
        XCTAssertEqual(t2.user, 1); XCTAssertEqual(t2.agentText, "Hello from fake agent"); XCTAssertEqual(t2.tool, 1)
        XCTAssertEqual(m2.sessions.first?.agentSessionID, "s1")
    }

    func testPermissionFlowStatus() async throws {
        let m = try manager("permission")
        let id = try await m.start(title: "perm", prompt: "go", attachments: [], profileID: "fake", isolate: true)
        try await waitFor("needsApproval") { status(m, id) == .needsApproval }
        XCTAssertEqual(m.counts.needsUser, 1)
        var pid: UUID?
        for i in m.transcript(id).items { if case .permission(let p, let r, nil) = i { pid = p; XCTAssertEqual(r.options.count, 2) } }
        m.answer(id, permission: try XCTUnwrap(pid), optionId: "allow")
        try await waitFor("doneUnreviewed") { status(m, id) == .doneUnreviewed }
        let rec = try XCTUnwrap(m.sessions.first { $0.id == id })
        XCTAssertTrue(FileManager.default.fileExists(atPath: rec.worktreePath + "/approved.txt"))
        let answered = m.transcript(id).items.contains { if case .permission(_, _, "allow") = $0 { return true }; return false }
        XCTAssertTrue(answered)
    }

    func testStopWhilePendingPermission() async throws {
        let m = try manager("permission")
        let id = try await m.start(title: "perm", prompt: "go", attachments: [], profileID: "fake", isolate: true)
        try await waitFor("needsApproval") { status(m, id) == .needsApproval }
        m.stop(id)
        XCTAssertNotEqual(status(m, id), .needsApproval)
        try await waitFor("not active") { !(status(m, id)?.isActive ?? true) }
        XCTAssertNotEqual(status(m, id), .failed)
        let items = m.transcript(id).items
        XCTAssertTrue(items.contains { if case .permission(_, _, "cancelled") = $0 { return true }; return false })
        // the agent received the cancelled outcome and said so
        try await waitFor("agent saw cancelled") { texts(m.transcript(id)).agentText.contains("cancelled") }
    }

    func testCrashMarksFailed() async throws {
        let m = try manager("crash")
        let id = try await m.start(title: "crash", prompt: "go", attachments: [], profileID: "fake", isolate: true)
        try await waitFor("failed") { status(m, id) == .failed }
        try await waitFor("boom error") { texts(m.transcript(id)).errors.contains { $0.contains("boom") } }
    }

    func testConcurrencyLimit() async throws {
        let m = try manager("permission", limit: 1)
        let a = try await m.start(title: "first", prompt: "go", attachments: [], profileID: "fake", isolate: true)
        let b = try await m.start(title: "second", prompt: "go", attachments: [], profileID: "fake", isolate: true)
        try await waitFor("first needsApproval") { status(m, a) == .needsApproval }
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(status(m, b), .starting)
        m.stop(a)
        try await waitFor("second runs") { status(m, b) == .needsApproval }
        XCTAssertFalse(status(m, a)?.isActive ?? true)
    }

    func testShutdownPersistsInterrupted() async throws {
        let m = try manager("permission")
        let id = try await m.start(title: "perm", prompt: "go", attachments: [], profileID: "fake", isolate: true)
        try await waitFor("needsApproval") { status(m, id) == .needsApproval }
        m.shutdown()
        let m2 = try manager("permission")
        let rec = try XCTUnwrap(m2.sessions.first { $0.id == id })
        XCTAssertEqual(rec.status, .idle)
        XCTAssertTrue(rec.interrupted)
    }

    func testDeleteRemovesWorktreeAndBranch() async throws {
        let m = try manager("basic")
        let id = try await m.start(title: "del me", prompt: "go", attachments: [], profileID: "fake", isolate: true)
        try await waitFor("done") { status(m, id) == .doneUnreviewed }
        let rec = try XCTUnwrap(m.sessions.first { $0.id == id })
        try await m.delete(id, removeWorktree: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rec.worktreePath))
        let branches = try await Shell.output("git", ["branch", "--list", "agent/*"], cwd: repo)
        XCTAssertTrue(branches.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertTrue(m.sessions.isEmpty)
        XCTAssertTrue(SessionStore(directory: URL(fileURLWithPath: storeDir)).load().isEmpty)
    }

    func testRenameAndMarkDone() async throws {
        let m = try manager("basic")
        let id = try await m.start(title: "orig", prompt: "go", attachments: [], profileID: "fake", isolate: true)
        try await waitFor("done") { status(m, id) == .doneUnreviewed }
        m.rename(id, to: "Renamed")
        m.markDone(id)
        XCTAssertEqual(m.sessions.first?.title, "Renamed")
        XCTAssertEqual(status(m, id), .done)
        let m2 = try manager("basic")
        XCTAssertEqual(m2.sessions.first?.title, "Renamed")
        XCTAssertEqual(m2.sessions.first?.status, .done)
    }

    func testResumeViaLoadDoesNotDuplicateTranscript() async throws {
        let m = try manager("load")
        let id = try await m.start(title: "load", prompt: "go", attachments: [], profileID: "fake", isolate: true)
        try await waitFor("done") { status(m, id) == .doneUnreviewed }
        m.stop(id)
        let before = m.transcript(id).items.count
        let m2 = try manager("load")
        XCTAssertEqual(m2.transcript(id).items.count, before)
        try await m2.resume(id)
        XCTAssertEqual(m2.transcript(id).items.count, before)
        XCTAssertFalse(texts(m2.transcript(id)).agentText.contains("replayed"))
        let persisted = SessionStore(directory: URL(fileURLWithPath: storeDir)).transcript(session: id)
        XCTAssertFalse(persisted.contains { String(decoding: $0, as: UTF8.self).contains("replayed") })
        await m2.send(id, prompt: "again", attachments: [])
        try await waitFor("second turn") { texts(m2.transcript(id)).user == 2 && !(self.status(m2, id)?.isActive ?? true) }
        XCTAssertFalse(texts(m2.transcript(id)).agentText.contains("replayed"))
    }

    func testNonIsolatedUsesProjectRoot() async throws {
        let m = try manager("basic")
        let id = try await m.start(title: nil, prompt: "x", attachments: [], profileID: "fake", isolate: false)
        let rec = try XCTUnwrap(m.sessions.first { $0.id == id })
        XCTAssertEqual(rec.worktreePath, canonicalPath(repo))
        XCTAssertEqual(rec.branch, "main")
        try await waitFor("done") { status(m, id) == .doneUnreviewed }
    }
}
