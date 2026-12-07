import Foundation
import MokaCore

/// An agent that answers one prompt in a worktree without changing it.
public protocol PRWriterAgent: Sendable {
    func ask(_ prompt: String, cwd: String) async throws -> String
    /// Stops the agent (the sheet closed, or the writer timed out).
    func stop()
}

/// A title and description for a pull/merge request; `note` says why no agent wrote it, when none did.
public struct PRDraft: Equatable, Sendable {
    public var title: String
    public var body: String
    public var note: String?
    public init(title: String, body: String, note: String? = nil) { self.title = title; self.body = body; self.note = note }
}

/// Writes a pull/merge request's title and description with one read-only agent turn, falling back to the plain
/// outline when there is no agent, it fails, answers nothing usable, or takes longer than `timeout`.
public enum PRDescriptionWriter {
    public static func write(_ c: PRContext, worktree: String, fallbackTitle: String, agent: PRWriterAgent?,
                             timeout: TimeInterval = 60) async -> PRDraft {
        let template = PRTemplate.find(in: worktree)
        func fallback(_ reason: String) -> PRDraft {
            PRDraft(title: fallbackTitle, body: PRDescription.fallback(c, template: template, title: fallbackTitle),
                    note: "Written without an agent: \(reason)")
        }
        guard let agent else { return fallback("no agent is set up.") }
        let prompt = PRDescription.prompt(c, template: template)
        let reply: String
        do {
            reply = try await withTimeout(timeout, onTimeout: { agent.stop() }) { try await agent.ask(prompt, cwd: worktree) }
        } catch is WriterTimeout {
            return fallback("the agent took longer than \(seconds(timeout)) s.")
        } catch is CancellationError {
            agent.stop()
            return fallback("cancelled.")
        } catch {
            return fallback(error.localizedDescription)
        }
        guard !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let parsed = PRDescription.parse(reply) else { return fallback("the agent's reply was empty.") }
        let body = parsed.body.isEmpty ? PRDescription.fallback(c, template: template, title: parsed.title) : parsed.body
        let signed = body.hasSuffix(PRDescription.signature(c.agentName)) ? body : body + "\n\n" + PRDescription.signature(c.agentName)
        return PRDraft(title: parsed.title, body: signed)
    }

    static func seconds(_ t: TimeInterval) -> String {
        t == t.rounded() ? String(Int(t)) : String(format: "%g", t)
    }

    struct WriterTimeout: Error {}

    /// Runs `op`, giving up after `seconds` (then `onTimeout` runs and `WriterTimeout` is thrown).
    static func withTimeout<T: Sendable>(_ seconds: TimeInterval, onTimeout: @escaping @Sendable () -> Void,
                                         _ op: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await op() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                onTimeout()
                throw WriterTimeout()
            }
            defer { group.cancelAll() }
            guard let value = try await group.next() else { throw CancellationError() }
            return value
        }
    }
}

/// The writer through an ACP agent profile: a fresh read-only client per prompt, in the agent's read-only mode when it
/// offers one, with `model` when the agent advertises it.
public final class ACPPRWriterAgent: PRWriterAgent, @unchecked Sendable {
    public let profile: AgentProfile
    public let model: String?
    private let lock = NSLock()
    private var client: ACPClient?
    private var stopped = false

    public init(profile: AgentProfile, model: String?) { self.profile = profile; self.model = model }

    static func makeClient(profile: AgentProfile, cwd: String) -> ACPClient {
        let c = ACPClient(profile: profile, cwd: cwd)
        c.readOnly = true
        return c
    }

    public func ask(_ prompt: String, cwd: String) async throws -> String {
        let client = Self.makeClient(profile: profile, cwd: cwd)
        let alreadyStopped: Bool = lock.withLock { self.client = client; return stopped }
        if alreadyStopped { throw CancellationError() }
        defer { client.stop() }
        let text = ReplyBuffer()
        client.onUpdate = { update in if case .agentMessage(let t) = update { text.append(t) } }
        try await client.start()
        _ = try await client.newSession()
        let modes = await MainActor.run { client.modes.map(\.id) }
        if let readOnly = modes.first(where: { ["read-only", "readonly"].contains($0.lowercased().replacingOccurrences(of: "_", with: "-")) }) {
            try? await client.setMode(readOnly)
        }
        if let model, !model.isEmpty {
            let option = await MainActor.run { client.configOptions.first { $0.category.lowercased() == "model" } }
            if let option, option.options.contains(where: { $0.value == model }), option.currentValue != model {
                try? await client.setConfigOption(id: option.id, value: model)
            }
        }
        try await withTaskCancellationHandler {
            _ = try await client.prompt([.text(prompt)])
        } onCancel: {
            client.cancel(); client.stop()
        }
        return text.text
    }

    public func stop() {
        let c: ACPClient? = lock.withLock { stopped = true; return client }
        c?.cancel(); c?.stop()
    }
}

private final class ReplyBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ""
    func append(_ s: String) { lock.withLock { value += s } }
    var text: String { lock.withLock { value } }
}
