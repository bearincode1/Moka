import Foundation
import IDEmAgents
import IDEmCodeReview
import IDEmCore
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
    private let tickets: (any ReviewTicketSource)?
    private let projectInstructions: () -> Bool
    private let toolsExecutable: String?

    /// `excluding`: for a worktree, the credential files IDEm copied into it. They never reach the review model or the
    /// stored review. `tickets`: where a run's Jira task is looked up. `projectInstructions`: whether the project's
    /// instruction files and steering go into the brief.
    public init(projectRoot: String, projectID: String, store: ReviewStore, profiles: @escaping () -> [AgentProfile],
                excluding: @escaping (String) -> CopiedFileSet = { _ in .none },
                tickets: (any ReviewTicketSource)? = nil, projectInstructions: @escaping () -> Bool = { true },
                toolsExecutable: String? = nil) {
        self.projectRoot = projectRoot
        self.projectID = projectID
        self.store = store
        self.profiles = profiles
        self.excluding = excluding
        self.tickets = tickets
        self.projectInstructions = projectInstructions
        self.toolsExecutable = toolsExecutable
    }

    public func storedReview(key: String) -> StoredReview? { store.review(key: key) }

    public func removeReviews(runID: UUID) {
        do { try store.remove(keysWithPrefix: "workflow|\(runID.uuidString)|") } catch {
            Logger(subsystem: "IDEm", category: "EngineWorkflowReviewer").error("Could not remove reviews: \(error.localizedDescription)")
        }
    }

    public func review(key: String, title: String, base: String, worktree: String, agent: ResolvedAgent, excludedPaths: [String],
                       brief: ReviewBrief, level: ReviewLevel, onUsage: @escaping @MainActor (TokenUsage) -> Void,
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
                                  runner: runner, store: store, toolsExecutable: toolsExecutable, level: level)
        let fullBrief = await completed(brief, base: base, worktree: worktree)
        return try await engine.runLocal(key: key, title: title, base: base, worktree: worktree,
                                         excluding: excluding(worktree).adding(paths: excludedPaths), brief: fullBrief,
                                         onProgress: { progress in
            let text = progress.displayMessage
            Task { @MainActor in onProgress(text) }
        }, onUsage: { tokens in
            Task { @MainActor in onUsage(tokens) }
        })
    }

    /// The runner's brief plus what only IDEm can fetch: the ticket's text, and the project's rules as of `base`.
    func completed(_ brief: ReviewBrief, base: String, worktree: String) async -> ReviewBrief {
        var brief = brief
        if let key = brief.ticketKey, let tickets {
            let found = await ReviewBriefBuilder.ticket(keys: [key], from: tickets)
            if let ticket = found.ticket { brief.ticket = ticket }
            brief.limitations += found.limitations
        }
        if brief.projectRules == nil {
            let changed = (try? await Shell.run("git", ["diff", "--name-only", "--no-renames", "-z", base], cwd: worktree))
                .map { $0.stdout.split(separator: "\0").map(String.init) } ?? []
            let rules = await ReviewBriefBuilder.projectRules(base: base, root: worktree, changedFiles: changed,
                                                              projectInstructions: projectInstructions())
            brief.projectRules = rules.text
            brief.limitations += rules.warnings
        }
        return brief
    }
}
