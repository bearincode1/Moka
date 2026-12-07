import Foundation
import IDEmAgents
import IDEmCore

/// Runs the review through Xal's headless mode in plan mode, which withholds every file-modifying tool.
/// Each `ask` is one `xal run`; the answer is Xal's final assistant message.
public struct XalReviewAgent: ReviewAgentRunner {
    public let profile: AgentProfile
    public let timeout: TimeInterval
    public let model: String?

    public init(profile: AgentProfile, timeout: TimeInterval = 600, model: String? = nil) {
        self.profile = profile
        self.timeout = timeout
        self.model = model
    }

    public var attachesTools: Bool { false }

    /// Xal reads the repository with its own plan-mode tools; IDEm's review tools aren't attached.
    public func open(cwd: String, tools: ReviewToolsSpec?,
                     onProgress: @escaping @Sendable (String) -> Void) async throws -> any ReviewAgentSession {
        XalReviewSession(profile: profile, cwd: cwd, model: model, timeout: timeout, onProgress: onProgress)
    }
}

final class XalReviewSession: ReviewAgentSession, @unchecked Sendable {
    private let profile: AgentProfile
    private let cwd: String
    private let requestedModel: String?
    private let timeout: TimeInterval
    private let onProgress: @Sendable (String) -> Void
    private let lock = NSLock()
    private var current: XalRunner?
    private var reportedModel: String?
    private let reported = TokenUsageBox()
    private let reads = ReadCounter()

    /// Xal's own read-only tool calls (plan mode), across every run of the session.
    var observedReads: Int { get async { reads.count } }

    /// The model asked for, else the one Xal reported when its last run started.
    var model: String? {
        get async { lock.withLock { requestedModel ?? reportedModel } }
    }

    /// Every run's own counts so far; nil when Xal reported none.
    var usage: TokenUsage? {
        get async { let total = reported.total; return total.isEmpty ? nil : total }
    }

    init(profile: AgentProfile, cwd: String, model: String?, timeout: TimeInterval,
         onProgress: @escaping @Sendable (String) -> Void) {
        self.profile = profile
        self.cwd = cwd
        self.requestedModel = model
        self.timeout = timeout
        self.onProgress = onProgress
    }

    func ask(_ prompt: String) async throws -> String {
        var args = profile.args + ["run", "--format", "jsonl", "--mode", "plan"]
        if let requestedModel, !requestedModel.isEmpty { args += ["--model", requestedModel] }
        args.append(prompt)
        let runner = XalRunner(command: profile.command, arguments: args, cwd: cwd)
        lock.withLock { current = runner }
        let replies = TextBuffer(), failure = TextBuffer(), streamed = TextBuffer()
        let progress = onProgress, reported = self.reported, reads = self.reads
        let status = try await withThrowingTimeout(timeout, onTimeout: { runner.cancel() }) {
            try await withTaskCancellationHandler {
                try await runner.run { line in
                    switch try? XalJSONLParser.parseLine(line) {
                    case .sessionStarted(_, let model, _): self.noteModel(model)
                    case .assistantMessage(let text): replies.reset(); replies.append(text)
                    case .textDelta(let text): streamed.append(text)
                    case .toolStarted(let callID, _, let title, let readOnly):
                        if readOnly { reads.note(callID) }
                        if !title.isEmpty { progress(title) }
                    case .turnEnded(let counts, _): if let counts { reported.apply(turn: counts) }
                    case .turnFailed(let message, let counts, _):
                        if let counts { reported.apply(turn: counts) }
                        failure.append(message)
                    case .error(let message): failure.append(message)
                    default: break
                    }
                }
            } onCancel: { runner.cancel() }
        }
        lock.withLock { current = nil }
        if !failure.text.isEmpty { throw ReviewAgentError.emptyResponse(failure.text) }
        var text = replies.text
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { text = streamed.text }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let stderr = runner.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ReviewAgentError.emptyResponse(status == 0 ? stderr : "Xal exited with code \(status). \(stderr)")
        }
        return text
    }

    private func noteModel(_ model: String?) {
        lock.lock(); reportedModel = model; lock.unlock()
    }

    func close() {
        lock.lock(); let runner = current; lock.unlock()
        runner?.cancel()
    }
}
