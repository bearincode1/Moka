import XCTest
import MokaCore
@testable import MokaAgents

/// Turns that break off: tried again, waited for, or failed with what the agent said.
@MainActor
final class TurnFailureTests: XCTestCase {
    private var root = ""
    private var repo = ""
    private var managers: [SessionManager] = []

    override func setUp() async throws {
        root = canonicalPath(NSTemporaryDirectory() + "tf-\(UUID().uuidString)")
        repo = root + "/proj"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        for args in [["init", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@example.com"],
                     ["config", "commit.gpgsign", "false"], ["commit", "--allow-empty", "-m", "init"]] {
            _ = try await Shell.output("git", args, cwd: repo)
        }
    }

    override func tearDown() async throws {
        for m in managers { m.shutdown() }
        managers = []
        try? await Task.sleep(nanoseconds: 200_000_000)
        try? FileManager.default.removeItem(atPath: root)
    }

    private var script: String { root + "/script.json" }

    private func manager(_ steps: [[String: Any]]) throws -> SessionManager {
        try JSONSerialization.data(withJSONObject: steps).write(to: URL(fileURLWithPath: script))
        let path = try XCTUnwrap(Bundle.module.path(forResource: "fake_acp_agent", ofType: "py", inDirectory: "Fixtures"))
        let profile = AgentProfile(id: "fake", name: "Fake", icon: "x", command: "/usr/bin/env", args: ["python3", path, "script", script])
        let m = SessionManager(projectRoot: repo, store: SessionStore(directory: URL(fileURLWithPath: root + "/store")),
                               settings: AppSettings(), projectSettings: ProjectSettings(), profiles: [profile])
        m.retryDelays = [0.02, 0.02, 0.02]
        m.limitMargin = 0
        managers.append(m)
        return m
    }

    /// What the agent was sent, in order.
    private var sent: [String] {
        ((try? String(contentsOfFile: script + ".log", encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8), options: .fragmentsAllowed)) as? String
        }
    }

    private func start(_ m: SessionManager, _ prompt: String = "do it", origin: SessionOrigin = .agents) async throws -> UUID {
        try await m.start(title: "T", prompt: prompt, attachments: [], profileID: "fake", isolate: false, origin: origin)
    }

    private func record(_ m: SessionManager, _ id: UUID) -> AgentSessionRecord? { m.sessions.first { $0.id == id } }

