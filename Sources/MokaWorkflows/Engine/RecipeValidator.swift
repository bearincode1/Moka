import Foundation

public struct ValidationIssue: Equatable, Sendable {
    public enum Severity: Sendable { case error, warning }
    public var nodeID: String?
    public var message: String
    public var severity: Severity

    public init(nodeID: String?, message: String, severity: Severity = .error) {
        self.nodeID = nodeID
        self.message = message
        self.severity = severity
    }
}

public enum RecipeValidator {
    public static let maxRunnableNodes = 50
    public static let maxDepth = 8
    public static let reservedIDs: Set<String> = ["previous", "artifacts", "run", "loop", "steps", "project"]
    public static let runKeys: Set<String> = ["dir", "slug", "branch", "baseCommit"]
    public static let loopKeys: Set<String> = ["iteration", "max"]
    /// The project values a run captures at launch (`{{project.<key>}}`).
    public static let projectKeys: Set<String> = ["testCommand"]

    public static func validate(_ r: WorkflowRecipe, role: (String) -> WorkflowRole?) -> [ValidationIssue] {
        let tree = Tree(r)
        var issues: [ValidationIssue] = []
        func error(_ id: String?, _ message: String) {
            issues.append(ValidationIssue(nodeID: id, message: message, severity: .error))
        }

        if r.version != 1 { error(nil, "Unsupported recipe version \(r.version) (expected 1).") }
        let runnable = tree.entries.filter { $0.node.isRunnable }.count
        if runnable > maxRunnableNodes {
            error(nil, "The recipe has \(runnable) step/command/review nodes; the limit is \(maxRunnableNodes).")
        }

        // Artifact names must be unique across the recipe: the first step declaring one owns it.
        for e in tree.entries {
            guard case .step(let s) = e.node else { continue }
            for key in s.artifacts.keys.sorted() where tree.artifactOwner[key] != e.index {
                error(s.id, "Artifact \"\(key)\" declared by step \"\(s.id)\" is already declared by another node.")
            }
        }

        var seen: Set<String> = []
        for e in tree.entries {
            let node = e.node
            let id = node.id
            if !seen.insert(id).inserted { error(id, "Duplicate node id \"\(id)\".") }
            if let problem = idProblem(id) { error(id, problem) }
            if e.depth == maxDepth + 1 {
                error(id, "Node \"\(id)\" is nested deeper than \(maxDepth) levels.")
            }

            switch node {
            case .step(let s):
                let resolved = role(s.role)
                if resolved == nil { error(id, "Step \"\(id)\" uses unknown role \"\(s.role)\".") }
                if let resolved, tree.insideParallel(e.index), resolved.access == .write {
                    error(id, "Step \"\(id)\" uses write role \"\(s.role)\" inside a parallel; only read-only steps may run in parallel.")
                }
                if let resolved, resolved.access == .readOnly, s.artifacts.count > 1 {
                    error(id, "Read-only step \"\(id)\" declares \(s.artifacts.count) artifacts; at most one is allowed.")
                }
                // The runner writes a read-only step's artifact while only {{run.dir}} is writable.
                if let resolved, resolved.access == .readOnly {
                    for key in s.artifacts.keys.sorted() where !(s.artifacts[key] ?? "").hasPrefix("{{run.dir}}/") {
                        error(id, "Artifact \"\(key)\" of read-only step \"\(id)\" must be under {{run.dir}}.")
                    }
                }
                // Artifacts live in the run's worktree (the runner checks the rendered path too).
                for key in s.artifacts.keys.sorted() where !isRelativeInside(s.artifacts[key] ?? "") {
                    error(id, "Artifact \"\(key)\" of \"\(id)\" must be a relative path inside the worktree, without \"..\".")
                }
                checkText(s.prompt, allowed: .all, at: e, tree, r, error)
                if let command = s.command {
                    if tree.insideParallel(e.index) {
                        error(id, "Step \"\(id)\" runs a command and cannot run inside a parallel.")
                    }
                    checkText(command, allowed: .shell, at: e, tree, r, error)
                }
                for key in s.artifacts.keys.sorted() {
                    checkText(s.artifacts[key] ?? "", allowed: .pathOnly, at: e, tree, r, error)
                }
            case .command(let c):
                if tree.insideParallel(e.index) {
                    error(id, "Command \"\(id)\" cannot run inside a parallel.")
                }
                checkText(c.run, allowed: .shell, at: e, tree, r, error)
            case .review(let rv):
                if role(rv.role) == nil { error(id, "Review \"\(id)\" uses unknown role \"\(rv.role)\".") }
                for check in rv.checks {
                    guard let t = tree.firstIndex[check] else {
                        error(id, "Review \"\(id)\" checks unknown node \"\(check)\"."); continue
                    }
                    if !tree.entries[t].node.isRunnable {
                        error(id, "Review \"\(id)\" checks \"\(check)\", which produces no output.")
                    } else if !tree.isVisible(t, from: e.index) {
                        error(id, "Review \"\(id)\" checks \"\(check)\", which does not run before it.")
                    }
                }
            case .loop(let l):
                if !(1...50).contains(l.maxIterations) {
                    error(id, "Repeat \"\(id)\" has maxIterations \(l.maxIterations); it must be between 1 and 50.")
                }
                let of: String?
                switch l.stopCondition {
                case .verdict(_, let o)?, .containsText(_, let o)?: of = o
                default: of = nil
                }
                if let of {
                    let inBody = tree.firstIndex[of].map { $0 > e.index && $0 < e.subtreeEnd } ?? false
                    if !inBody { error(id, "Repeat \"\(id)\" stop condition names \"\(of)\", which is not a node in its body.") }
                }
            case .approval(let a):
                checkApproval(a, at: e, tree, error)
            case .sequence, .parallel:
                break
            }
        }
        return issues
    }

