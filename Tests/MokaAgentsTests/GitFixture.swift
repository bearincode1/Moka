import AppKit
import XCTest
import MokaCore
import MokaGit
@testable import MokaAgents

/// A temp git repo (main, one commit) with a session store, and helpers to start fake-agent sessions in it.
@MainActor
class SessionGitTestCase: XCTestCase {
    var tempRoot = ""
    var repo = ""
    var storeDir = ""
    var managers: [SessionManager] = []

    override func setUp() async throws {
        tempRoot = canonicalPath(NSTemporaryDirectory() + "prl-\(UUID().uuidString)")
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

    func manager() throws -> SessionManager {
        let path = try XCTUnwrap(Bundle.module.path(forResource: "fake_acp_agent", ofType: "py", inDirectory: "Fixtures"))
        let p = AgentProfile(id: "fake", name: "Fake", icon: "x", command: "/usr/bin/env", args: ["python3", path, "basic"])
        let m = SessionManager(projectRoot: repo, store: SessionStore(directory: URL(fileURLWithPath: storeDir)),
                               settings: AppSettings(), projectSettings: ProjectSettings(), profiles: [p])
        managers.append(m)
        return m
    }

    func waitFor(_ what: String, timeout: Double = 15, _ cond: @escaping () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { XCTFail("timeout waiting for \(what)"); throw CancellationError() }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    /// A finished session whose agent created a.php (uncommitted) in its worktree.
    func session(_ m: SessionManager, title: String = "Add a file") async throws -> UUID {
        let id = try await m.start(title: title, prompt: "go", attachments: [], profileID: "fake")
        try await waitFor("done") { m.sessions.first { $0.id == id }?.status == .doneUnreviewed }
        return id
    }

    @discardableResult
    func git(_ args: [String], cwd: String? = nil) async throws -> String {
        try await Shell.output("git", args, cwd: cwd ?? repo)
    }

    func rec(_ m: SessionManager, _ id: UUID) -> AgentSessionRecord? { m.sessions.first { $0.id == id } }

    /// A bare `origin` with main pushed.
    func addOrigin() async throws -> String {
        let bare = tempRoot + "/origin.git"
        _ = try await Shell.output("git", ["init", "--bare", "-b", "main", bare], cwd: tempRoot)
        try await git(["remote", "add", "origin", bare])
        try await git(["push", "-u", "origin", "main"])
        return bare
    }
}
