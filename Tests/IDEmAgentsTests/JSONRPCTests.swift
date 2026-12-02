import XCTest
@testable import IDEmAgents

final class JSONRPCTests: XCTestCase {
    private func fixturePath() throws -> String {
        try XCTUnwrap(Bundle.module.path(forResource: "fake_acp_agent", ofType: "py", inDirectory: "Fixtures"))
    }

    private func connect(_ scenario: String, cwd: String = NSTemporaryDirectory()) throws -> JSONRPCConnection {
        try JSONRPCConnection(executable: "/usr/bin/env", args: ["python3", try fixturePath(), scenario], cwd: cwd, env: [:])
    }

    private func tempDir() throws -> String {
        let d = NSTemporaryDirectory() + "jsonrpc-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
        return (d as NSString).resolvingSymlinksInPath
    }

    func testRequestResponse() async throws {
        let c = try connect("basic")
        defer { c.terminate() }
        let r = try await c.request("initialize", ["protocolVersion": 1]) as? [String: Any]
        XCTAssertEqual(r?["protocolVersion"] as? Int, 1)
    }

    func testNotificationsDelivered() async throws {
        let dir = try tempDir()
        let c = try connect("basic", cwd: dir)
        defer { c.terminate() }
        let lock = NSLock()
        var updates: [String] = []
        c.onNotification = { method, params in
            guard method == "session/update", let u = params["update"] as? [String: Any],
                  let k = u["sessionUpdate"] as? String else { return }
            withLock(lock) { updates.append(k) }
        }
        _ = try await c.request("initialize", ["protocolVersion": 1])
        _ = try await c.request("session/new", ["cwd": dir, "mcpServers": []])
        let r = try await c.request("session/prompt", ["sessionId": "s1", "prompt": []]) as? [String: Any]
        XCTAssertEqual(r?["stopReason"] as? String, "end_turn")
        // Notifications are delivered in order before the response is processed.
        let got = withLock(lock) { updates }
        XCTAssertEqual(got.filter { $0 == "agent_message_chunk" }.count, 3)
        XCTAssertTrue(got.contains("tool_call"))
        XCTAssertTrue(got.contains("tool_call_update"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir + "/a.php"))
    }

    func testServerToClientRequest() async throws {
        let dir = try tempDir()
        let c = try connect("permission", cwd: dir)
        defer { c.terminate() }
        let lock = NSLock()
        var methods: [String] = []
        c.onRequest = { method, params in
            withLock(lock) { methods.append(method) }
            if method == "session/request_permission" { return .success(["outcome": ["outcome": "selected", "optionId": "allow"]]) }
            if method == "fs/write_text_file", let p = params["path"] as? String, let t = params["content"] as? String {
                try? t.write(toFile: p, atomically: true, encoding: .utf8)
                return .success([String: Any]())
            }
            return .failure(JSONRPCError(code: -32601, message: "nope"))
        }
        _ = try await c.request("initialize", ["protocolVersion": 1])
        _ = try await c.request("session/new", ["cwd": dir, "mcpServers": []])
        let r = try await c.request("session/prompt", ["sessionId": "s1", "prompt": []]) as? [String: Any]
        XCTAssertEqual(r?["stopReason"] as? String, "end_turn")
        XCTAssertEqual(withLock(lock) { methods }, ["session/request_permission", "fs/write_text_file"])
        XCTAssertEqual(try String(contentsOfFile: dir + "/approved.txt"), "ok")
    }

    func testPermissionCancelled() async throws {
        let dir = try tempDir()
        let c = try connect("permission", cwd: dir)
        defer { c.terminate() }
        c.onRequest = { _, _ in .success(["outcome": ["outcome": "cancelled"]]) }
        _ = try await c.request("initialize", ["protocolVersion": 1])
        _ = try await c.request("session/new", ["cwd": dir, "mcpServers": []])
        let r = try await c.request("session/prompt", ["sessionId": "s1", "prompt": []]) as? [String: Any]
        XCTAssertEqual(r?["stopReason"] as? String, "cancelled")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/approved.txt"))
    }

    func testExitFailsPending() async throws {
        let c = try connect("crash")
        let exited = expectation(description: "exit")
        let box = Box()
        c.onExit = { code, stderr in box.value = (code, stderr); exited.fulfill() }
        _ = try await c.request("initialize", ["protocolVersion": 1])
        do {
            _ = try await c.request("session/new", ["cwd": "/tmp"])
            XCTFail("expected failure")
        } catch let e as JSONRPCError {
            XCTAssertEqual(e.code, -32000)
            XCTAssertEqual(e.message, "agent exited")
        }
        await fulfillment(of: [exited], timeout: 5)
        XCTAssertEqual(box.value?.0, 3)
        XCTAssertTrue(box.value?.1.contains("boom") ?? false)
    }

