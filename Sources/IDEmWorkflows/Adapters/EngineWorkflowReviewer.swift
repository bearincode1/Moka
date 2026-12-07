import Foundation
import IDEmAgents
import IDEmCodeReview
import os

/// `WorkflowReviewer` over `ReviewEngine.runLocal`, with a fresh engine per review for the chosen profile. The engine's
/// ACP client enforces the read-only, no-network policy.
@MainActor
public final class EngineWorkflowReviewer: WorkflowReviewer {
    private let projectRoot: String
    private let projectID: String
    private let store: ReviewStore
    private let profiles: () -> [AgentProfile]
    private let excluding: (String) -> CopiedFileSet

    /// `excluding`: for a worktree, the credential files IDEm copied into it. They never reach the review model or the
    /// stored review.
    public init(projectRoot: String, projectID: String, store: ReviewStore, profiles: @escaping () -> [AgentProfile],
                excluding: @escaping (String) -> CopiedFileSet = { _ in .none }) {
        self.projectRoot = projectRoot
        self.projectID = projectID
        self.store = store
        self.profiles = profiles
        self.excluding = excluding
    }

    public func storedReview(key: String) -> StoredReview? { store.review(key: key) }

    public func removeReviews(runID: UUID) {
        do { try store.remove(keysWithPrefix: "workflow|\(runID.uuidString)|") } catch {
            Logger(subsystem: "IDEm", category: "EngineWorkflowReviewer").error("Could not remove reviews: \(error.localizedDescription)")
        }
    }

    public func review(key: String, title: String, base: String, worktree: String, agent: ResolvedAgent, excludedPaths: [String],
                       onUsage: @escaping @MainActor (TokenUsage) -> Void,
                       onProgress: @escaping @MainActor (String) -> Void) async throws -> StoredReview {
        guard let profile = profiles().first(where: { $0.id == agent.profileID }) else {
            throw SessionManagerError.unknownProfile(agent.profileID)
        }
        let model = agent.model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosenModel = model?.isEmpty == false ? model : nil
        let runner: any ReviewAgentRunner = profile.runner == .xalHeadless
            ? XalReviewAgent(profile: profile, model: chosenModel)
            : ACPReviewAgent(profile: profile, model: chosenModel)
        let engine = ReviewEngine(backend: nil, projectRoot: projectRoot, projectID: projectID, profile: profile,
                                  runner: runner, store: store)
        return try await engine.runLocal(key: key, title: title, base: base, worktree: worktree,
                                         excluding: excluding(worktree).adding(paths: excludedPaths), onProgress: { progress in
            let text = progress.displayMessage
            Task { @MainActor in onProgress(text) }
        }, onUsage: { tokens in
            Task { @MainActor in onUsage(tokens) }
        })
    }
}
