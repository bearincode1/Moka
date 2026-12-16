import XCTest
import AppKit
@testable import MokaApp
import MokaCore
import MokaGit
@testable import MokaAgents

/// Opening the file links of a conversation when the file is not where the link says.
@MainActor
final class AgentFileLinkTests: XCTestCase {
    private var root = "", gone = ""
    private var c: ProjectWindowController!
    private var manager: SessionManager!
    private var record: ProjectRecord!

    override func setUp() async throws {
        root = canonicalPath(NSTemporaryDirectory()) + "/links-\(UUID().uuidString)"
        gone = root + ".worktrees/agent-x"
        for f in ["src/Service.php", "a/Same.php", "b/Same.php", "docs/plan.md"] {
            try FileManager.default.createDirectory(atPath: (root + "/" + f as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try "1\n2\n3\n4\n".write(toFile: root + "/" + f, atomically: true, encoding: .utf8)
        }
        for args in [["init", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@example.com"],
                     ["config", "commit.gpgsign", "false"], ["add", "-A"], ["commit", "-m", "init"]] {
            _ = try await Shell.output("git", args, cwd: root)
        }
        record = ProjectRecord(name: "links", rootPath: root)
        c = ProjectWindowController(project: record)
        await c.bootstrapTask?.value
        try XCTSkipUnless(c.agentsEnabled, "the agents plugin is switched off in Settings")
        func session(_ path: String) -> AgentSessionRecord {
            AgentSessionRecord(title: path, profileID: "none", worktreePath: path, branch: "x", baseBranch: "main", status: .idle)
        }
        let here = session(root)
        let store = SessionStore(directory: URL(fileURLWithPath: root + "-store"))
        store.save([here, session(gone)])
        manager = SessionManager(projectRoot: root, store: store, settings: AppSettings(), projectSettings: ProjectSettings(), profiles: [])
        c.agentManager = manager
        c.focusAgentSession(here.id)
        XCTAssertTrue(c.conversationVisible)
    }

    override func tearDown() async throws {
        manager?.shutdown()
        if let c {
            for key in [c.leftToolKey, c.rightToolKey, c.agentsSourcesKey, c.agentsListModeKey] { UserDefaults.standard.removeObject(forKey: key) }
            c.close()
        }
        c = nil
        let projects = AppEnvironment.shared.store.baseURL.appendingPathComponent("projects")
        for suffix in [".json", "-agents", "-tasks"] {
            try? FileManager.default.removeItem(at: projects.appendingPathComponent(record.id.uuidString + suffix))
        }
        for p in [root, root + "-store", root + ".worktrees"] { try? FileManager.default.removeItem(atPath: p) }
    }

    private var openPath: String? { c.current.activeDocument?.path }

    func testAFileThatExistsOpens() async {
        await c.openAgentFile(root + "/docs/plan.md", line: 2).value
        XCTAssertEqual(openPath, root + "/docs/plan.md")
        XCTAssertNil(c.linkNotice)
    }

    func testAShortenedPathIsFound() async {
        await c.openAgentFile(root + "/Service.php", line: 3).value
        XCTAssertEqual(openPath, root + "/src/Service.php")
    }

    func testSeveralMatchesAsk() async {
        var offered: [String] = []
        c.chooseLinkedFile = { paths, pick in offered = paths; pick(paths[1]) }
        await c.openAgentFile(root + "/Same.php", line: 1).value
        XCTAssertEqual(offered, ["a/Same.php", "b/Same.php"])
        XCTAssertEqual(openPath, root + "/b/Same.php")
    }

    func testARemovedWorktreesFileOpensFromTheProjectAndSaysSo() async {
        await c.openAgentFile(gone + "/docs/plan.md", line: 1).value
        XCTAssertEqual(openPath, root + "/docs/plan.md")
        XCTAssertTrue(c.linkNotice?.contains("worktree was removed") ?? false)
    }

    func testAMissingFileKeepsTheConversation() async {
        await c.openAgentFile(root + "/src/Nope.php", line: 1).value
        XCTAssertNil(openPath)
        XCTAssertTrue(c.conversationVisible)
        XCTAssertTrue(c.editorSplit.isHidden)
        XCTAssertTrue(c.linkNotice?.contains("Nope.php") ?? false)
    }

    func testAProgramIsRevealedNotRun() async throws {
        var revealed: String?
        c.revealLinkedItem = { revealed = $0 }
        let tool = root + "/tool"
        try Data([0xCA, 0xFE, 0, 0]).write(to: URL(fileURLWithPath: tool))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool)
        await c.openAgentFile(tool, line: 1).value
        XCTAssertEqual(revealed, tool)
        XCTAssertTrue(c.editorSplit.isHidden)
    }

    func testAFolderKeepsTheConversation() async {
        var revealed: String?
        c.revealLinkedItem = { revealed = $0 }
        await c.openAgentFile(root + "/docs", line: 1).value
        XCTAssertEqual(revealed, root + "/docs")
        XCTAssertTrue(c.editorSplit.isHidden)
    }
}
