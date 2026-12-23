import Foundation
import MokaAgents

/// The agent conversation of one review run. A prompt that gets no answer (a timeout stops the agent) ends its session:
/// the next prompt opens a new one, so one lost batch does not take the rest of the review with it.
actor ReviewConversation {
    typealias Open = @Sendable () async throws -> any ReviewAgentSession

    private let open: Open
    private var session: (any ReviewAgentSession)?
    /// Whether the open session was already asked something, so it knows what the review is about.
    private var introduced = false
    private var endedUsage = TokenUsage()
    private var endedReads = 0
    private(set) var model: String?
    private(set) var inputCharacters = 0

    /// Seconds before a prompt that a passing problem broke off is sent again.
    private let retryDelay: Double

    init(retryDelay: Double = 5, open: @escaping Open) { self.open = open; self.retryDelay = retryDelay }

    /// Opens the first session, so an agent that cannot start fails the run before anything is asked.
    func start() async throws { _ = try await current() }

    private func current() async throws -> any ReviewAgentSession {
        if let session { return session }
        let opened = try await open()
        session = opened
        introduced = false
        if let reported = await opened.model { model = reported }
        return opened
    }

    /// Asks for a review object. `prompt` is told whether the session is new to the review and needs its introduction.
    func reply(_ prompt: @Sendable (_ isNew: Bool) -> String) async throws -> ReviewReply {
        try await reply(prompt) { text in
            let reply = try ReviewContract.decode(text)
            return (reply, reply.problems)
        }
    }

    /// Asks for an answer that `decode` reads. When it cannot, or finds something wrong in it, the agent is told what in
    /// the same session and has one more try; of two readable answers the one with fewer problems counts.
    ///
    /// A passing problem between the agent and its model does not cost the review: the prompt is sent once more, in a new
    /// session.
    func reply<Answer: Sendable>(_ prompt: @Sendable (_ isNew: Bool) -> String,
                                 decode: @Sendable (String) throws -> (Answer, problems: [String])) async throws -> Answer {
        do { return try await ask(prompt, decode: decode) } catch {
            let failure = AgentFailure(error)
            guard failure.kind == .transient || failure.isUnexplained else { throw error }
            try await Task.sleep(nanoseconds: UInt64(retryDelay * 1_000_000_000))
            return try await ask(prompt, decode: decode)
        }
    }

    private func ask<Answer: Sendable>(_ prompt: @Sendable (_ isNew: Bool) -> String,
                                       decode: @Sendable (String) throws -> (Answer, problems: [String])) async throws -> Answer {
        let session = try await current()
        let text = prompt(!introduced)
        inputCharacters += text.count
        do {
            var best: (answer: Answer, problems: [String])?
            let complaints: [String]
            let first = try await session.ask(text)
            introduced = true
            do {
                let (answer, problems) = try decode(first)
                if problems.isEmpty { return answer }
                best = (answer, problems); complaints = problems
            } catch { complaints = [error.localizedDescription] }

            let correction = ReviewContract.retryPrompt(complaints)
            inputCharacters += correction.count
            let second: String
            do { second = try await session.ask(correction) } catch {
                // What was readable of the first answer is worth more than none.
                if let best, !(error is CancellationError) { await end(); return best.answer }
                throw error
            }
            do {
                let (answer, problems) = try decode(second)
                if let best, best.problems.count < problems.count { return best.answer }
                return answer
            } catch {
                if let best { return best.answer }
                throw ReviewEngineError.unparsableReply("\(error.localizedDescription) \(second.prefix(300))")
            }
        } catch {
            if case ReviewEngineError.unparsableReply = error { throw error }
            await end()
            throw error
        }
    }

    /// Token counts of every session so far; nil when none reported any.
    var usage: TokenUsage? {
        get async {
            var total = endedUsage
            if let now = await session?.usage { total = total + now }
            return total.isEmpty ? nil : total
        }
    }

    /// Reads and searches the agent made with its own tools, in every session so far.
    var observedReads: Int { get async { endedReads + (await session?.observedReads ?? 0) } }

    /// Closes the open session, keeping what it reported.
    func end() async {
        guard let ended = session else { return }
        session = nil
        if let usage = await ended.usage { endedUsage = endedUsage + usage }
        endedReads += await ended.observedReads
        ended.close()
    }
}