    func testWritesAfterExitAreSafe() async throws {
        let c = try connect("crash")
        let exited = expectation(description: "exit")
        c.onExit = { _, _ in exited.fulfill() }
        _ = try await c.request("initialize", ["protocolVersion": 1])
        await fulfillment(of: [exited], timeout: 5)
        c.notify("session/cancel", ["sessionId": "s1"])
        do {
            _ = try await c.request("session/new", ["cwd": "/tmp"])
            XCTFail("expected failure")
        } catch let e as JSONRPCError { XCTAssertEqual(e.code, -32000) }
    }

    func testInvalidParamsThrowsAndConnectionSurvives() async throws {
        let c = try connect("basic")
        defer { c.terminate() }
        do {
            _ = try await c.request("x", ["d": Date()])
            XCTFail("expected failure")
        } catch let e as JSONRPCError { XCTAssertEqual(e.code, -32602) }
        let r = try await c.request("initialize", ["protocolVersion": 1]) as? [String: Any]
        XCTAssertEqual(r?["protocolVersion"] as? Int, 1)
    }

    func testFloodDelivered() async throws {
        let c = try connect("flood")
        defer { c.terminate() }
        let lock = NSLock()
        var n = 0
        c.onNotification = { _, _ in withLock(lock) { n += 1 } }
        _ = try await c.request("initialize", ["protocolVersion": 1])
        _ = try await c.request("session/new", ["cwd": "/tmp"])
        _ = try await c.request("session/prompt", ["sessionId": "s1", "prompt": []])
        let count = withLock(lock) { n }
        XCTAssertEqual(count, 5000)
    }

    func testEscapeReportsError() async throws {
        let dir = try tempDir()
        let c = try connect("escape", cwd: dir)
        defer { c.terminate() }
        let lock = NSLock()
        var texts: [String] = []
        c.onNotification = { _, p in
            if let u = p["update"] as? [String: Any], let t = (u["content"] as? [String: Any])?["text"] as? String {
                withLock(lock) { texts.append(t) }
            }
        }
        c.onRequest = { _, _ in .failure(JSONRPCError(code: -32602, message: "outside project")) }
        _ = try await c.request("initialize", ["protocolVersion": 1])
        _ = try await c.request("session/new", ["cwd": dir])
        _ = try await c.request("session/prompt", ["sessionId": "s1", "prompt": []])
        let got = withLock(lock) { texts }
        XCTAssertEqual(got, ["error: outside project"])
    }

    func testLoadReplays() async throws {
        let c = try connect("load")
        defer { c.terminate() }
        let lock = NSLock()
        var n = 0
        c.onNotification = { _, _ in withLock(lock) { n += 1 } }
        let r = try await c.request("initialize", ["protocolVersion": 1]) as? [String: Any]
        XCTAssertEqual((r?["agentCapabilities"] as? [String: Any])?["loadSession"] as? Bool, true)
        _ = try await c.request("session/load", ["sessionId": "s1", "cwd": "/tmp"])
        let count = withLock(lock) { n }
        XCTAssertEqual(count, 2)
    }
}

private func withLock<R>(_ l: NSLock, _ f: () -> R) -> R { l.lock(); defer { l.unlock() }; return f() }

private final class Box: @unchecked Sendable { var value: (Int32, String)? }

final class JSONRPCGrandchildTests: XCTestCase {
    func testExitReportedWhenGrandchildHoldsStdout() async throws {
        let c = try JSONRPCConnection(executable: "/bin/sh", args: ["-c", "sleep 30 & exit 0"],
                                      cwd: NSTemporaryDirectory(), env: [:])
        let exited = expectation(description: "exit")
        c.onExit = { _, _ in exited.fulfill() }
        await fulfillment(of: [exited], timeout: 3)
        do {
            _ = try await c.request("x", [:])
            XCTFail("expected failure")
        } catch let e as JSONRPCError { XCTAssertEqual(e.code, -32000) }
        c.terminate()
    }

    func testTerminateKillsDescendants() async throws {
        let c = try JSONRPCConnection(executable: "/bin/sh", args: ["-c", "sleep 31 & sleep 31"],
                                      cwd: NSTemporaryDirectory(), env: [:])
        try await Task.sleep(nanoseconds: 500_000_000)
        func alive() -> Bool {
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
            p.arguments = ["-f", "sleep 31"]; p.standardOutput = FileHandle.nullDevice
            try? p.run(); p.waitUntilExit(); return p.terminationStatus == 0
        }
        XCTAssertTrue(alive())
        c.terminate()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertFalse(alive())
    }
}
