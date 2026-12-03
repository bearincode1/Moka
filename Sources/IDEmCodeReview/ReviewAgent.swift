import Foundation
import IDEmAgents
import IDEmCore

/// One agent conversation in a review worktree. `ask` sends a prompt and returns everything the agent said.
public protocol ReviewAgentSession: Sendable {
    func ask(_ prompt: String) async throws -> String
    func close()
}

public protocol ReviewAgentRunner: Sendable {
    func open(cwd: String, onProgress: @escaping @Sendable (String) -> Void) async throws -> any ReviewAgentSession
}

public enum ReviewAgentError: Error, LocalizedError {
    case emptyResponse(String)
    case timedOut(TimeInterval)

    public var errorDescription: String? {
        switch self {
        case .emptyResponse(let detail):
            return detail.isEmpty ? "The agent returned no text." : "The agent returned no text. \(detail)"
        case .timedOut(let seconds):
            return "The agent did not answer within \(Int(seconds)) s."
        }
    }
}

/// Runs the review through IDEm's ACP agent profiles in read-only mode.
public struct ACPReviewAgent: ReviewAgentRunner {
    public let profile: AgentProfile
    public let timeout: TimeInterval

    public init(profile: AgentProfile, timeout: TimeInterval = 600) {
        self.profile = profile
        self.timeout = timeout
    }

    public func open(cwd: String, onProgress: @escaping @Sendable (String) -> Void) async throws -> any ReviewAgentSession {
        let client = ACPClient(profile: profile, cwd: cwd)
        client.readOnly = true
        let session = ACPReviewSession(client: client, timeout: timeout, onProgress: onProgress)
        try await session.start()
        return session
    }
}

final class ACPReviewSession: ReviewAgentSession, @unchecked Sendable {
    private let client: ACPClient
    private let timeout: TimeInterval
    private let onProgress: @Sendable (String) -> Void
    private let buffer = TextBuffer()
    private let exit = TextBuffer()

    init(client: ACPClient, timeout: TimeInterval, onProgress: @escaping @Sendable (String) -> Void) {
        self.client = client
        self.timeout = timeout
        self.onProgress = onProgress
    }

    func start() async throws {
        let buffer = self.buffer, exit = self.exit, onProgress = self.onProgress
        client.onUpdate = { update in
            switch update {
            case .agentMessage(let text): buffer.append(text)
            case .toolCall(let info) where !info.title.isEmpty: onProgress(info.title)
            default: break
            }
        }
        client.onExit = { message in exit.append(message) }
        try await client.start()
        _ = try await client.newSession()
    }

    func ask(_ prompt: String) async throws -> String {
        let client = self.client
        buffer.reset()
        let reason = try await withThrowingTimeout(timeout, onTimeout: {
            client.cancel()
            client.stop()
        }) {
            try await withTaskCancellationHandler {
                try await client.prompt([.text(prompt)])
            } onCancel: {
                client.cancel()
                client.stop()
            }
        }
        let text = buffer.text
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            var detail = exit.text
            if reason != .end_turn {
                detail = (detail.isEmpty ? "" : detail + " ") + "The agent stopped with \(reason.rawValue)."
            }
            throw ReviewAgentError.emptyResponse(detail)
        }
        return text
    }

    func close() { client.stop() }
}

final class TextBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ""

    func append(_ text: String) { lock.lock(); value += text; lock.unlock() }
    func reset() { lock.lock(); value = ""; lock.unlock() }
    var text: String { lock.lock(); defer { lock.unlock() }; return value }
}

/// Runs `op`, giving up after `seconds`. The abandoned operation is not awaited, so a hung call cannot block the caller.
func withThrowingTimeout<T: Sendable>(_ seconds: TimeInterval, onTimeout: @escaping @Sendable () -> Void = {},
                                      _ op: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
        let state = TimeoutState()
        Task {
            do { state.resume(cont, .success(try await op())) }
            catch { state.resume(cont, .failure(error)) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
            onTimeout()
            state.resume(cont, .failure(ReviewAgentError.timedOut(seconds)))
        }
    }
}

private final class TimeoutState: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func resume<T>(_ cont: CheckedContinuation<T, Error>, _ result: Result<T, Error>) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        guard first else { return }
        cont.resume(with: result)
    }
}
