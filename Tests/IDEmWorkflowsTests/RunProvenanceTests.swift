import XCTest
import IDEmTasks
@testable import IDEmWorkflows

@MainActor
final class RunProvenanceTests: XCTestCase {
    private func run(origin: TaskOrigin?, branch: String?, base: String = "a1b2c3d4e5f6a7b8") -> WorkflowRun {
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        return WorkflowRun(title: "Login fix", slug: "login-fix", recipe: recipe(step("a")), recipeText: "",
                           recipeScope: .project, inputs: [:], agents: [:], baseCommit: base, branch: branch,
                           taskOrigin: origin, createdAt: t, updatedAt: t, status: .running)
    }

    private let jira = TaskOrigin(source: .jira, key: "ABC-12", url: URL(string: "https://example.atlassian.net/browse/ABC-12"),
                                  title: "Fix login")

    func testJiraTaskWithURL() {
        let p = WorkflowStyle.provenance(run(origin: jira, branch: "idem/fix-login"))
        XCTAssertEqual(p.task, "Jira ABC-12 · Fix login")
        XCTAssertEqual(p.git, "⎇ idem/fix-login @ a1b2c3d")
        XCTAssertEqual(p.tooltip, "Task: Jira ABC-12 · Fix login\nBranch: idem/fix-login\nBase commit: a1b2c3d4e5f6a7b8")
    }

    func testLocalTask() {
        let local = TaskOrigin(source: .local, key: "LOC-3", url: nil, title: "Tidy cart")
        let p = WorkflowStyle.provenance(run(origin: local, branch: "idem/tidy"))
        XCTAssertEqual(p.task, "Task LOC-3 · Tidy cart")
        XCTAssertTrue(p.tooltip.hasPrefix("Task: Task LOC-3 · Tidy cart\n"), p.tooltip)
    }

    func testEmptyTitleShowsKeyOnly() {
        let untitled = TaskOrigin(source: .jira, key: "ABC-12", url: nil, title: "")
        let p = WorkflowStyle.provenance(run(origin: untitled, branch: nil))
        XCTAssertEqual(p.task, "Jira ABC-12")
    }

    func testNoTaskHasNoTaskText() {
        let p = WorkflowStyle.provenance(run(origin: nil, branch: "idem/x"))
        XCTAssertNil(p.task)
        XCTAssertEqual(p.git, "⎇ idem/x @ a1b2c3d")
        XCTAssertEqual(p.tooltip, "Branch: idem/x\nBase commit: a1b2c3d4e5f6a7b8", "no task line for a standalone run")
    }

    func testNilBranchShowsBaseOnly() {
        let p = WorkflowStyle.provenance(run(origin: jira, branch: nil))
        XCTAssertEqual(p.git, "base a1b2c3d", "no empty branch placeholder")
        XCTAssertEqual(p.tooltip, "Task: Jira ABC-12 · Fix login\nBase commit: a1b2c3d4e5f6a7b8")
    }

    func testNothingKnownGivesEmptyGitAndTooltip() {
        let p = WorkflowStyle.provenance(run(origin: nil, branch: nil, base: ""))
        XCTAssertNil(p.task)
        XCTAssertNil(p.git)
        XCTAssertEqual(p.tooltip, "")
    }
}
