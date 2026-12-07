import XCTest
@testable import MokaApp
@testable import MokaAgents
import MokaCore
import MokaTasks
import MokaReview
import MokaWorkflows

@MainActor
final class TaskStatusAutomationTests: XCTestCase {
    func testColumnsHaveCoffeeNames() {
        XCTAssertEqual(TaskStatus.allCases.map(\.title), ["Beans", "Brewing", "Tasting", "Served"])
    }

    func testMilestonesMoveATask() {
        func moves(_ milestone: TaskMilestone) -> [TaskStatus?] { TaskStatus.allCases.map(milestone.status(after:)) }
        // From Beans, Brewing, Tasting, Served; nil leaves the card where it is.
        XCTAssertEqual(moves(.started), [.inProgress, nil, .inProgress, .inProgress])
        XCTAssertEqual(moves(.readyForReview), [.review, .review, nil, nil])
        XCTAssertEqual(moves(.merged), [.done, .done, .done, nil])
    }

    func testSessionsMoveTheirLocalTaskOnNewEventsOnly() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("moka-task-status-\(UUID())")
        let root = temp.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let environment = AppEnvironment(store: ProjectStore(baseURL: temp.appendingPathComponent("app-data")))
        let controller = ProjectWindowController(project: ProjectRecord(name: "Status", rootPath: root.path),
                                                 environment: environment)
        defer {
            controller.close()
            try? FileManager.default.removeItem(at: temp)
        }
        let board = try XCTUnwrap(controller.ensureTaskManagerController())
        let task = try board.localStore.insert(TaskRecord(title: "Task"))
        var session = AgentSessionRecord(title: "Work", profileID: "test", worktreePath: root.path,
                                         branch: "", baseBranch: "", status: .idle)
        session.taskOrigin = task.origin
        SessionStore(directory: controller.agentStoreDirectory).save([session])
        let manager = try XCTUnwrap(controller.ensureAgentManager())

        func status() async throws -> TaskStatus? { try await board.localStore.listTasks().first?.status }

        // A session found at launch is not a new start.
        controller.agentSessionChanged(session.id)
        var current = try await status()
        XCTAssertEqual(current, .todo)

        // First sight of a session: it just started.
        controller.agentStatuses[session.id] = nil
        controller.agentSessionChanged(session.id)
        current = try await status()
        XCTAssertEqual(current, .inProgress)

        // A finished turn leaves the card brewing.
        manager.setStatusForTesting(session.id, .doneUnreviewed)
        current = try await status()
        XCTAssertEqual(current, .inProgress)

        manager.markFinished(session.id, .mrOpened("https://example.test/1"))
        current = try await status()
        XCTAssertEqual(current, .review)

        manager.markFinished(session.id, .merged)
        current = try await status()
        XCTAssertEqual(current, .done)

        // A card dragged back stays: nothing new happened.
        let served = try await board.localStore.listTasks()[0]
        _ = try await board.localStore.move(served, to: .todo)
        controller.agentSessionChanged(session.id)
        current = try await status()
        XCTAssertEqual(current, .todo)
    }
    func testRunStatusesMoveTheirTask() {
        XCTAssertEqual(ProjectWindowController.taskMilestone(RunStatus.completed), .readyForReview)
        XCTAssertEqual(ProjectWindowController.taskMilestone(RunStatus.inReview("https://example.test/1")), .readyForReview)
        XCTAssertEqual(ProjectWindowController.taskMilestone(RunStatus.finished("Merged")), .merged)
        XCTAssertEqual(ProjectWindowController.taskMilestone(RunStatus.finished("Merge request opened")), .readyForReview,
                       "a request Moka could not follow")
        XCTAssertNil(ProjectWindowController.taskMilestone(RunStatus.finished("Closed")))
        XCTAssertNil(ProjectWindowController.taskMilestone(RunStatus.finished("Discarded")))
    }

    func testAPullRequestMergedOnTheServerMovesTheTaskToDone() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("moka-task-status-\(UUID())")
        let root = temp.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let environment = AppEnvironment(store: ProjectStore(baseURL: temp.appendingPathComponent("app-data")))
        let controller = ProjectWindowController(project: ProjectRecord(name: "Status", rootPath: root.path),
                                                 environment: environment)
        defer {
            controller.close()
            try? FileManager.default.removeItem(at: temp)
        }
        let board = try XCTUnwrap(controller.ensureTaskManagerController())
        let task = try board.localStore.insert(TaskRecord(title: "Task"))
        var session = AgentSessionRecord(title: "Work", profileID: "test", worktreePath: root.path,
                                         branch: "", baseBranch: "", status: .idle)
        session.taskOrigin = task.origin
        SessionStore(directory: controller.agentStoreDirectory).save([session])
        let manager = try XCTUnwrap(controller.ensureAgentManager())
        func status() async throws -> TaskStatus? { try await board.localStore.listTasks().first?.status }

        manager.markFinished(session.id, .mrOpened("https://github.com/o/r/pull/1"))
        var current = try await status()
        XCTAssertEqual(current, .review)

        let merged = PullRequestStatus(state: .merged, title: "T", isDraft: false, reviewDecision: nil, checksStatus: nil,
                                       hasConflicts: false, headSHA: "h", unresolvedThreads: 0)
        manager.updatePullRequest(session.id, status: merged, error: nil, at: Date())
        current = try await status()
        XCTAssertEqual(current, .done, "merged on the server: the task is done")
    }
}
