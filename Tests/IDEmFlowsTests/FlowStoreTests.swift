import XCTest
import IDEmAgents
import IDEmCore
import IDEmTasks
@testable import IDEmFlows

@MainActor
final class FlowStoreTests: XCTestCase {
    private func tempDir() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("flowstore-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        return d
    }

    private func makeFlow(status: FlowStatus = .planning) -> Flow {
        let choice = FlowStageChoice(profileID: "p1", model: "m")
        return Flow(
            id: UUID(), title: "T", task: "do it",
            taskOrigin: TaskOrigin(source: .jira, key: "1", url: URL(string: "https://x.test/1"), title: "t"),
            baseCommit: "abc", createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_100), status: status,
            maxRounds: 3, pauseBetweenStages: true,
            stages: [FlowStage(kind: .plan, choice: choice, sessionID: UUID(), state: .running,
                               startedAt: Date(timeIntervalSince1970: 1_700_000_000), endedAt: nil,
                               rounds: [FlowReviewRound(key: "k", blocking: 1, advisory: 2, sentBack: true)])],
            questions: [FlowQuestion(text: "q", guess: "g", answer: nil)],
            specVersions: 1, plannerWorktree: "/tmp/w",
            events: [FlowEvent(at: Date(timeIntervalSince1970: 1_700_000_050), text: "hi", level: "info")])
    }

    func testFlowRoundTripsThroughTheStore() throws {
        let store = FlowStore(directory: tempDir())
        let statuses: [FlowStatus] = [.planning, .needsUser(.roundLimit), .paused, .coding, .reviewing,
                                      .passed, .finished("done"), .stopped, .failed("boom")]
        let flows = statuses.map { makeFlow(status: $0) }
        for f in flows { try store.save(f) }
        let loaded = store.load()
        XCTAssertEqual(loaded.count, flows.count)
        for f in flows { XCTAssertEqual(loaded.first { $0.id == f.id }, f) }
        var changed = flows[0]; changed.title = "new"
        try store.save(changed)
        XCTAssertEqual(store.load().count, flows.count)
        XCTAssertEqual(store.load().first { $0.id == changed.id }?.title, "new")
    }

    func testUsageEntriesRoundTripThroughTheStore() throws {
        let store = FlowStore(directory: tempDir())
        var f = makeFlow()
        f.update(.plan) { $0.usage = [FlowUsageEntry(id: "s#1", tokens: TokenUsage(input: 1000, output: 100, cachedInput: 400)),
                                      FlowUsageEntry(id: "s#2")] }
        try store.save(f)
        XCTAssertEqual(store.load().first, f)
        XCTAssertEqual(store.load().first?.usage(.plan).total, 1100)
        XCTAssertTrue(store.load().first?.usage(.plan).isPartial == true)
    }

    func testRecordsSavedBeforeUsageWasKeptStillLoad() throws {
        let dir = tempDir()
        let store = FlowStore(directory: dir)
        let f = makeFlow()
        try store.save(f)
        // Strip `usage` from the saved stage, as records written before token counts were kept have it.
        let url = dir.appendingPathComponent("flows.json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        for i in json.indices {
            var stages = try XCTUnwrap(json[i]["stages"] as? [[String: Any]])
            for j in stages.indices { stages[j].removeValue(forKey: "usage") }
            json[i]["stages"] = stages
        }
        try JSONSerialization.data(withJSONObject: json).write(to: url)

        let loaded = try XCTUnwrap(store.load().first)
        XCTAssertEqual(loaded, f)
        XCTAssertTrue(loaded.stage(.plan)?.usage.isEmpty == true)
        XCTAssertTrue(loaded.usage(.plan).isUnavailable, "a stage that ran with no counts reads as unavailable, not as zero")
    }

    func testSpecVersionsAreKeptSeparately() throws {
        let store = FlowStore(directory: tempDir())
        let id = UUID()
        _ = try store.writeSpec("one", flow: id, version: 1)
        let url = try store.writeSpec("two", flow: id, version: 2)
        XCTAssertEqual(url, store.specURL(flow: id, version: 2))
        XCTAssertEqual(store.spec(flow: id, version: 1), "one")
        XCTAssertEqual(store.spec(flow: id, version: 2), "two")
        XCTAssertNil(store.spec(flow: id, version: 3))
    }

    func testDeleteRemovesFlowAndItsFolder() throws {
        let store = FlowStore(directory: tempDir())
        let f = makeFlow()
        try store.save(f)
        let url = try store.writeSpec("s", flow: f.id, version: 1)
        try store.delete(f.id)
        XCTAssertTrue(store.load().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path))
    }
}