    private func waitFor(_ what: String, timeout: Double = 15, _ cond: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { XCTFail("timeout waiting for \(what)"); throw CancellationError() }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func ended(_ m: SessionManager, _ id: UUID) async throws {
        try await waitFor("the turn to end") { record(m, id)?.status.isActive == false }
    }

    private func notes(_ m: SessionManager, _ id: UUID) -> [String] {
        m.transcript(id).items.compactMap { if case .note(_, let t) = $0 { return t } else { return nil } }
    }

    private let overloaded: [String: Any] = ["code": -32603, "message": "Internal error", "data": ["errorKind": "overloaded", "details": "Overloaded"]]

    private func limit(_ reset: Date) -> [String: Any] {
        ["code": -32003, "message": "You've hit your 5-hour limit", "data": ["resetsAt": ISO8601DateFormatter.fractional.string(from: reset)]]
    }

    // MARK: Trying again

    func testAPassingProblemIsTriedAgainWithTheSamePrompt() async throws {
        let m = try manager([["error": overloaded], ["say": "done"]])
        let id = try await start(m)
        try await ended(m, id)
        XCTAssertEqual(record(m, id)?.status, .idle)
        XCTAssertEqual(sent, ["do it", "do it"], "the agent had not begun")
        XCTAssertEqual(notes(m, id), ["Overloaded. Trying again (1 of 3)."])
        XCTAssertNil(m.lastError(id))
        XCTAssertEqual(m.agentReplies(id), ["done"])
    }

    func testAnAgentThatHadBegunIsToldToGoOn() async throws {
        let m = try manager([["say": "Editing…", "error": overloaded], ["say": "done"]])
        let id = try await start(m)
        try await ended(m, id)
        XCTAssertEqual(sent.count, 2)
        XCTAssertTrue(sent.last?.contains("Go on from where you were") == true, "\(sent)")
        XCTAssertTrue(sent.last?.contains("Overloaded") == true)
        XCTAssertEqual(m.agentReplies(id), ["Editing…", "done"])
    }

    func testAProblemThatStaysFailsTheSession() async throws {
        let m = try manager([["error": overloaded]])
        let id = try await start(m)
        try await ended(m, id)
        XCTAssertEqual(record(m, id)?.status, .failed)
        XCTAssertEqual(sent.count, 4)
        XCTAssertEqual(m.lastError(id), "Overloaded")
    }

    func testAnErrorWithoutAReasonIsTriedOnce() async throws {
        let m = try manager([["say": "x", "error": ["code": -32603, "message": "Internal error"]]])
        let id = try await start(m)
        try await ended(m, id)
        XCTAssertEqual(record(m, id)?.status, .failed)
        XCTAssertEqual(sent.count, 2)
    }

    func testAnErrorThatSaysWhyIsNotTriedAgain() async throws {
        let m = try manager([["error": ["code": -32602, "message": "Unknown model x"]]])
        let id = try await start(m)
        try await ended(m, id)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(m.lastError(id), "Unknown model x")
        XCTAssertTrue(notes(m, id).isEmpty)
    }

    func testStoppingWhileATurnWaitsToBeTriedAgain() async throws {
        for stop in [true, false] {
            let m = try manager([["error": overloaded]])
            m.retryDelays = [30]
            let id = try await start(m)
            try await waitFor("the note") { !notes(m, id).isEmpty }
            if stop { m.stop(id) } else { m.cancel(id) }
            try await ended(m, id)
            XCTAssertEqual(record(m, id)?.status, .idle)
            XCTAssertEqual(m.turnEnd(id), .cancelled)
        }
    }

    // MARK: Usage limits

    func testAWorkflowStepWaitsForTheLimitToReset() async throws {
        // Far enough off that a busy Mac has the agent running before it.
        let m = try manager([["say": "Editing…", "error": limit(Date().addingTimeInterval(6))], ["say": "done"]])
        let id = try await start(m, origin: .workflow)
        try await waitFor("the wait") { record(m, id)?.waitsUntil != nil }
        let waiting = try XCTUnwrap(record(m, id))
        XCTAssertEqual(waiting.status, .starting, "its run goes on waiting for it")
        XCTAssertTrue(SessionFormat.displayStatus(waiting).hasPrefix("Waits until "))
        XCTAssertEqual(notes(m, id).first, "You've hit your 5-hour limit.")
        XCTAssertEqual(m.queuedCount(id), 0)
        try await ended(m, id)
        XCTAssertEqual(record(m, id)?.status, .idle)
        XCTAssertNil(record(m, id)?.waitsUntil)
        XCTAssertEqual(sent.count, 2)
        XCTAssertTrue(sent[1].contains("The usage limit that cut off your last turn has reset."))
        XCTAssertEqual(m.agentReplies(id), ["Editing…", "done"])
    }

    func testAStepTheAgentHadNotBegunIsSentAgainAfterTheLimit() async throws {
        let m = try manager([["error": limit(Date().addingTimeInterval(0.3))], ["say": "done"]])
        let id = try await start(m, origin: .workflow)
        try await waitFor("the end") { record(m, id)?.status == .idle }
        XCTAssertEqual(sent, ["do it", "do it"])
    }

    func testStoppingCallsTheWaitOff() async throws {
        let m = try manager([["error": limit(Date().addingTimeInterval(3600))], ["say": "done"]])
        let id = try await start(m, origin: .workflow)
        try await waitFor("the wait") { record(m, id)?.waitsUntil != nil }
        m.stop(id)
        XCTAssertEqual(record(m, id)?.status, .idle)
        XCTAssertNil(record(m, id)?.waitsUntil)
        XCTAssertEqual(m.turnEnd(id), .cancelled)
    }

    func testALimitThatResetsMuchLaterFailsTheStep() async throws {
        let m = try manager([["error": limit(Date().addingTimeInterval(3 * 86400))]])
        let id = try await start(m, origin: .workflow)
        try await ended(m, id)
        XCTAssertEqual(record(m, id)?.status, .failed)
        XCTAssertEqual(m.lastError(id), "You've hit your 5-hour limit")
    }

    func testTheUserDecidesWhetherASessionGoesOnAfterTheLimit() async throws {
        let m = try manager([["say": "Editing…", "error": limit(Date().addingTimeInterval(1))], ["say": "done"]])
        let id = try await start(m)
        try await ended(m, id)
        XCTAssertEqual(record(m, id)?.status, .failed)
        XCTAssertNotNil(record(m, id)?.limitResetsAt)
        try await waitFor("the turn to be over") { m.turnsEnded[id] == 1 }
        m.goOnAfterLimit(id)
        XCTAssertEqual(record(m, id)?.status, .starting)
        try await waitFor("the end") { record(m, id)?.status == .idle }
        XCTAssertNil(record(m, id)?.limitResetsAt)
        XCTAssertEqual(sent.count, 2)
    }

    /// The project's instructions go with the prompt the limit held up, once.
    func testAHeldUpPromptKeepsItsInstructions() async throws {
        try "Use tabs.".write(toFile: repo + "/AGENTS.md", atomically: true, encoding: .utf8)
        for args in [["add", "-A"], ["commit", "-m", "rules"]] { _ = try await Shell.output("git", args, cwd: repo) }
        let m = try manager([["error": limit(Date().addingTimeInterval(0.5))], ["say": "done"]])
        let id = try await start(m)
        try await ended(m, id)
        try await waitFor("the turn to be over") { m.turnsEnded[id] == 1 }
        m.goOnAfterLimit(id)
        try await waitFor("the end") { sent.count == 2 && record(m, id)?.status == .idle }
        XCTAssertTrue(sent.allSatisfy { $0.contains("Use tabs.") && $0.hasSuffix("do it") }, "\(sent)")
        XCTAssertEqual(record(m, id)?.instructionsPending, false)
    }

    // MARK: How a turn ended

    func testACutOffTurnSaysSo() async throws {
        let m = try manager([["say": "half", "stop": "max_tokens"]])
        let id = try await start(m)
        try await ended(m, id)
        XCTAssertEqual(notes(m, id), ["The agent reached its limit for one turn before it finished. Tell it to go on."])
    }

    func testTheTokensOfEachTurnAreCounted() async throws {
        let usage = ["inputTokens": 100, "outputTokens": 20, "cachedReadTokens": 800, "cachedWriteTokens": 50, "totalTokens": 970]
        let m = try manager([["say": "a", "usage": usage]])
        let id = try await start(m)
        try await ended(m, id)
        XCTAssertEqual(m.tokenUsage(id), TokenUsage(input: 950, output: 20, cachedInput: 800))
        await m.send(id, prompt: "more", attachments: [])
        try await waitFor("the second turn") { sent.count == 2 && record(m, id)?.status == .idle }
        XCTAssertEqual(m.tokenUsage(id), TokenUsage(input: 1900, output: 40, cachedInput: 1600))
        XCTAssertEqual(m.turnUsage(id), TokenUsage(input: 950, output: 20, cachedInput: 800))
    }

    // MARK: Letting go of the agent

    func testADisconnectedSessionKeepsItsChoicesAndGoesOn() async throws {
        let m = try manager([["say": "a"]])
        let id = try await start(m)
        try await ended(m, id)
        try await waitFor("the turn to be over") { m.isLive(id) && m.turnsEnded[id] == 1 }
        await m.setConfigOption(id, configID: "model", value: "model-a")
        m.disconnect(id)
        XCTAssertFalse(m.isLive(id))
        XCTAssertEqual(m.configOptions(id).first?.currentValue, "model-a", "the picker still shows it")
        await m.send(id, prompt: "again", attachments: [])
        try await waitFor("the second turn") { sent.last == "again" && record(m, id)?.status == .idle }
        XCTAssertEqual(sent, ["do it", "set model model-a", "set model model-a", "again"], "the new process gets the choice back")
        XCTAssertEqual(m.configOptions(id).first?.currentValue, "model-a")
    }

    func testAWorkingSessionIsNotDisconnected() async throws {
        let m = try manager([["error": overloaded], ["say": "x"]])
        m.retryDelays = [0.5]
        let id = try await start(m)
        try await waitFor("the note") { !notes(m, id).isEmpty }
        m.disconnect(id)
        XCTAssertTrue(m.isLive(id))
        try await ended(m, id)
    }

    // MARK: Handing over

    func testTheSummaryKeepsTheTaskAndStaysShort() async throws {
        let m = try manager([["say": "a"]])
        let id = try await start(m, "Build the importer")
        try await ended(m, id)
        for i in 0..<200 {
            m.record(id, .user(text: "message \(i) " + String(repeating: "x", count: 5000), attachments: []))
        }
        let text = m.summary(id)
        XCTAssertTrue(text.contains("The task, in the user's words:\nBuild the importer"))
        XCTAssertTrue(text.contains("message 199"))
        XCTAssertFalse(text.contains("message 150 "))
        XCTAssertLessThan(text.count, 20_000)
    }
}

private extension ISO8601DateFormatter {
    static var fractional: ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }
}
