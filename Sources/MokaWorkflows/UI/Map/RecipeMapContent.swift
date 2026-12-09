import AppKit
import MokaCodeReview

/// What a block of the recipe map shows.
struct RecipeMapNode: Equatable {
    /// How the block is tinted: the state of its execution in a run, plain otherwise.
    enum Tone: Equatable { case plain, running, done, bad, needsYou, dimmed }

    var title = ""
    /// The second line of a box (its role, or its state in words), or what follows a loop's title in its corner
    /// ("up to 3", "pass 2 of 3").
    var detail = ""
    var tone = Tone.plain
    /// Edit mode: the worst validation issue on the node.
    var issue: ValidationIssue.Severity?
    var tooltip: String?
    var accessibilityLabel = ""
}

/// Builds the map's blocks from a recipe, and from a run when there is one: each node shows the execution the outline
/// shows for it (the pass chosen for every loop around it, by default the latest), so the two never disagree.
@MainActor enum RecipeMapContent {
    static func make(_ recipe: WorkflowRecipe, run: WorkflowRun?, selectedPass: [String: Int] = [:],
                     issues: [String: [ValidationIssue]] = [:]) -> [String: RecipeMapNode] {
        var out: [String: RecipeMapNode] = [:]
        func walk(_ nodes: [WorkflowNode], prefix: String?) {
            for node in nodes {
                let key = prefix.map { "\($0)/\(node.id)" } ?? node.id
                let execution = run?.executions[key]
                var content = base(node)
                var words: [String] = []
                var childPrefix = key
                if let run {
                    let state = execution?.state ?? .pending
                    content.tone = tone(state, verdict: execution?.verdict)
                    if node.children.isEmpty, let word = word(state, verdict: execution?.verdict) {
                        content.detail = word
                        words.append(word.lowercased() == word ? word : word.lowercased())
                    }
                    if case .loop(let loop) = node {
                        let latest = WorkflowStyle.latestPass(ofRepeat: key, in: run)
                        let shown = latest.map { min(selectedPass[node.id] ?? $0, $0) }
                        childPrefix = "\(key)[\(shown ?? 1)]"
                        if let shown { content.detail = WorkflowStyle.passText(shown, of: loop, execution: execution) }
                        if state == .needsUser { words.append("needs you") }
                    }
                    if let error = execution?.error, !error.isEmpty { content.tooltip = error }
                } else {
                    let found = issues[node.id] ?? []
                    if !found.isEmpty {
                        content.issue = found.contains { $0.severity == .error } ? .error : .warning
                        content.tooltip = found.map(\.message).joined(separator: "\n")
                    }
                }
                content.accessibilityLabel = label(node, detail: content.detail, words: words, inRun: run != nil)
                if content.tooltip == nil { content.tooltip = hint(node) }
                out[node.id] = content
                walk(node.children, prefix: childPrefix)
            }
        }
        walk(recipe.steps, prefix: nil)
        return out
    }

    /// The colour of a tone: the timeline's own state colours, so the Steps and Map tabs agree.
    static func color(_ tone: RecipeMapNode.Tone) -> NSColor {
        switch tone {
        case .plain: return RV.secondary
        case .running: return WorkflowStyle.color(for: NodeState.running)
        case .done: return WorkflowStyle.color(for: NodeState.done)
        case .bad: return WorkflowStyle.color(for: NodeState.failed)
        case .needsYou: return WorkflowStyle.color(for: NodeState.needsUser)
        case .dimmed: return WorkflowStyle.color(for: NodeState.cancelled)
        }
    }

    // MARK: Parts

    private static func base(_ node: WorkflowNode) -> RecipeMapNode {
        var c = RecipeMapNode()
        c.title = node.displayTitle
        switch node {
        case .step(let s): c.detail = s.role
        case .review(let r): c.detail = r.role
        case .command: c.detail = "command"
        case .approval: c.detail = "you approve"
        case .loop(let l): c.detail = "up to \(l.maxIterations)"
        case .parallel, .sequence: break
        }
        return c
    }

    private static func tone(_ state: NodeState, verdict: Verdict?) -> RecipeMapNode.Tone {
        switch state {
        case .pending: return .plain
        case .running: return .running
        case .needsUser: return .needsYou
        case .failed: return .bad
        case .done: return verdict == .changesRequested || verdict == .failed ? .bad : .done
        case .skipped, .cancelled, .interrupted: return .dimmed
        }
    }

    /// The state in words, where colour alone would say it; nil where the role stays (pending, done).
    private static func word(_ state: NodeState, verdict: Verdict?) -> String? {
        switch state {
        case .pending: return nil
        case .running: return "running"
        case .needsUser: return "needs you"
        case .failed: return "Failed"
        case .done:
            guard verdict == .changesRequested || verdict == .failed else { return nil }
            return WorkflowStyle.verdictText(verdict).0
        case .skipped: return "skipped"
        case .cancelled: return "stopped"
        case .interrupted: return "interrupted"
        }
    }

    /// "implement, step, coder, running" · "code-loop, loop, pass 2 of 3" · "reviews, parallel, 2 branches".
    private static func label(_ node: WorkflowNode, detail: String, words: [String], inRun: Bool) -> String {
        var parts = [node.displayTitle]
        switch node {
        case .step(let s): parts += ["step", s.role]
        case .review(let r): parts += ["review", r.role]
        case .command: parts.append("command")
        case .approval: parts.append("approval gate")
        case .loop(let l):
            parts.append("loop")
            parts.append(detail.hasPrefix("pass") ? detail : "up to \(l.maxIterations) passes")
        case .parallel(let p):
            parts += ["parallel", "\(p.branches.count) \(p.branches.count == 1 ? "branch" : "branches")"]
            if p.joinPolicy != .all { parts.append("join \(p.joinPolicy.rawValue)") }
        case .sequence: parts.append("sequence")
        }
        return (parts + words).joined(separator: ", ")
    }

    /// The whole title (a box cuts a long one), and what a box does not show.
    private static func hint(_ node: WorkflowNode) -> String? {
        switch node {
        case .parallel(let p): return "\(node.displayTitle) · parallel" + (p.joinPolicy == .all ? "" : " · join \(p.joinPolicy.rawValue)")
        case .sequence: return "\(node.displayTitle) · sequence"
        case .command(let c): return "\(node.displayTitle)\n\(c.run)"
        default: return node.displayTitle
        }
    }
}