    /// The shape of node ids, recipe names and role ids: lowercase letters and digits, with single hyphens between them.
    public static func isValidID(_ id: String) -> Bool {
        id.range(of: "^[a-z0-9]+(-[a-z0-9]+)*$", options: .regularExpression) != nil
    }

    /// Whether an artifact path template is relative and has no `..` segment.
    static func isRelativeInside(_ path: String) -> Bool {
        !path.hasPrefix("/") && !path.split(separator: "/", omittingEmptySubsequences: false).contains("..")
    }

    /// Why `id` cannot name a node (bad shape or reserved), or nil when it can. Uniqueness is checked separately.
    public static func idProblem(_ id: String) -> String? {
        if !isValidID(id) {
            return "Node id \"\(id)\" is invalid; use lowercase letters and digits, with single hyphens between them."
        }
        if reservedIDs.contains(id) { return "Node id \"\(id)\" is reserved." }
        return nil
    }

    /// The references a prompt or command of `nodeID` may use: every reference the recipe could name, kept when
    /// `referenceProblem` (the validator's own rule) has nothing against it there. Inputs, `previous.output`, each
    /// node's output and verdict then its artifacts in recipe order, run values, loop values.
    public static func visibleReferences(in r: WorkflowRecipe, at nodeID: String,
                                         role: (String) -> WorkflowRole?) -> [TemplateRef] {
        let tree = Tree(r)
        guard let at = tree.firstIndex[nodeID] else { return [] }
        var candidates: [TemplateRef] = r.inputs.keys.sorted().map { .input($0) } + [.previousOutput]
        for e in tree.entries where tree.firstIndex[e.node.id] == e.index {
            if e.node.isRunnable { candidates += [.output(e.node.id), .verdict(e.node.id)] }
            if case .step(let s) = e.node {
                candidates += s.artifacts.keys.sorted().filter { tree.artifactOwner[$0] == e.index }.map { .artifact($0) }
            }
        }
        candidates += runKeys.sorted().map { .run($0) } + projectKeys.sorted().map { .project($0) }
            + loopKeys.sorted().map { .loop($0) }
        let entry = tree.entries[at]
        let shell: Bool
        if case .command = entry.node { shell = true } else { shell = false }
        return candidates.filter { referenceProblem($0, at: entry, shell: shell, tree, r) == nil }
    }

    /// The nodes a review at `nodeID` may name in `checks`: runnable nodes whose output it can see, in recipe order.
    public static func checkCandidates(for nodeID: String, in r: WorkflowRecipe) -> [String] {
        let tree = Tree(r)
        guard let at = tree.firstIndex[nodeID] else { return [] }
        return tree.entries.filter { e in
            e.node.isRunnable && e.node.id != nodeID && tree.firstIndex[e.node.id] == e.index && tree.isVisible(e.index, from: at)
        }.map(\.node.id)
    }

