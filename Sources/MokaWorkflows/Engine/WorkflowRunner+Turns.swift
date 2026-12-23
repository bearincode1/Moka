import Foundation
import MokaAgents

/// What a step's turn came to: a session that falls idle has not necessarily done its step.
extension WorkflowRunner {
    /// Times a step whose turns are cut off is sent on before it fails.
    static let maxGoOns = 3

    /// Waits for the step's turn and returns its reply once the agent finished with one.
    ///
    /// A turn cut off by a limit of the agent goes on in the same session, up to `maxGoOns` times; one that ended with
    /// no reply is asked for its result once. A turn that was stopped, or that the agent refused, fails the step
    /// (`SessionFailure`), unless the user goes on in the session (a message queued behind the turn): then what that
    /// turn comes to counts.
    func awaitResult(_ sid: UUID, ref: ExecutionRef, token: UUID, nodeID: String, begun: Bool) async throws -> String {
        var begun = begun
        var settling = false
        var goOns = 0
        var askedForReply = false
        while true {
            let reply = try await awaitTurn(sid, ref: ref, token: token, nodeID: nodeID, begun: begun, settling: settling)
            guard launches[ref] == token, !Task.isCancelled else { throw CancellationError() }
            let end = sessions.turnEnd(sid) ?? .end_turn
            let isEmpty = reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if end == .end_turn, !isEmpty { return reply }

            if sessions.queuedTurns(sid) > 0 || sessions.status(sid)?.isActive == true {
                (begun, settling) = (false, true)
                continue
            }
            let prompt: String
            switch end {
            case .cancelled: throw SessionFailure(message: "The agent was stopped before it finished.")
            case .refusal: throw SessionFailure(message: "The agent declined to go on.")
            case .max_tokens, .max_turn_requests:
                guard goOns < Self.maxGoOns else {
                    throw SessionFailure(message: "The agent reached its limit for one turn before it finished.")
                }
                goOns += 1
                prompt = StepText.goOn(.cutOff)
            case .end_turn:
                guard !askedForReply else { throw SessionFailure(message: "The agent ended its turn without a result.") }
                askedForReply = true
                prompt = StepText.goOn(.noReply)
            }
            let why = end == .end_turn ? "ended its turn without a result" : "was cut off"
            update(ref.run, event: ("↻ \(nodeID) \(why) · asked to go on", "info")) { _ in }
            try await sendMore(prompt, to: sid, ref: ref, token: token)
            (begun, settling) = (false, false)
        }
    }

    /// Asks a step for the verdict its reply does not give, when the recipe reads one (`WorkflowRecipe.verdictChoices`). Once:
    /// a step that still gives none ends without. Returns what the agent answered, when that gives one. A turn that
    /// fails or is stopped costs nothing but the verdict.
    func askVerdict(_ choices: [Verdict], sid: UUID, ref: ExecutionRef, token: UUID, nodeID: String) async throws -> String? {
        guard sessions.queuedTurns(sid) == 0, sessions.status(sid)?.isActive == false else { return nil }
        update(ref.run, event: ("↻ \(nodeID) gave no verdict · asked for it", "info")) { _ in }
        try await sendMore(StepText.askVerdict(choices), to: sid, ref: ref, token: token)
        do {
            let reply = try await awaitTurn(sid, ref: ref, token: token, nodeID: nodeID, begun: false)
            guard launches[ref] == token, !Task.isCancelled else { throw CancellationError() }
            return StepText.verdict(in: reply) == nil ? nil : reply.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch is SessionFailure {
            return nil
        }
    }

    /// A step retried in the session it failed in (`SessionRetry.pending`): tells its agent to go on, and returns the
    /// session. Nil for any other step, or when that session is gone: then the step starts as usual.
    func goOnAfterFailure(_ ref: ExecutionRef, token: UUID, nodeID: String) async throws -> UUID? {
        guard let e = run(ref.run)?.executions[ref.key], e.sessionRetry == .pending else { return nil }
        let sid = e.sessionID.flatMap { sessions.status($0) == nil ? nil : $0 }
        updateExecution(ref.run, key: ref.key, nodeID: nodeID,
                        event: sid == nil ? nil : ("● \(nodeID) goes on in its session", "info")) { e in
            e.sessionRetry = sid == nil ? nil : .sent
            e.sessionID = sid
            e.error = nil
            if sid == nil { e.answersSent = false; return }
            e.state = .running
            e.needs = nil
            e.startedAt = now()
            e.replyBaseline = sessions.agentReplies(sid!).last ?? ""
        }
        guard let sid else { return nil }
        try await sendMore(StepText.goOn(.failed(e.error ?? "")), to: sid, ref: ref, token: token)
        return sid
    }

    private func sendMore(_ prompt: String, to sid: UUID, ref: ExecutionRef, token: UUID) async throws {
        await sessions.send(sid, prompt: prompt)
        guard claimSession(sid, ref: ref, token: token, record: { _ in }) else { throw CancellationError() }
    }
}

extension WorkflowRecipe {
    /// The verdicts the recipe tells apart in step `id`'s reply: a loop that stops on it, directly or through the
    /// parallel it is a branch of, or a review that takes it as a check. Nil when nothing reads its verdict.
    func verdictChoices(of id: String) -> [Verdict]? {
        for node in allNodes {
            switch node {
            case .loop(let loop):
                guard case .verdict(let wanted, let of)? = loop.stopCondition, let ofID = of ?? loop.steps.last?.id else { continue }
                var readers = [ofID]
                if case .parallel(let p)? = self.node(ofID) { readers += p.branches.map(\.id) }
                guard readers.contains(id) else { continue }
                return wanted == .approved || wanted == .changesRequested ? [.approved, .changesRequested] : [.passed, .failed]
            case .review(let review) where review.checks.contains(id):
                return [.passed, .failed]
            default:
                continue
            }
        }
        return nil
    }
}
