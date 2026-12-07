import XCTest
@testable import IDEmApp
import IDEmCore
@testable import IDEmAgents
import IDEmTasks
@testable import IDEmWorkflows

@MainActor
final class PullRequestDescriptionTests: XCTestCase {
    private var root = ""

    override func setUp() async throws {
        root = NSTemporaryDirectory() + "idem-prdesc-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(atPath: root) }

    @discardableResult
    private func git(_ args: String...) async throws -> String {
        try await Shell.output("git", args, cwd: root).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func write(_ rel: String, _ text: String) throws {
        let path = root + "/" + rel
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    func testSessionContext() async throws {
        try await git("init", "-q", "-b", "main")
        try await git("config", "user.email", "t@example.com")
        try await git("config", "user.name", "T")
        try write("a.txt", "one\n")
        try await git("add", ".")
        try await git("commit", "-qm", "base")
        let base = try await git("rev-parse", "HEAD")
        try write("b.txt", "two\n")
        try await git("add", ".")
        try await git("commit", "-qm", "work")
        try write("a.txt", "one changed\n")   // uncommitted
        try write("c.txt", "new\n")           // untracked

        var rec = AgentSessionRecord(id: UUID(), title: "Coupons", profileID: "claude", worktreePath: root, branch: "s/coupons",
                                     baseBranch: "main", status: .idle)
        rec.taskOrigin = TaskOrigin(source: .jira, key: "SHOP-12", url: nil, title: "Coupons")
        rec.baseCommit = base
        let items: [TranscriptItem] = [
            .user(id: UUID(), text: "Add coupon codes", attachments: []),
            .agent(id: UUID(), text: "Working on it"),
            .user(id: UUID(), text: "Also validate expiry", attachments: []),
            .thought(id: UUID(), text: "hmm"),
            .agent(id: UUID(), text: "Done: coupons with expiry checks"),
        ]
        var c = ProjectWindowController.sessionContext(rec, items: items, agentName: "Claude Code")
        XCTAssertEqual(c.request, "Add coupon codes")
        XCTAssertEqual(c.userMessages, ["Add coupon codes", "Also validate expiry"])
        XCTAssertEqual(c.lastAgentMessage, "Done: coupons with expiry checks")
        XCTAssertEqual(c.task?.key, "SHOP-12")
        XCTAssertEqual(c.agentName, "Claude Code")

        let change = await ProjectWindowController.changeSummary(worktree: root, base: base)
        XCTAssertEqual(change.files, ["a.txt", "b.txt", "c.txt"], "committed, uncommitted and untracked changes")
        XCTAssertTrue(change.stat?.contains("changed") == true, change.stat ?? "nil")
        c.files = change.files
        XCTAssertEqual(c.files.count, 3)

        let missing = await ProjectWindowController.changeSummary(worktree: root + "/gone", base: base)
        XCTAssertEqual(missing.files, [], "a removed worktree has no files")
    }

    func testRunContext() throws {
        try write("openspec/changes/add-coupons/proposal.md", "## Why\nCustomers asked.")
        try write("openspec/changes/add-coupons/design.md", "Use a table.")
        let outside = NSTemporaryDirectory() + "idem-outside-" + UUID().uuidString + ".md"
        try "secret".write(toFile: outside, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: outside) }

        let recipe = WorkflowRecipe(version: 1, name: "spec", description: nil, inputs: [:],
                                    steps: [.step(StepNode(id: "a", role: "coder", prompt: "do it"))])
        var run = WorkflowRun(title: "Coupons", slug: "coupons", recipe: recipe, recipeText: "", recipeScope: .project,
                              inputs: ["request": "Let users apply coupon codes"], agents: [:], baseCommit: "abc",
                              worktree: root, createdAt: Date(), updatedAt: Date(), status: .completed)
        run.taskOrigin = TaskOrigin(source: .jira, key: "SHOP-12", url: nil, title: "Coupons")
        run.artifacts = ["proposal": "openspec/changes/add-coupons/proposal.md",
                         "design": "openspec/changes/add-coupons/design.md",
                         "tasks": "openspec/changes/add-coupons/tasks.md",   // missing
                         "notes": outside]                                    // outside the worktree
        func exec(_ key: String, _ node: String, verdict: Verdict? = nil, pass: Int? = nil, exit: Int32? = nil,
                  ended: TimeInterval) -> NodeExecution {
            var e = NodeExecution(key: key, nodeID: node)
            e.state = .done; e.verdict = verdict; e.pass = pass; e.exitCode = exit
            e.endedAt = Date(timeIntervalSince1970: ended)
            return e
        }
        run.executions = ["r1": exec("r1", "review", verdict: .changesRequested, pass: 1, ended: 1),
                          "r2": exec("r2", "review", verdict: .approved, pass: 2, ended: 3),
                          "t1": exec("t1", "run-tests", exit: 0, ended: 2),
                          "c1": exec("c1", "code", ended: 0)]
        let c = ProjectWindowController.runContext(run, agentName: "Claude Code",
                                                   output: { $0 == "r1" ? "Handle expired coupons." : nil },
                                                   readFile: { try? String(contentsOfFile: $0, encoding: .utf8) })
        XCTAssertEqual(c.request, "Let users apply coupon codes")
        XCTAssertEqual(c.task?.key, "SHOP-12")
        XCTAssertEqual(c.artifacts.map(\.name), ["design", "proposal", "first review (review)"])
        XCTAssertEqual(c.artifacts.first { $0.name == "proposal" }?.text, "## Why\nCustomers asked.")
        XCTAssertEqual(c.artifacts.last?.text, "Handle expired coupons.")
        XCTAssertFalse(c.artifacts.contains { $0.text == "secret" }, "a file outside the worktree is not read")
        XCTAssertEqual(c.checks, ["review (pass 1): changes requested", "run-tests: passed", "review (pass 2): approved"])
        XCTAssertEqual(c.specFolder, "openspec/changes/add-coupons")
        XCTAssertEqual(c.agentName, "Claude Code")
    }

    func testWriterRoleResolves() throws {
        let role = try XCTUnwrap(try BuiltInResources.roles().first { $0.id == "pr-writer" })
        XCTAssertEqual(role.access, .readOnly)
        XCTAssertFalse(role.instructions.isEmpty)

        var settings = AppSettings()
        settings.agentProfiles = [AgentProfile(id: "claude", name: "Claude Code", icon: "sparkles", command: "claude"),
                                  AgentProfile(id: "codex", name: "Codex", icon: "terminal", command: "codex")]
        settings.defaultAgentProfileID = "claude"
        var project = ProjectSettings()
        project.workflowRoleAgents = ["pr-writer": FlowStageChoice(profileID: "codex", model: "gpt-5")]

        let withRole = try XCTUnwrap(ProjectWindowController.pullRequestWriterChoice(role: role, settings: settings, projectSettings: project))
        XCTAssertEqual(withRole.profile.id, "codex", "the project's choice for the role, as other roles resolve")
        XCTAssertEqual(withRole.model, "gpt-5")

        let off = try XCTUnwrap(ProjectWindowController.pullRequestWriterChoice(role: nil, settings: settings, projectSettings: project))
        XCTAssertEqual(off.profile.id, "claude", "Workflows off: the default profile")
        XCTAssertNil(off.model)

        var none = settings
        none.agentProfiles = []
        none.defaultAgentProfileID = "missing"
        XCTAssertNotNil(ProjectWindowController.pullRequestWriterChoice(role: nil, settings: none, projectSettings: project),
                        "an empty edited list falls back to the built-ins")
        XCTAssertNil(ProjectWindowController.pullRequestWriterChoice(role: nil, settings: none, projectSettings: project,
                                                                    profiles: []), "no profiles: no writer")
    }
}