    /// The steps that run strictly before `nodeID` (not its ancestors, not in another branch of a parallel around it),
    /// in recipe order: the steps whose artifacts an approval there may list, and the steps it may send back.
    public static func stepsBefore(_ nodeID: String, in r: WorkflowRecipe) -> [StepNode] {
        let tree = Tree(r)
        return tree.firstIndex[nodeID].map(tree.stepsStrictlyBefore) ?? []
    }

    // MARK: - Checks

    /// What a text may reference: anything (a prompt), only the user's own values (a shell command), or only input,
    /// run and loop values (an artifact path).
    private enum Allowed { case all, shell, pathOnly }

    private static func checkText(_ text: String, allowed: Allowed, at e: Tree.Entry, _ tree: Tree,
                                  _ r: WorkflowRecipe, _ error: (String?, String) -> Void) {
        let id = e.node.id
        for ref in TemplateRenderer.references(in: text) {
            if allowed == .pathOnly {
                switch ref {
                case .run, .input, .loop: break
                default:
                    error(id, "Artifact path of \"\(id)\" may only use input, run and loop references.")
                    continue
                }
            }
            if let problem = referenceProblem(ref, at: e, shell: allowed == .shell, tree, r) { error(id, problem) }
        }
    }

    /// Why the text of the node at `e` cannot use `ref`, nil when it can: the one rule per kind of reference that both
    /// the validator and `visibleReferences` (the editor's Insert reference menu) follow. Outputs and verdicts of
    /// nodes later in an enclosing repeat's body are visible (their previous pass); artifacts must be declared by a step
    /// that runs strictly before.
    private static func referenceProblem(_ ref: TemplateRef, at e: Tree.Entry, shell: Bool, _ tree: Tree,
                                         _ r: WorkflowRecipe) -> String? {
        let id = e.node.id
        // An agent's reply is not to be run by a shell; inputs, run and project values are the user's own.
        if shell {
            switch ref {
            case .output, .previousOutput, .verdict:
                return "Agent output can't be used in a shell command: \"\(id)\" uses \(TemplateRenderer.template(ref))."
            default: break
            }
        }
        switch ref {
        case .input(let name):
            return r.inputs[name] == nil ? "\"\(id)\" references undeclared input \"\(name)\"." : nil
        case .previousOutput:
            return tree.previousOutputIsMeaningful(e.index)
                ? nil : "\"\(id)\" uses {{previous.output}}, but there is no previous node to read from."
        case .output(let target), .verdict(let target):
            guard let t = tree.firstIndex[target] else { return "\"\(id)\" references unknown node \"\(target)\"." }
            if !tree.entries[t].node.isRunnable {
                return "\"\(id)\" references \"\(target)\", which produces no output or verdict."
            }
            return tree.isVisible(t, from: e.index) ? nil : "\"\(id)\" references \"\(target)\", which does not run before it."
        case .artifact(let key):
            guard let owner = tree.artifactOwner[key] else { return "\"\(id)\" references undeclared artifact \"\(key)\"." }
            return tree.isStrictlyEarlier(owner, than: e.index)
                ? nil : "\"\(id)\" references artifact \"\(key)\", which is not declared by a node that runs before it."
        case .run(let key):
            return runKeys.contains(key) ? nil : "\"\(id)\" references unknown run value \"\(key)\"."
        case .project(let key):
            return projectKeys.contains(key) ? nil : "\"\(id)\" references unknown project value \"\(key)\"."
        case .loop(let key):
            if !loopKeys.contains(key) { return "\"\(id)\" references unknown loop value \"\(key)\"." }
            return tree.insideLoop(e.index) ? nil : "\"\(id)\" uses loop.\(key) outside a repeat."
        }
    }

    private static func checkApproval(_ a: ApprovalNode, at e: Tree.Entry, _ tree: Tree,
                                      _ error: (String?, String) -> Void) {
        let declared = Set(tree.stepsStrictlyBefore(e.index).flatMap(\.artifacts.keys))
        for name in a.artifacts where !declared.contains(name) {
            error(a.id, "Approval \"\(a.id)\" lists artifact \"\(name)\", which is not declared by an earlier step.")
        }
        guard let t = tree.firstIndex[a.reviseStep], case .step(let s) = tree.entries[t].node else {
            error(a.id, "Approval \"\(a.id)\" reviseStep \"\(a.reviseStep)\" is not a step.")
            return
        }
        if !tree.isStrictlyEarlier(t, than: e.index) {
            error(a.id, "Approval \"\(a.id)\" reviseStep \"\(a.reviseStep)\" does not run before the approval.")
        } else if Set(s.artifacts.keys).isDisjoint(with: a.artifacts) {
            error(a.id, "Approval \"\(a.id)\" reviseStep \"\(a.reviseStep)\" declares none of the approved artifacts.")
        }
    }

