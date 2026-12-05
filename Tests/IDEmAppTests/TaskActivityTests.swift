import XCTest
@testable import IDEmApp
import IDEmAgents
import IDEmFlows
import IDEmTasks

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
        let flow = Flow(title: "Flow", task: local.title, taskOrigin: local.origin, baseCommit: "",
                        status: .coding, maxRounds: 1, pauseBetweenStages: false,
                        stages: [FlowStage(kind: .code, choice: FlowStageChoice(profileID: "test"), sessionID: coder.id)])
        XCTAssertEqual(TaskActivity.summary(for: local, flows: [flow], sessions: [coder, independent]).map(\.id),
                       [flow.id, independent.id])
        XCTAssertTrue(TaskActivity.summary(for: jira, flows: [], sessions: [coder]).isEmpty)
        var secondFlow = flow
        secondFlow.id = UUID()
        secondFlow.status = .planning
        secondFlow.stages = []
        XCTAssertEqual(
            TaskActivity.summary(for: local, flows: [flow, secondFlow], sessions: [coder, independent]).map(\.id),
            [flow.id, secondFlow.id, independent.id]
        )
        XCTAssertTrue(TaskActivity.summary(for: jira, flows: [flow], sessions: [coder, independent]).isEmpty)
        let legacy = session()
        jira.linkedSessionID = legacy.id
        XCTAssertEqual(TaskActivity.summary(for: jira, flows: [], sessions: [legacy]).map(\.id), [legacy.id])
        XCTAssertTrue(TaskActivity.summary(for: jira, flows: [], sessions: []).isEmpty)
    }

    func testActivityTransitions() {
        let task = TaskRecord(title: "Task")
        var flow = Flow(title: "Flow", task: task.title, taskOrigin: task.origin, baseCommit: "",
                        maxRounds: 1, pauseBetweenStages: false)
        for (status, expected): (FlowStatus, String?) in [
            (.planning, "Planning"), (.needsUser(.specApproval), "Needs approval"),
            (.coding, "Coding"), (.passed, nil), (.finished("Merged"), nil)
        ] {
            flow.status = status
            XCTAssertEqual(TaskActivity.summary(for: task, flows: [flow], sessions: []).first?.state, expected)
        }

        var agent = session()
        agent.taskOrigin = task.origin
        for (status, expected): (SessionStatus, String?) in [
            (.starting, "Starting"), (.working, "Working"), (.needsApproval, "Needs approval"),
            (.needsInput, "Needs input"), (.idle, nil), (.failed, nil)
        ] {
            agent.status = status
            XCTAssertEqual(TaskActivity.summary(for: task, flows: [], sessions: [agent]).first?.state, expected)
        }
    }

    @MainActor
    func testOpeningOneOfTwoSessionsUsesItsRunID() throws {
        let task = TaskRecord(title: "Task")
        var first = session()
        var second = session()
        first.taskOrigin = task.origin
        second.taskOrigin = task.origin
        let runs = TaskActivity.summary(for: task, flows: [], sessions: [first, second])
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
