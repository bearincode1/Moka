import Foundation
import MokaCore

/// The launch sheet's optional hint: a role that reviews runs on the same agent and model as a role that writes, so a
/// different model may catch what the writer missed. It suggests one, never forces it.
public enum ReviewerHint {
    /// Roles that judge the work, in recipe order: the roles of review blocks; read-only roles of the step a repeat's
    /// verdict reads (`of`, or the repeat's last step); and read-only roles told to end with a `VERDICT:` line.
    public static func reviewingRoles(_ recipe: WorkflowRecipe, role: (String) -> WorkflowRole?) -> [String] {
        var verdictSteps: Set<String> = []
        for case .loop(let loop) in recipe.allNodes {
            guard case .verdict(_, let of)? = loop.stopCondition, let id = of ?? loop.steps.last?.id else { continue }
            verdictSteps.insert(id)
        }
        var result: [String] = []
        for node in recipe.allNodes {
            let id: String
            switch node {
            case .review(let r): id = r.role
            case .step(let s):
                guard let r = role(s.role), r.access == .readOnly,
                      verdictSteps.contains(s.id) || r.instructions.contains("VERDICT:") else { continue }
                id = s.role
            default: continue
            }
            if !result.contains(id) { result.append(id) }
        }
        return result
    }

    /// Roles with write access the recipe uses, in recipe order.
    public static func writingRoles(_ recipe: WorkflowRecipe, role: (String) -> WorkflowRole?) -> [String] {
        var result: [String] = []
        for node in recipe.allNodes {
            guard let id = LaunchPlanner.roleID(node), role(id)?.access == .write, !result.contains(id) else { continue }
            result.append(id)
        }
        return result
    }

    /// The first writer that runs on the reviewer's profile and model (no model and an empty one are the same).
    public static func clash(reviewer: String, agents: [String: ResolvedAgent], writers: [String]) -> String? {
        guard let r = agents[reviewer] else { return nil }
        return writers.first { w in
            guard w != reviewer, let a = agents[w] else { return false }
            return a.profileID == r.profileID && normalized(a.model) == normalized(r.model)
        }
    }

    /// Another agent the user has seen work (verified), with its default model; else another model the same agent
    /// advertises; else nothing.
    public static func suggestion(for current: ResolvedAgent, profiles: [AgentProfile], verified: Set<String>,
                                  models: (String) -> [String]) -> ResolvedAgent? {
        if let other = profiles.first(where: { $0.id != current.profileID && verified.contains($0.id) }) {
            return ResolvedAgent(profileID: other.id, model: nil, warning: nil)
        }
        if let model = models(current.profileID).first(where: { $0 != normalized(current.model) && !$0.isEmpty }) {
            return ResolvedAgent(profileID: current.profileID, model: model, warning: nil)
        }
        return nil
    }

    private static func normalized(_ model: String?) -> String {
        model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}
