import XCTest
import IDEmCore
@testable import IDEmAgents

/// Read-only mode used by AI code review: no writes advertised or served, permissions answered by tool kind.
final class ReadOnlyTests: XCTestCase {
    private var dir = ""

    override func setUp() {
        super.setUp()
        dir = NSTemporaryDirectory() + "readonly-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: dir)
        super.tearDown()
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var value = ""
        func append(_ s: String) { lock.lock(); value += s; lock.unlock() }
        var text: String { lock.lock(); defer { lock.unlock() }; return value }
    }

    private func client(_ scenario: String, into box: Box) throws -> ACPClient {
        let path = try XCTUnwrap(Bundle.module.path(forResource: "fake_acp_agent", ofType: "py", inDirectory: "Fixtures"))
        let profile = AgentProfile(id: "fake", name: "Fake", icon: "x", command: "/usr/bin/env",
                                   args: ["python3", path, scenario])
        let c = ACPClient(profile: profile, cwd: dir)
        c.readOnly = true
        c.onUpdate = { update in
            if case .agentMessage(let text) = update { box.append(text) }
        }
        return c
    }

    func testWriteIsRefused() async throws {
        let box = Box()
        let c = try client("readonly-write", into: box)
        try await c.start()
        _ = try await c.newSession()
        _ = try await c.prompt([.text("go")])
        c.stop()
        XCTAssertTrue(box.text.contains("write refused: read-only review session"), box.text)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/written.txt"))
    }

    func testPermissionsAreAnsweredByToolKind() async throws {
        let box = Box()
        let c = try client("readonly-permission", into: box)
        try await c.start()
        _ = try await c.newSession()
        _ = try await c.prompt([.text("go")])
        c.stop()
        XCTAssertTrue(box.text.contains("edit reject"), box.text)
        XCTAssertTrue(box.text.contains("read allow"), box.text)
    }

    /// Codex asks to approve each MCP tool call by its id alone; IDEm approves those to its own review server only.
    func testMCPCallsAreApprovedOnlyForApprovedServers() async throws {
        for (approved, expected) in [(Set(["idem-review"]), "m1 allow_once;m2 cancel;x1 cancel;"),
                                     (Set<String>(), "m1 cancel;m2 cancel;x1 cancel;")] {
            let box = Box()
            let c = try client("readonly-mcp", into: box)
            c.approvedMCPServers = approved
            try await c.start()
            _ = try await c.newSession()
            _ = try await c.prompt([.text("go")])
            c.stop()
            XCTAssertEqual(box.text, expected, "\(approved)")
        }
    }

    func testAutoAnswerPolicy() {
        func optionID(kind: ToolKind, options: [PermissionOption]) -> String? {
            let request = PermissionRequest(toolCall: ToolCallInfo(id: "t", title: "T", kind: kind), options: options)
            guard case .success(let payload) = ACPClient.autoAnswer(request),
                  let outcome = (payload as? [String: Any])?["outcome"] as? [String: Any] else { return nil }
            return outcome["optionId"] as? String
        }
        let options = [PermissionOption(id: "allow", name: "Allow once", kind: "allow_once"),
                       PermissionOption(id: "always", name: "Always", kind: "allow_always"),
                       PermissionOption(id: "reject", name: "Reject", kind: "reject_once")]
        for kind in [ToolKind.read, .search, .think] {
            XCTAssertEqual(optionID(kind: kind, options: options), "allow", "\(kind)")
        }
        for kind in [ToolKind.fetch, .edit, .delete, .move, .execute, .switch_mode, .other] {
            XCTAssertEqual(optionID(kind: kind, options: options), "reject", "\(kind)")
        }
    }

    func testAutoAnswerCancelsWhenNoMatchingOption() {
        let request = PermissionRequest(toolCall: ToolCallInfo(id: "t", title: "T", kind: .edit),
                                         options: [PermissionOption(id: "allow", name: "Allow", kind: "allow_once")])
        guard case .success(let payload) = ACPClient.autoAnswer(request),
              let outcome = (payload as? [String: Any])?["outcome"] as? [String: Any] else {
            return XCTFail("expected a success payload")
        }
        XCTAssertEqual(outcome["outcome"] as? String, "cancelled")
        XCTAssertNil(outcome["optionId"])
    }

    func testWritesStillWorkWhenNotReadOnly() async throws {
        let path = try XCTUnwrap(Bundle.module.path(forResource: "fake_acp_agent", ofType: "py", inDirectory: "Fixtures"))
        let box = Box()
        let c = ACPClient(profile: AgentProfile(id: "fake", name: "Fake", icon: "x", command: "/usr/bin/env",
                                                args: ["python3", path, "basic"]),
                          cwd: dir)
        c.onUpdate = { update in
            if case .agentMessage(let text) = update { box.append(text) }
        }
        try await c.start()
        _ = try await c.newSession()
        _ = try await c.prompt([.text("go")])
        c.stop()
        XCTAssertTrue(box.text.contains("fake agent"), box.text)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir + "/a.php"))
    }
}

final class ReadOnlyModeTests: XCTestCase {
    func testPermissiveModesAreRecognised() {
        for m in ["bypassPermissions", "acceptEdits", "Full Access", "auto", "Don't ask (dontAsk)"] {
            XCTAssertTrue(SessionManager.isPermissiveMode(m), m)
        }
        for m in ["default", "plan", "Ask before edits", "read-only"] {
            XCTAssertFalse(SessionManager.isPermissiveMode(m), m)
        }
    }
}
