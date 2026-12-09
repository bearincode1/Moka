import XCTest
@testable import MokaAgents

private final class ReqBox: @unchecked Sendable {
    private let lock = NSLock()
    private var r: PermissionRequest?
    func set(_ v: PermissionRequest) { lock.lock(); r = v; lock.unlock() }
    func get() -> PermissionRequest? { lock.lock(); defer { lock.unlock() }; return r }
}

private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _updates: [SessionUpdate] = []
    func add(_ u: SessionUpdate) { lock.lock(); _updates.append(u); lock.unlock() }
    var updates: [SessionUpdate] { lock.lock(); defer { lock.unlock() }; return _updates }
}

private func withTimeout<T>(_ seconds: Double, _ op: @escaping () async throws -> T) async throws -> T {
    try await raceTimeout(seconds, onTimeout: { JSONRPCError(code: -1, message: "test timeout") }, op)
}

final class ACPClientTests: XCTestCase {
    private func profile(_ scenario: String) throws -> AgentProfile {
        let path = try XCTUnwrap(Bundle.module.path(forResource: "fake_acp_agent", ofType: "py", inDirectory: "Fixtures"))
        return AgentProfile(id: "fake", name: "Fake", icon: "x", command: "/usr/bin/env", args: ["python3", path, scenario])
    }

    private func tempDir() throws -> String {
        let d = NSTemporaryDirectory() + "acp-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
        return d  // deliberately not canonicalised (/var vs /private/var)
    }

    func testBasicTurnParsesUpdates() async throws {
        let dir = try tempDir()
        let client = ACPClient(profile: try profile("basic"), cwd: dir)
        let rec = Recorder()
        client.onUpdate = { rec.add($0) }
        defer { client.stop() }
        let stop = try await withTimeout(10) {
            try await client.start()
            _ = try await client.newSession()
            return try await client.prompt([.text("hi")])
        }
        XCTAssertEqual(stop, .end_turn)
        let ups = rec.updates
        XCTAssertEqual(ups.filter { if case .agentMessage = $0 { return true }; return false }.count, 3)
        var sawCall = false, sawDone = false
        for u in ups {
            if case .toolCall(let t) = u {
                sawCall = true
                XCTAssertEqual(t.kind, .edit)
                XCTAssertEqual(t.diffs.first?.path, dir + "/a.php")
                XCTAssertEqual(t.diffs.first?.newText, "<?php echo 1;")
                XCTAssertNil(t.diffs.first?.oldText)
                XCTAssertEqual(t.locations.first?.line, 1)
            }
            if case .toolCallUpdate(let id, let patch) = u, id == "t1", patch["status"] as? String == "completed" { sawDone = true }
        }
        XCTAssertTrue(sawCall && sawDone)
    }

    func testPermissionRoundTrip() async throws {
        let dir = try tempDir()
        let client = ACPClient(profile: try profile("permission"), cwd: dir)
        let seen = ReqBox()
        client.onPermission = { r in seen.set(r); return r.options.first { $0.kind == "allow_once" }?.id }
        defer { client.stop() }
        let stop = try await withTimeout(10) {
            try await client.start(); _ = try await client.newSession()
            return try await client.prompt([.text("go")])
        }
        XCTAssertEqual(stop, .end_turn)
        let req = seen.get()
        XCTAssertEqual(req?.options.count, 2)
        XCTAssertEqual(req?.toolCall.title, "Write approved.txt")
        XCTAssertEqual(try String(contentsOfFile: dir + "/approved.txt"), "ok")
    }

    func testPermissionCancelled() async throws {
        let dir = try tempDir()
        let client = ACPClient(profile: try profile("permission"), cwd: dir)
        let rec = Recorder()
        client.onUpdate = { rec.add($0) }
        client.onPermission = { _ in nil }
        defer { client.stop() }
        let stop = try await withTimeout(10) {
            try await client.start(); _ = try await client.newSession()
            return try await client.prompt([.text("go")])
        }
        XCTAssertEqual(stop, .cancelled)
        XCTAssertTrue(rec.updates.contains { if case .agentMessage("cancelled") = $0 { return true }; return false })
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/approved.txt"))
    }

