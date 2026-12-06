import Foundation
import IDEmCore

/// What a launch would run with: the agent for every role (and step override), and what blocks or warns.
public struct LaunchPlan: Equatable {
    /// Role id → agent, plus `"step:<id>"` → agent for steps with their own profile or model.
    public var agents: [String: ResolvedAgent]
    /// Missing required inputs, then the validator's issues.
    public var issues: [ValidationIssue]
    /// The agents' fallthrough warnings, without repeats.
    public var warnings: [String]
    /// No issue is an error.
    public var canStart: Bool

    public init(agents: [String: ResolvedAgent], issues: [ValidationIssue], warnings: [String], canStart: Bool) {
        self.agents = agents; self.issues = issues; self.warnings = warnings; self.canStart = canStart
    }
}

public enum LaunchPlanner {
    /// The step key a step's own agent is stored under in `LaunchRequest.agents`.
    public static func stepKey(_ stepID: String) -> String { "step:\(stepID)" }

    public static func plan(recipe: WorkflowRecipe, inputs: [String: String], role: (String) -> WorkflowRole?,
                            projectSettings: [String: FlowStageChoice], defaultProfile: String,
                            profileExists: (String) -> Bool, profileName: (String) -> String) -> LaunchPlan {
        var issues: [ValidationIssue] = []
        for (name, input) in recipe.inputs.sorted(by: { $0.key < $1.key }) where input.required {
            let given = !(inputs[name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let defaulted = !(input.defaultValue ?? "").isEmpty
            if !given && !defaulted { issues.append(ValidationIssue(nodeID: nil, message: "Input “\(name)” is required")) }
        }
        issues += RecipeValidator.validate(recipe, role: role)

        var agents: [String: ResolvedAgent] = [:]
        var warnings: [String] = []
        func resolve(_ r: WorkflowRole, profile: String?, model: String?) -> ResolvedAgent {
            let agent = RoleResolver.resolve(role: r, stepProfile: profile, stepModel: model,
                                             projectSetting: projectSettings[r.id], defaultProfile: defaultProfile,
                                             profileExists: profileExists, profileName: profileName)
            if let w = agent.warning, !warnings.contains(w) { warnings.append(w) }
            return agent
        }
        // Role-level choices first, in recipe order, then the steps' own overrides.
        for node in recipe.allNodes {
            guard let id = Self.roleID(node), agents[id] == nil, let r = role(id) else { continue }
            agents[id] = resolve(r, profile: nil, model: nil)
        }
        for node in recipe.allNodes {
            guard case .step(let s) = node, Self.hasOverride(s), let r = role(s.role) else { continue }
            agents[stepKey(s.id)] = resolve(r, profile: s.profile, model: s.model)
        }

        return LaunchPlan(agents: agents, issues: issues, warnings: warnings,
                          canStart: !issues.contains { $0.severity == .error })
    }

    /// The role a node runs as: steps and reviews.
    public static func roleID(_ node: WorkflowNode) -> String? {
        switch node {
        case .step(let s): return s.role
        case .review(let r): return r.role
        case .sequence, .parallel, .loop, .approval, .command: return nil
        }
    }

    private static func hasOverride(_ s: StepNode) -> Bool {
        !(s.profile ?? "").isEmpty || !(s.model ?? "").isEmpty
    }
}
