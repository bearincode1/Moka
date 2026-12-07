import XCTest
import MokaTasks
@testable import MokaWorkflows

@MainActor
final class WorkflowStoreTests: XCTestCase {
    private func tempDir() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("wfstore-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        return d
    }

    func sampleRun(status: RunStatus, createdAt: Date = Date(timeIntervalSince1970: 1_700_000_000)) throws -> WorkflowRun {
        let text = """
        {"version":1,"name":"r","inputs":{"task":{"kind":"prompt","required":true}},"steps":[
          {"type":"step","id":"a","role":"coder","prompt":"do {{task}}"}]}
        """
        let recipe = try RecipeCoding.decode(Data(text.utf8))
        let t0 = Date(timeIntervalSince1970: 1_700_000_100)
        let session = UUID()
        let executions = [
            "a": NodeExecution(key: "a", nodeID: "a", state: .done, sessionID: session, launchedAt: t0, startedAt: t0,
                               endedAt: t0.addingTimeInterval(5), verdict: .approved, hasOutput: true),
            "b": NodeExecution(key: "b", nodeID: "b", state: .needsUser, needs: .questions,
                               questions: [WorkflowQuestion(text: "Which DB?", guess: "Postgres", answer: "SQLite")],
                               continuedByUser: true),
            "c": NodeExecution(key: "c", nodeID: "c", state: .failed, error: "boom", exitCode: 2),
            "loop[2]/r": NodeExecution(key: "loop[2]/r", nodeID: "r", state: .interrupted, reviewKey: "loop[2]/reviews/x",
                                       pass: 2, extraPasses: 3),
            "d": NodeExecution(key: "d", nodeID: "d", state: .skipped),
            "e": NodeExecution(key: "e", nodeID: "e", state: .cancelled),
            "f": NodeExecution(key: "f", nodeID: "f", state: .running),
            "g": NodeExecution(key: "g", nodeID: "g"),
        ]
        return WorkflowRun(
            id: UUID(), title: "Coupon codes", slug: "coupon-codes", recipe: recipe, recipeText: text,
            recipeScope: .project, inputs: ["task": "Add coupons"],
            agents: ["coder": ResolvedAgent(profileID: "claude", model: "opus", warning: "w")],
            baseCommit: "abc123", branch: "moka/coupon", worktree: "/tmp/wt", anchorSession: UUID(),
            taskOrigin: TaskOrigin(source: .jira, key: "ABC-1", url: URL(string: "https://x.test/ABC-1"), title: "T"),
            createdAt: createdAt, updatedAt: createdAt.addingTimeInterval(60), status: status,
            executions: executions, latest: ["a": "a"], artifacts: ["requirements": ".moka/specs/s/requirements.md"],
            approvals: [ApprovalRecord(artifact: "requirements", sha256: "ff", revision: 1, approvedAt: t0)],
            stepSessions: ["a": session], revisions: ["requirements": 2],
            events: [RunEvent(at: t0, text: "started", level: "info"), RunEvent(at: t0, text: "bad", level: "error")])
    }

    func testRunRoundTripsAndOutputsAreSeparateFiles() throws {
        let store = WorkflowStore(directory: tempDir())
        let run = try sampleRun(status: .needsUser(.approval))
        try store.save(run)
        try store.writeOutput("hello", run: run.id, key: "code-loop[2]/reviews/review-tests")
        XCTAssertEqual(store.loadAll(), [run])
        XCTAssertEqual(store.output(run: run.id, key: "code-loop[2]/reviews/review-tests"), "hello")
        XCTAssertEqual(WorkflowStore.fileName(for: "code-loop[2]/reviews/review-tests"), "code-loop_2_--reviews--review-tests.md")
        try store.writePrompt("p", run: run.id, key: "a")
        XCTAssertEqual(store.prompt(run: run.id, key: "a"), "p")
        XCTAssertNil(store.output(run: run.id, key: "missing"))
    }

    func testRevisionsAreStoredPerArtifact() throws {
        let store = WorkflowStore(directory: tempDir())
        let id = UUID()
        let url = try store.writeRevision("v1", run: id, artifact: "requirements", revision: 1)
        XCTAssertEqual(url.lastPathComponent, "requirements-r1.md")
        XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, "approvals")
        XCTAssertEqual(store.revision(run: id, artifact: "requirements", revision: 1), "v1")
        XCTAssertNil(store.revision(run: id, artifact: "requirements", revision: 2))
    }

    func testEveryRunStatusRoundTrips() throws {
        let store = WorkflowStore(directory: tempDir())
        let statuses: [RunStatus] = [.running, .needsUser(.sessionWaiting), .needsUser(.loopCap), .paused(nil),
                                     .paused("why"), .completed, .failed("x"), .stopped, .finished("merged")]
        var runs: [WorkflowRun] = []
        for (i, s) in statuses.enumerated() {
            let r = try sampleRun(status: s, createdAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(i)))
            try store.save(r)
            runs.append(r)
        }
        let loaded = store.loadAll()
        XCTAssertEqual(loaded, runs.reversed())  // newest first
        XCTAssertEqual(loaded.map(\.status), statuses.reversed())
    }

    func testUnreadableRunIsBackedUpAndSkipped() throws {
        let dir = tempDir()
        let store = WorkflowStore(directory: dir)
        let folder = dir.appendingPathComponent("runs/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("garbage".utf8).write(to: folder.appendingPathComponent("run.json"))
        XCTAssertEqual(store.loadAll(), [])
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertTrue(names.contains { $0.hasPrefix("run.json.bak-") })
        XCTAssertFalse(names.contains("run.json"))
    }

    func testRunSavedBeforeLaterFieldsStillLoads() throws {
        let dir = tempDir()
        let store = WorkflowStore(directory: dir)
        var run = try sampleRun(status: .completed)
        run.roles = ["coder": WorkflowRole(id: "coder", name: "Coder", description: "", access: .write, instructions: "x")]
        run.worktreeProtected = true
        try store.save(run)
        XCTAssertEqual(store.loadAll(), [run], "the new fields round-trip")

        // The same run as an older version saved it: no roles, no protection flag, no collections.
        let file = dir.appendingPathComponent("runs/\(run.id.uuidString)/run.json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        for key in ["roles", "worktreeProtected", "inputs", "agents", "executions", "latest", "artifacts", "approvals",
                    "stepSessions", "revisions", "events"] {
            json[key] = nil
        }
        try JSONSerialization.data(withJSONObject: json).write(to: file)
        let loaded = try XCTUnwrap(store.loadAll().first, "an older run is not backed up and hidden")
        XCTAssertEqual(loaded.id, run.id)
        XCTAssertNil(loaded.roles)
        XCTAssertNil(loaded.worktreeProtected)
        XCTAssertEqual(loaded.executions, [:])
        XCTAssertEqual(loaded.events, [])
        XCTAssertEqual(loaded.status, .completed)
    }

    func testDistinctValidKeysGetDistinctFileNames() {
        XCTAssertNotEqual(WorkflowStore.fileName(for: "a/b"), WorkflowStore.fileName(for: "a-b"))
        XCTAssertNotEqual(WorkflowStore.fileName(for: "l[1]/x"), WorkflowStore.fileName(for: "l[1]-x"))
    }

    func testDeleteRemovesFolder() throws {
        let dir = tempDir()
        let store = WorkflowStore(directory: dir)
        let run = try sampleRun(status: .running)
        try store.save(run)
        try store.writeOutput("x", run: run.id, key: "a")
        try store.delete(run.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("runs/\(run.id.uuidString)").path))
        XCTAssertEqual(store.loadAll(), [])
    }
}