    func testRejectsPathOutsideWorktree() async throws {
        let parent = try tempDir()
        let dir = parent + "/wt"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let client = ACPClient(profile: try profile("escape"), cwd: dir)
        let rec = Recorder()
        client.onUpdate = { rec.add($0) }
        defer { client.stop() }
        _ = try await withTimeout(10) {
            try await client.start(); _ = try await client.newSession()
            return try await client.prompt([.text("go")])
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: parent + "/outside.txt"))
        XCTAssertTrue(rec.updates.contains { if case .agentMessage("error: path outside session worktree") = $0 { return true }; return false })
    }

    func testInitializeTimeout() async throws {
        let client = ACPClient(profile: try profile("silent"), cwd: try tempDir())
        XCTAssertEqual(client.initializeTimeout, 15, "an agent gets 15 s to answer initialize")
        client.initializeTimeout = 0.5   // the wait itself is what is tested, not its length
        let t0 = Date()
        do {
            try await withTimeout(5) { try await client.start() }
            XCTFail("expected timeout")
        } catch let error as JSONRPCError {
            XCTAssertEqual(error.code, -32001, "the client's own timeout, not the test's")
            XCTAssertTrue(error.message.contains("within 0.5 s"), error.message)
        }
        XCTAssertLessThan(Date().timeIntervalSince(t0), 3)
        client.stop()
    }

    func testLoadSession() async throws {
        let dir = try tempDir()
        let client = ACPClient(profile: try profile("load"), cwd: dir)
        let callbacks = expectation(description: "Config callbacks on main")
        callbacks.expectedFulfillmentCount = 1
        client.onConfigOptionsChanged = { _ in
            XCTAssertTrue(Thread.isMainThread)
            callbacks.fulfill()
        }
        let rec = Recorder()
        client.onUpdate = { rec.add($0) }
        defer { client.stop() }
        try await withTimeout(10) {
            try await client.start()
            XCTAssertTrue(client.supportsLoad)
            try await client.loadSession("s1")
        }
        XCTAssertEqual(rec.updates.count, 2)
        await fulfillment(of: [callbacks], timeout: 1)
    }

    func testReadsAndChangesSessionConfigOptions() async throws {
        let client = ACPClient(profile: try profile("config"), cwd: try tempDir())
        let callbacks = expectation(description: "Config callbacks on main")
        callbacks.expectedFulfillmentCount = 2
        client.onConfigOptionsChanged = { _ in
            XCTAssertTrue(Thread.isMainThread)
            callbacks.fulfill()
        }
        defer { client.stop() }
        try await withTimeout(10) {
            try await client.start()
            _ = try await client.newSession()
        }

        XCTAssertEqual(client.configOptions.first?.id, "model")
        XCTAssertEqual(client.configOptions.first?.category, "model")
        XCTAssertEqual(client.configOptions.first?.currentValue, "model-b")
        XCTAssertEqual(client.configOptions.first?.options.map(\.value), ["model-a", "model-b"])
        XCTAssertEqual(client.configOptions.last?.category, "thought_level")

        try await client.setConfigOption(id: "model", value: "model-a")
        XCTAssertEqual(client.configOptions.first?.currentValue, "model-a")
        await fulfillment(of: [callbacks], timeout: 1)
    }

    func testStartFailsWhenAgentCrashes() async throws {
        let client = ACPClient(profile: try profile("crash"), cwd: try tempDir())
        defer { client.stop() }
        _ = try? await withTimeout(10) { try await client.start() }  // initialize succeeds then exit
        do {
            _ = try await withTimeout(10) { try await client.newSession() }
            XCTFail("expected failure")
        } catch {}
    }
}
