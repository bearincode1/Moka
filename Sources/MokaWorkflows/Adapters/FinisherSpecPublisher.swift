import Foundation
import MokaAgents

/// `WorkflowSpecPublisher` over `Finisher.publishSpec` on the run's anchor session, which holds the run's worktree and
/// branch: the draft request is the anchor's, and Finish marks it ready once the code is in.
@MainActor
public final class FinisherSpecPublisher: WorkflowSpecPublisher {
    private let finisher: @MainActor () -> Finisher?

    /// `finisher`: the project's finisher now; nil when there is none (no project open).
    public init(finisher: @escaping @MainActor () -> Finisher?) { self.finisher = finisher }

    public func publishSpec(run: WorkflowRun, title: String, body: String, message: String,
                            seenBefore: Date?) async throws -> (url: String, seen: [String]) {
        guard let anchor = run.anchorSession else { throw Unavailable(reason: "the run has no session holding its branch") }
        guard let finisher = finisher() else { throw Unavailable(reason: "no project is open") }
        return try await finisher.publishSpec(anchor, title: title, body: body, message: message, seenBefore: seenBefore)
    }

    private struct Unavailable: LocalizedError {
        var reason: String
        var errorDescription: String? { reason }
    }
}
