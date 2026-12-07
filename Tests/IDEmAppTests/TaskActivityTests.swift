import XCTest
@testable import IDEmApp
@testable import IDEmAgents
import IDEmCore
import IDEmFlows
import IDEmTasks

final class TaskActivityTests: XCTestCase {
    @MainActor
    func testStreamingCoalescesActivityUpdatesAndStatusChangesAreImmediate() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("idem-activity-\(UUID())")
        let root = temp.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let environment = AppEnvironment(store: ProjectStore(baseURL: temp.appendingPathComponent("app-data")))
        let controller = ProjectWindowController(project: ProjectRecord(name: "Activity", rootPath: root.path),
                                                 environment: environment)
        defer {
            controller.close()
            try? FileManager.default.removeItem(at: temp)
        }
        let session = AgentSessionRecord(title: "Streaming", profileID: "test", worktreePath: root.path,
                                         branch: "", baseBranch: "", status: .idle)
        SessionStore(directory: controller.agentStoreDirectory).save([session])
        for _ in 0..<200 where controller.current == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(controller.current)
        let manager = try XCTUnwrap(controller.ensureAgentManager())
        let board = try XCTUnwrap(controller.ensureTaskManagerController())
        _ = try board.localStore.insert(TaskRecord(title: "Task"))
        // Let the board's initial refresh run before counting session-driven refreshes.
        await Task { @MainActor in await board.refresh() }.value
        var refreshes = 0
        board.activityForTask = { _ in
            refreshes += 1
            return []
        }
        for _ in 0..<50 {
            manager.record(session.id, .update(["sessionUpdate": "agent_message_chunk",
                                               "content": ["type": "text", "text": "a"]]))
        }
        XCTAssertEqual(refreshes, 1)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(refreshes, 2)

        manager.record(session.id, .error(text: "another change"))
        let beforeStatus = refreshes
        manager.setStatusForTesting(session.id, .working)
        XCTAssertEqual(refreshes, beforeStatus + 1)
        XCTAssertEqual(controller.agentStatuses[session.id], .working)
    }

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
