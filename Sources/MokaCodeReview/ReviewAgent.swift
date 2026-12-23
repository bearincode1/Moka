import Foundation
import MokaAgents
import MokaCore

/// One agent conversation in a review worktree. `ask` sends a prompt and returns everything the agent said.
public protocol ReviewAgentSession: Sendable {
    func ask(_ prompt: String) async throws -> String
    func close()
    /// The model the session runs with, when the agent reports one.
    var model: String? { get async }
    /// Token counts the agent reported for the session so far (every prompt asked, retries included); nil when it
    /// reported none.
    var usage: TokenUsage? { get async }
    /// Reads and searches the agent made with its own tools (not Moka's review tools, which log themselves).
    var observedReads: Int { get async }
}

public extension ReviewAgentSession {
    var model: String? { get async { nil } }
    var usage: TokenUsage? { get async { nil } }
    var observedReads: Int { get async { 0 } }
}

public protocol ReviewAgentRunner: Sendable {
    /// Whether sessions get Moka's review tools; an agent that can't take them reads with its own read-only tools.
    var attachesTools: Bool { get }
    /// `tools`: Moka's review tools for the agent to read the repository with; nil when they can't be started.
    /// `excluding`: files of the worktree the agent must not be given.
    func open(cwd: String, tools: ReviewToolsSpec?, excluding: CopiedFileSet,
              onProgress: @escaping @Sendable (String) -> Void) async throws -> any ReviewAgentSession
}

public extension ReviewAgentRunner {
    var attachesTools: Bool { true }

    func open(cwd: String, tools: ReviewToolsSpec?,
              onProgress: @escaping @Sendable (String) -> Void) async throws -> any ReviewAgentSession {
        try await open(cwd: cwd, tools: tools, excluding: .none, onProgress: onProgress)
    }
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

/// Runs the review through Moka's ACP agent profiles in read-only mode.
public struct ACPReviewAgent: ReviewAgentRunner {
    public let profile: AgentProfile
    /// How long the agent may show no sign of work before it is given up. A long review that keeps reading goes on.
    public let timeout: TimeInterval
    /// Model to select after the session opens, when the agent advertises it; otherwise the agent's default is kept.
    public let model: String?

    public init(profile: AgentProfile, timeout: TimeInterval = 600, model: String? = nil) {
        self.profile = profile
        self.timeout = timeout
        self.model = model
    }

    public func open(cwd: String, tools: ReviewToolsSpec?, excluding: CopiedFileSet,
                     onProgress: @escaping @Sendable (String) -> Void) async throws -> any ReviewAgentSession {
        let client = ACPClient(profile: profile, cwd: cwd)
        client.readOnly = true
        if !excluding.isEmpty {
            let access = ReviewFileAccess(root: cwd, excluding: excluding)
            client.readFile = { access.place($0) == .leftOut ? ReviewToolServer.leftOutMessage : nil }
        }
        // Codex asks to approve every MCP call, even in its read-only mode: Moka's own tools are approved.
        if tools != nil { client.approvedMCPServers = [ReviewTools.serverName] }
        let session = ACPReviewSession(client: client, timeout: timeout, onProgress: onProgress)
        try await session.start(model: model, tools: tools)
        return session
    }
}

final class ACPReviewSession: ReviewAgentSession, @unchecked Sendable {
    private let client: ACPClient
    private let timeout: TimeInterval
    private let onProgress: @Sendable (String) -> Void
    private let buffer = TextBuffer()
    private let exit = TextBuffer()
    private let reported = TokenUsageBox()
    private let reads = ReadCounter()
    private let activity = ActivityClock()

    var observedReads: Int { get async { reads.count } }

    init(client: ACPClient, timeout: TimeInterval, onProgress: @escaping @Sendable (String) -> Void) {
        self.client = client
        self.timeout = timeout
        self.onProgress = onProgress
    }