    // MARK: - Tree

    /// Pre-order flattening of the recipe with the structural queries the checks need.
    private struct Tree {
        struct Entry {
            var index: Int
            var node: WorkflowNode
            var parent: Int?        // flat index of the parent, nil at the root
            var position: Int       // index among its siblings
            var depth: Int          // root children are 1
            var subtreeEnd: Int     // exclusive flat end of this node's subtree
        }

        var entries: [Entry] = []
        var firstIndex: [String: Int] = [:]
        /// Artifact name → the flat index of the first step declaring it.
        var artifactOwner: [String: Int] = [:]

        init(_ r: WorkflowRecipe) {
            func walk(_ nodes: [WorkflowNode], parent: Int?, depth: Int) {
                for (pos, n) in nodes.enumerated() {
                    let i = entries.count
                    entries.append(Entry(index: i, node: n, parent: parent, position: pos, depth: depth, subtreeEnd: i + 1))
                    if firstIndex[n.id] == nil { firstIndex[n.id] = i }
                    walk(n.children, parent: i, depth: depth + 1)
                    entries[i].subtreeEnd = entries.count
                }
            }
            walk(r.steps, parent: nil, depth: 1)
            for e in entries {
                guard case .step(let s) = e.node else { continue }
                for key in s.artifacts.keys where artifactOwner[key] == nil { artifactOwner[key] = e.index }
            }
        }

        func ancestors(_ i: Int) -> [Int] {
            var out: [Int] = []
            var p = entries[i].parent
            while let q = p { out.append(q); p = entries[q].parent }
            return out.reversed()
        }

        func isAncestor(_ a: Int, of b: Int) -> Bool { a < b && b < entries[a].subtreeEnd }

        func insideParallel(_ i: Int) -> Bool {
            ancestors(i).contains { if case .parallel = entries[$0].node { return true } else { return false } }
        }

        func insideLoop(_ i: Int) -> Bool {
            ancestors(i).contains { if case .loop = entries[$0].node { return true } else { return false } }
        }

        /// True when the two nodes sit in different branches of the same parallel.
        func inDifferentBranches(_ a: Int, _ b: Int) -> Bool {
            let ca = ancestors(a) + [a], cb = ancestors(b) + [b]
            var k = 0
            while k < ca.count, k < cb.count, ca[k] == cb[k] { k += 1 }
            guard k > 0, k < ca.count, k < cb.count else { return false }
            if case .parallel = entries[ca[k - 1]].node { return true }
            return false
        }

        /// Whether `target` has run (or, inside a repeat body, ran in the previous pass) when `from` starts.
        func isVisible(_ target: Int, from: Int) -> Bool {
            if target == from || isAncestor(target, of: from) || inDifferentBranches(target, from) { return false }
            if target < from { return true }
            return ancestors(from).contains { a in
                if case .loop = entries[a].node { return isAncestor(a, of: target) }
                return false
            }
        }

        /// Strictly earlier in run order; loop-body "later" nodes do not count.
        func isStrictlyEarlier(_ target: Int, than from: Int) -> Bool {
            target < from && !isAncestor(target, of: from) && !inDifferentBranches(target, from)
        }

        func stepsStrictlyBefore(_ i: Int) -> [StepNode] {
            entries.compactMap { e in
                guard isStrictlyEarlier(e.index, than: i), case .step(let s) = e.node else { return nil }
                return s
            }
        }

        func previousOutputIsMeaningful(_ i: Int) -> Bool {
            let e = entries[i]
            if e.position == 0 { return false }
            if let p = e.parent, case .parallel = entries[p].node { return false }
            guard let prev = entries.first(where: { $0.parent == e.parent && $0.position == e.position - 1 }) else { return false }
            return prev.node.isRunnable
        }
    }
}

private extension WorkflowNode {
    var isRunnable: Bool {
        switch self {
        case .step, .command, .review: return true
        default: return false
        }
    }
}
