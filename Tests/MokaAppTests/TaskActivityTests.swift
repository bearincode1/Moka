import XCTest
@testable import MokaApp
import MokaAgents
import MokaTasks

final class TaskActivityTests: XCTestCase {
    func testMatchingAndDeduplication() {
        var local = TaskRecord(key: "ABC-1", title: "Local")
        var jira = TaskRecord(key: local.key, title: "Jira", source: .jira)
        var coder = session()
        coder.taskOrigin = local.origin
        local.linkedSessionID = coder.id
        jira.linkedSessionID = coder.id
        var independent = session()
        independent.taskOrigin = local.origin
        XCTAssertEqual(TaskActivity.summary(for: local, sessions: [coder, independent]).map(\.id), [coder.id, independent.id])
        XCTAssertTrue(TaskActivity.summary(for: jira, sessions: [coder]).isEmpty)
        let legacy = session()
        jira.linkedSessionID = legacy.id
        XCTAssertEqual(TaskActivity.summary(for: jira, sessions: [legacy]).map(\.id), [legacy.id])
        XCTAssertTrue(TaskActivity.summary(for: jira, sessions: []).isEmpty)
    }

    /// Flows were removed: a session a flow started is not the task's activity.
    func testFlowSessionsAreNotActivity() {
        let task = TaskRecord(title: "Task")
        var coder = session()
        coder.taskOrigin = task.origin
        coder.startedFrom = .flow
        XCTAssertTrue(TaskActivity.summary(for: task, sessions: [coder]).isEmpty)
    }

    func testActivityTransitions() {
        let task = TaskRecord(title: "Task")
        var agent = session()
        agent.taskOrigin = task.origin
        for (status, expected): (SessionStatus, String?) in [
            (.starting, "Starting"), (.working, "Working"), (.needsApproval, "Needs approval"),
            (.needsInput, "Needs input"), (.idle, nil), (.failed, nil)
        ] {
            agent.status = status
            XCTAssertEqual(TaskActivity.summary(for: task, sessions: [agent]).first?.state, expected)
        }
    }

    @MainActor
    func testOpeningOneOfTwoSessionsUsesItsRunID() throws {
        let task = TaskRecord(title: "Task")
        var first = session()
        var second = session()
        first.taskOrigin = task.origin
        second.taskOrigin = task.origin
        let runs = TaskActivity.summary(for: task, sessions: [first, second])
        let panel = TaskManagerPanel(frame: .zero)
        var opened: UUID?
        panel.onOpenSession = { opened = $0 }
        panel.openActivity(try XCTUnwrap(runs.last))
        XCTAssertEqual(opened, second.id)
    }

    private func session() -> AgentSessionRecord {
        AgentSessionRecord(title: "Agent", profileID: "test", worktreePath: "", branch: "",
                           baseBranch: "", status: .working)
    }
}
