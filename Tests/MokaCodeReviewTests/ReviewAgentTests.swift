import XCTest
import MokaAgents
import MokaCore
@testable import MokaCodeReview

/// The ACP glue: the review agent must advertise no writes, refuse them, and hand back the agent's text.
final class ReviewAgentTests: XCTestCase {
    private var dir = ""

    override func setUp() {
        super.setUp()
        dir = NSTemporaryDirectory() + "review-agent-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: dir)
        super.tearDown()
    }

    private func agent(_ scenario: String, timeout: TimeInterval = 30, model: String? = nil,
                       record: String? = nil) throws -> ACPReviewAgent {
        let path = try XCTUnwrap(Bundle.module.path(forResource: "fake_review_agent", ofType: "py", inDirectory: "Fixtures"))
        return ACPReviewAgent(profile: AgentProfile(id: "fake", name: "Fake", icon: "x", command: "/usr/bin/env",
                                                     args: ["python3", path, scenario] + (record.map { [$0] } ?? [])),
                              timeout: timeout, model: model)
    }

    private func recorded(_ path: String) throws -> [(method: String, params: [String: Any])] {
        guard FileManager.default.fileExists(atPath: path) else { return [] }
        return try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").map { line in
            let o = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] ?? [:]
            return (o["method"] as? String ?? "", o["params"] as? [String: Any] ?? [:])
        }
    }

    func testReviewSessionAttachesTheToolServer() async throws {
        let rec = dir + "/record.jsonl"
        let spec = ReviewToolsSpec(command: "/A/Moka", args: ["--review-tools", dir, "--log", dir + "/log"],
                                   logURL: URL(fileURLWithPath: dir + "/log"))
        let session = try await agent("review", record: rec).open(cwd: dir, tools: spec) { _ in }
        session.close()
        let new = try XCTUnwrap(try recorded(rec).first { $0.method == "session/new" })
        let servers = new.params["mcpServers"] as? [[String: Any]] ?? []
        XCTAssertEqual(servers.count, 1)
        XCTAssertEqual(servers.first?["name"] as? String, "moka-review")
        XCTAssertEqual(servers.first?["command"] as? String, "/A/Moka")
        XCTAssertEqual(servers.first?["args"] as? [String], ["--review-tools", dir, "--log", dir + "/log"])
    }

    /// Agents that ask to approve each MCP call (Codex) get Moka's own review tools approved, and only when attached.
    func testReviewSessionApprovesItsOwnToolServer() async throws {
        let spec = ReviewToolsSpec(command: "/A/Moka", args: [], logURL: URL(fileURLWithPath: dir + "/log"))
        for (tools, expected) in [(spec as ReviewToolsSpec?, "allow_once"), (nil, "cancel")] {
            let rec = dir + "/approval-\(expected).jsonl"
            let session = try await agent("mcp-approval", record: rec).open(cwd: dir, tools: tools) { _ in }
            _ = try await session.ask("review")
            session.close()
            let answers = try recorded(rec).filter { $0.method == "permission" }.map { $0.params["answer"] as? String }
            XCTAssertEqual(answers, [expected])
        }
    }

    func testReviewSessionPicksReadOnlyMode() async throws {
        let ro = dir + "/ro.jsonl"
        try await agent("modes-ro", record: ro).open(cwd: dir, tools: nil) { _ in }.close()
        XCTAssertEqual(try recorded(ro).filter { $0.method == "session/set_mode" }.map { $0.params["modeId"] as? String },
                       ["read-only"])
        let plan = dir + "/plan.jsonl"
        try await agent("modes-plan", record: plan).open(cwd: dir, tools: nil) { _ in }.close()
        XCTAssertTrue(try recorded(plan).filter { $0.method == "session/set_mode" }.isEmpty, "plan is not a read-only mode")
    }

    func testAcpSessionCountsTheAgentsOwnReads() async throws {
        let session = try await agent("reads").open(cwd: dir, tools: nil) { _ in }
        defer { session.close() }
        _ = try await session.ask("review this change")
        let reads = await session.observedReads
        XCTAssertEqual(reads, 2, "one read and one search, each call counted once; edits and Moka's own tools are not")
    }

    func testAdvertisesNoWritesAndReturnsTheReply() async throws {
        let session = try await agent("review").open(cwd: dir, tools: nil) { _ in }
        defer { session.close() }
        let text = try await session.ask("review this change")
        XCTAssertTrue(text.contains("\"writeTextFile\": false"), text)
        XCTAssertTrue(text.contains("\"readTextFile\": true"), text)
        let reply = try ReviewContract.decode(text)
        XCTAssertEqual(reply.summary.verdict, .clear)
        XCTAssertEqual(reply.risk, 0)
    }

    func testAcpSessionReportsWhatTheAgentSpentOnEveryPrompt() async throws {
        let session = try await agent("review").open(cwd: dir, tools: nil) { _ in }
        defer { session.close() }
        _ = try await session.ask("review this change")
        let first = await session.usage
        XCTAssertEqual(first, TokenUsage(input: 500, output: 50, cachedInput: 0), "the cumulative snapshot, counted once")
        _ = try await session.ask("review it again")
        let second = await session.usage
        XCTAssertEqual(second, TokenUsage(input: 1000, output: 100, cachedInput: 0))
    }

    func testChosenModelIsSelectedWhenTheAgentAdvertisesIt() async throws {
        let session = try await agent("models", model: "model-a").open(cwd: dir, tools: nil) { _ in }
        defer { session.close() }
        let text = try await session.ask("review this change")
        XCTAssertTrue(text.contains("model model-a"), text)
        let model = await session.model
        XCTAssertEqual(model, "model-a")
    }

    func testUnknownModelKeepsTheAgentDefault() async throws {
        let session = try await agent("models", model: "nope").open(cwd: dir, tools: nil) { _ in }
        defer { session.close() }
        let text = try await session.ask("review this change")
        XCTAssertTrue(text.contains("model model-b"), text)
        let model = await session.model
        XCTAssertEqual(model, "model-b")
    }

    func testWritesAreRefused() async throws {
        let session = try await agent("write").open(cwd: dir, tools: nil) { _ in }
        defer { session.close() }
        let text = try await session.ask("review this change")
        XCTAssertTrue(text.contains("write refused"), text)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/written.txt"))
    }

    /// The files a review leaves out are not served to the agent either.
    func testLeftOutFilesAreNotServedToTheAgent() async throws {
        try "SECRET=hunter2".write(toFile: dir + "/.env", atomically: true, encoding: .utf8)
        try "plain".write(toFile: dir + "/a.txt", atomically: true, encoding: .utf8)
        let session = try await agent("read-files").open(cwd: dir, tools: nil, excluding: CopiedFileSet(paths: [".env"], patterns: [])) { _ in }
        defer { session.close() }
        let text = try await session.ask("review this change")
        XCTAssertFalse(text.contains("hunter2"), text)
        XCTAssertTrue(text.contains("<a.txt: plain>"), text)
    }

    func testTimeoutStopsTheAgent() async throws {
        // The "silent" scenario answers initialize and session/new but never the prompt.
        let session = try await agent("silent", timeout: 0.3).open(cwd: dir, tools: nil) { _ in }
        defer { session.close() }
        do {
            _ = try await session.ask("review this change")
            XCTFail("expected a timeout")
        } catch let error as ReviewAgentError {
            guard case .timedOut = error else { return XCTFail("wrong case \(error)") }
        }
    }

    func testTimeoutHelperResolvesOnce() async throws {
        let value = try await withThrowingTimeout(5) { 42 }
        XCTAssertEqual(value, 42)
        do {
            _ = try await withThrowingTimeout(5) { throw ReviewAgentError.emptyResponse("x") }
            XCTFail("expected the operation's error")
        } catch let error as ReviewAgentError {
            guard case .emptyResponse = error else { return XCTFail("wrong case \(error)") }
        }
    }

    func testTimeoutDoesNotFireAfterTheOperationFinished() async throws {
        let fired = TextBuffer()
        _ = try await withThrowingTimeout(0.2, onTimeout: { fired.append("x") }) { 1 }
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(fired.text, "", "a finished prompt must not stop the shared client later")
    }

    /// An agent that keeps working is not cut off, however long it takes; one that goes silent is.
    func testTimeoutCountsFromTheLastSignOfWork() async throws {
        let clock = ActivityClock()
        let value = try await withThrowingTimeout(0.3, since: { clock.last }) {
            for _ in 0..<8 { try await Task.sleep(nanoseconds: 100_000_000); clock.touch() }
            return 1
        }
        XCTAssertEqual(value, 1)
        do {
            _ = try await withThrowingTimeout(0.2, since: { clock.last }) { try await Task.sleep(nanoseconds: 5_000_000_000) }
            XCTFail("expected a timeout")
        } catch let error as ReviewAgentError {
            guard case .timedOut = error else { return XCTFail("wrong case \(error)") }
        }
    }

    func testAPassingProblemIsAskedAgainInANewSession() async throws {
        let log = TextBuffer()
        let failures = FailureList([JSONRPCError(code: -32603, message: "Internal error", data: ["errorKind": "overloaded"])])
        let conversation = ReviewConversation(retryDelay: 0) { FlakySession(log: log, failures: failures) }
        let answer = try await conversation.reply({ isNew in isNew ? "intro" : "more" }, decode: { ($0, problems: []) })
        XCTAssertEqual(answer, "ok")
        XCTAssertEqual(log.text, "[intro][closed][intro]", "the new session is told what the review is about")

        let wrong = FailureList([JSONRPCError(code: -32602, message: "Unknown model")])
        let other = ReviewConversation(retryDelay: 0) { FlakySession(log: log, failures: wrong) }
        do {
            _ = try await other.reply({ _ in "x" }, decode: { ($0, problems: []) })
            XCTFail("expected the agent's error")
        } catch { XCTAssertEqual(error.localizedDescription, "Unknown model") }
    }

    func testCancellingTheCallerReachesTheOperation() async throws {
        let cancelled = TextBuffer()
        let task = Task {
            try await withThrowingTimeout(30) {
                try await withTaskCancellationHandler {
                    try await Task.sleep(nanoseconds: 20_000_000_000)
                } onCancel: { cancelled.append("x") }
            }
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        _ = try? await task.value
        XCTAssertEqual(cancelled.text, "x")
    }
}

/// Errors a stub session throws, in order, before it answers.
private final class FailureList: @unchecked Sendable {
    private let lock = NSLock()
    private var left: [Error]
    init(_ errors: [Error]) { left = errors }
    func next() -> Error? { lock.withLock { left.isEmpty ? nil : left.removeFirst() } }
}

private struct FlakySession: ReviewAgentSession {
    let log: TextBuffer
    let failures: FailureList
    func ask(_ prompt: String) async throws -> String {
        log.append("[\(prompt)]")
        if let error = failures.next() { throw error }
        return "ok"
    }
    func close() { log.append("[closed]") }
}