    func start(model: String? = nil, tools: ReviewToolsSpec? = nil) async throws {
        let buffer = self.buffer, exit = self.exit, onProgress = self.onProgress, reported = self.reported
        let reads = self.reads, activity = self.activity
        client.onUpdate = { update in
            activity.touch()
            switch update {
            case .agentMessage(let text): buffer.append(text)
            case .toolCall(let info):
                if info.kind == .read || info.kind == .search, !ReadCounter.isMokaTool(info.title) { reads.note(info.id) }
                if !info.title.isEmpty { onProgress(info.title) }
            case .usage(let report): if let cumulative = report.tokens { reported.apply(cumulative: cumulative) }
            default: break
            }
        }
        client.onTurnUsage = { reported.apply(turn: $0) }
        client.onExit = { message in exit.append(message) }
        try await client.start()
        _ = try await client.newSession(mcpServers: tools.map { [$0.mcpServer] } ?? [])
        // An agent with a read-only mode of its own (Codex) reviews in it; other modes (plan…) change how it answers.
        let modes = await MainActor.run { [client] in client.modes.map(\.id) }
        if let readOnly = modes.first(where: { Self.isReadOnlyMode($0) }) {
            try? await client.setMode(readOnly)
        }
        if let model, !model.isEmpty {
            let client = self.client
            let option = await MainActor.run { client.configOptions.first { $0.category.lowercased() == "model" } }
            if let option, option.options.contains(where: { $0.value == model }), option.currentValue != model {
                try? await client.setConfigOption(id: option.id, value: model)
            }
        }
    }

    static func isReadOnlyMode(_ id: String) -> Bool {
        let normalized = id.lowercased().replacingOccurrences(of: "_", with: "-")
        return normalized == "read-only" || normalized == "readonly"
    }

    func ask(_ prompt: String) async throws -> String {
        let client = self.client
        buffer.reset()
        reported.beginTurn()
        activity.touch()
        let reason = try await withThrowingTimeout(timeout, since: { [activity] in activity.last }, onTimeout: {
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

    /// The model the agent ended up with: the model option it advertises, else the model it reports for the session.
    var model: String? {
        get async {
            let client = self.client
            return await MainActor.run {
                if let option = client.configOptions.first(where: { $0.category.lowercased() == "model" }),
                   !option.currentValue.isEmpty {
                    return option.currentValue
                }
                return client.currentModel
            }
        }
    }

    /// The session's cumulative reports so far; nil when the agent reported no token counts.
    var usage: TokenUsage? {
        get async {
            let total = reported.total
            return total.isEmpty ? nil : total
        }
    }

    func close() { client.stop() }
}

/// What a review session's agent reported, from either side of the conversation's threads.
final class TokenUsageBox: @unchecked Sendable {
    private let lock = NSLock()
    private var tracker = TokenUsageTracker()

    func beginTurn() { lock.lock(); tracker.beginTurn(); lock.unlock() }
    func apply(cumulative: TokenUsage) { lock.lock(); tracker.apply(cumulative: cumulative); lock.unlock() }
    func apply(turn: TokenUsage) { lock.lock(); tracker.apply(turn: turn); lock.unlock() }
    var total: TokenUsage { lock.lock(); defer { lock.unlock() }; return tracker.total }
}

/// When an agent last showed a sign of work.
final class ActivityClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date()
    func touch() { lock.lock(); time = Date(); lock.unlock() }
    var last: Date { lock.lock(); defer { lock.unlock() }; return time }
}

/// The distinct read and search calls an agent made with its own tools (an update repeats a call's id).
final class ReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: Set<String> = []
    private var anonymous = 0

    func note(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        if id.isEmpty { anonymous += 1 } else { ids.insert(id) }
    }
    var count: Int { lock.lock(); defer { lock.unlock() }; return ids.count + anonymous }

    /// A call to Moka's own review tools, which the tool server already logs.
    static func isMokaTool(_ title: String) -> Bool {
        let t = title.lowercased()
        return t.contains(ReviewTools.serverName) || t.contains("moka_review")
    }
}

final class TextBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ""

    func append(_ text: String) { lock.lock(); value += text; lock.unlock() }
    func reset() { lock.lock(); value = ""; lock.unlock() }
    var text: String { lock.lock(); defer { lock.unlock() }; return value }
}

/// Runs `op`, giving up after `seconds`: then `onTimeout` runs (it should make `op` return, e.g. by stopping the client)
/// and `timedOut` is thrown. `onTimeout` runs only when the timer wins, never after `op` has finished. Cancelling the
/// caller cancels `op`, so a cancellation handler inside it is reached. With `since`, the time counts from the moment it
/// gives, which moves on while `op` makes progress.
func withThrowingTimeout<T: Sendable>(_ seconds: TimeInterval, since: (@Sendable () -> Date)? = nil, onTimeout: @escaping @Sendable () -> Void = {},
                                      _ op: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await op() }
        group.addTask {
            var left = max(0, seconds)
            while left > 0 {
                try await Task.sleep(nanoseconds: UInt64(left * 1_000_000_000))
                left = since.map { seconds - Date().timeIntervalSince($0()) } ?? 0
            }
            onTimeout()
            throw ReviewAgentError.timedOut(seconds)
        }
        defer { group.cancelAll() }
        guard let value = try await group.next() else { throw CancellationError() }
        return value
    }
}
