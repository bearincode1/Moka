import XCTest
import AppKit
import MokaCore
@testable import MokaAgents
@testable import MokaApp

/// Going to the next session that waits for the user.
@MainActor final class NextWaitingTests: XCTestCase {
    private func waiting(_ id: UUID, _ ago: TimeInterval) -> AgentCenter.Waiting { .init(id: id, since: Date(timeIntervalSince1970: 1000 - ago), show: {}) }

    func testTheOneThatWaitsLongestFirstThenTheOthersInTurn() {
        let a = UUID(), b = UUID(), c = UUID()
        let list = [waiting(b, 20), waiting(c, 10), waiting(a, 30)]
        XCTAssertEqual(AgentCenter.next(in: list, after: nil)?.id, a)
        XCTAssertEqual(AgentCenter.next(in: list, after: a)?.id, b)
        XCTAssertEqual(AgentCenter.next(in: list, after: c)?.id, a, "round again")
        XCTAssertEqual(AgentCenter.next(in: list, after: UUID())?.id, a, "it waits no more")
        XCTAssertNil(AgentCenter.next(in: [], after: a))
    }

    func testWhatWaitsInAProject() async throws {
        let root = canonicalPath(NSTemporaryDirectory()) + "/moka-next-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let c = ProjectWindowController(project: ProjectRecord(name: "shop", rootPath: root), environment: AppEnvironment(store: ProjectStore(baseURL: URL(fileURLWithPath: root + "/.data"))))
        defer { c.close() }
        await c.bootstrapTask?.value
        func session(_ title: String) -> AgentSessionRecord {
            AgentSessionRecord(title: title, profileID: "none", worktreePath: root, branch: "main", baseBranch: "main", status: .idle)
        }
        let asks = session("Asks"), works = session("Works"), ready = session("Ready")
        let store = SessionStore(directory: URL(fileURLWithPath: root + "/.store"))
        store.save([asks, works, ready])
        let m = SessionManager(projectRoot: root, store: store, settings: AppSettings(), projectSettings: ProjectSettings(), profiles: [])
        defer { m.shutdown() }
        c.agentManager = m
        m.setStatusForTesting(works.id, .working); m.setStatusForTesting(ready.id, .doneUnreviewed)
        let center = AgentCenter()
        center.register(c)
        c.agentCenter = center
        XCTAssertEqual(center.waiting().map(\.id), [ready.id], "nothing asks: what is ready for review")
        m.setStatusForTesting(asks.id, .needsApproval)
        XCTAssertEqual(center.waiting().map(\.id), [asks.id])
        XCTAssertTrue(center.goToNextWaiting())
        XCTAssertEqual(c.agentsPanel?.selectedSessionID, asks.id); XCTAssertTrue(c.conversationVisible)
        m.setStatusForTesting(asks.id, .idle); m.setStatusForTesting(ready.id, .idle)
        XCTAssertFalse(center.goToNextWaiting())
    }
}
