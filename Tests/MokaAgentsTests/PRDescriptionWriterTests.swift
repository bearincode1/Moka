import Foundation
import XCTest
import MokaCore
@testable import MokaAgents

/// A writer agent with a canned reply, an optional delay, or an error.
final class FakeWriterAgent: PRWriterAgent, @unchecked Sendable {
    private let lock = NSLock()
    let reply: String
    let delay: TimeInterval
    let error: Error?
    private var _prompts: [String] = []
    private var _stopped = 0
    var prompts: [String] { lock.withLock { _prompts } }
    var stopped: Int { lock.withLock { _stopped } }

    init(reply: String = "", delay: TimeInterval = 0, error: Error? = nil) {
        self.reply = reply; self.delay = delay; self.error = error
    }

    func ask(_ prompt: String, cwd: String) async throws -> String {
        lock.withLock { _prompts.append(prompt) }
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        if let error { throw error }
        return reply
    }

    func stop() { lock.withLock { _stopped += 1 } }
}

final class PRDescriptionWriterTests: XCTestCase {
    private var dir = ""

    override func setUp() {
        dir = NSTemporaryDirectory() + "prwriter-" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir + "/.github", withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: dir) }

    private let context = PRContext(request: "Add coupons", agentName: "Claude")

    func testAgentReplyBecomesDraft() async throws {
        try "## Checklist\n- [ ] Tests".write(toFile: dir + "/.github/pull_request_template.md", atomically: true, encoding: .utf8)
        let agent = FakeWriterAgent(reply: "TITLE: Add coupon codes\n---\n## Summary\nCoupons.")
        let d = await PRDescriptionWriter.write(context, worktree: dir, fallbackTitle: "Session", agent: agent)
        XCTAssertEqual(d.title, "Add coupon codes")
        XCTAssertEqual(d.body, "## Summary\nCoupons.\n\n" + PRDescription.signature("Claude"))
        XCTAssertNil(d.note)
        XCTAssertTrue(agent.prompts.first?.contains("- [ ] Tests") == true, "the template goes to the agent")
    }

    func testTimeoutFallsBack() async throws {
        let agent = FakeWriterAgent(reply: "TITLE: late\n---\nx", delay: 5)
        let d = await PRDescriptionWriter.write(context, worktree: dir, fallbackTitle: "Session", agent: agent, timeout: 0.2)
        XCTAssertEqual(d.title, "Session")
        XCTAssertEqual(d.body, PRDescription.fallback(context, template: nil, title: "Session"))
        XCTAssertEqual(d.note, "Written without an agent: the agent took longer than 0.2 s.")
        XCTAssertGreaterThanOrEqual(agent.stopped, 1)
    }

    func testErrorAndNoAgentFallBack() async throws {
        struct Boom: LocalizedError { var errorDescription: String? { "boom" } }
        let failed = await PRDescriptionWriter.write(context, worktree: dir, fallbackTitle: "S", agent: FakeWriterAgent(error: Boom()))
        XCTAssertEqual(failed.note, "Written without an agent: boom")
        let none = await PRDescriptionWriter.write(context, worktree: dir, fallbackTitle: "S", agent: nil)
        XCTAssertEqual(none.note, "Written without an agent: no agent is set up.")
        XCTAssertEqual(none.title, "S")
        let empty = await PRDescriptionWriter.write(context, worktree: dir, fallbackTitle: "S", agent: FakeWriterAgent(reply: "  "))
        XCTAssertEqual(empty.note, "Written without an agent: the agent's reply was empty.")
    }

    func testACPAgentRunsReadOnly() async throws {
        let path = try XCTUnwrap(Bundle.module.path(forResource: "fake_acp_agent", ofType: "py", inDirectory: "Fixtures"))
        let profile = AgentProfile(id: "fake", name: "Fake", icon: "x", command: "/usr/bin/env", args: ["python3", path, "echo"])
        XCTAssertTrue(ACPPRWriterAgent.makeClient(profile: profile, cwd: dir).readOnly)
        let agent = ACPPRWriterAgent(profile: profile, model: nil)
        let reply = try await agent.ask("TITLE: Echoed\n---\nbody", cwd: dir)
        XCTAssertTrue(reply.contains("TITLE: Echoed"), reply)
        agent.stop()
    }
}
