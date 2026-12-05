import Foundation

public enum NewNodeKind: Sendable { case step, review, command, approval, loop, parallel }

public enum RecipeEditError: Error, Equatable {
    case unknownID(String)
    case invalidID(String, message: String)
    case duplicateID(String)
    case moveIntoOwnDescendant(String)
    case nonContiguousWrap
    case notAContainer(String)
    case invalidTarget(String)
}

/// Pure tree edits behind the outline editor. Operations that throw leave the recipe unchanged.
public enum RecipeEditing {
    public static func newNode(_ kind: NewNodeKind, in r: WorkflowRecipe) -> WorkflowNode {
        let word: String
        switch kind {
        case .step: word = "step"
        case .review: word = "review"
        case .command: word = "command"
        case .approval: word = "approval"
        case .loop: word = "loop"
        case .parallel: word = "parallel"
        }
        let used = Set(r.allNodes.map(\.id))
        var n = 1
        while used.contains("\(word)-\(n)") { n += 1 }
        let id = "\(word)-\(n)"
        switch kind {
        case .step: return .step(StepNode(id: id, role: "coder", prompt: ""))
        case .review: return .review(ReviewNode(id: id, role: "reviewer"))
        case .command: return .command(CommandNode(id: id, run: ""))
        case .approval: return .approval(ApprovalNode(id: id, artifacts: [], reviseStep: ""))
        case .loop: return .loop(RepeatNode(id: id, steps: [], maxIterations: 3))
        case .parallel: return .parallel(ParallelNode(id: id, branches: []))
        }
    }

    /// `after` names the sibling to insert behind; `inside` names the container to insert into (nil = root).
    /// With neither, the node is appended at the end of the root. Inside a parallel the node becomes a new branch.
    public static func insert(_ n: WorkflowNode, after: String?, inside: String?, in r: inout WorkflowRecipe) throws {
        var taken = Set(r.allNodes.map(\.id))
        for id in n.allNodes().map(\.id) {
            if let problem = RecipeValidator.idProblem(id) { throw RecipeEditError.invalidID(id, message: problem) }
            if !taken.insert(id).inserted { throw RecipeEditError.duplicateID(id) }
        }
        var parent = inside
        if let after {
            guard let loc = locate(after, in: r.steps, parent: nil) else { throw RecipeEditError.unknownID(after) }
            if let inside, inside != loc.parent { throw RecipeEditError.invalidTarget(after) }
            parent = loc.parent
        }
        var copy = r
        try withChildren(of: parent, in: &copy.steps) { list in
            if let after, let i = list.firstIndex(where: { $0.id == after }) {
                list.insert(n, at: i + 1)
            } else {
                list.append(n)
            }
        }
        r = copy
    }

    /// `index` is a position in the target's children as they are before the move; it is clamped.
    public static func move(_ id: String, toParent: String?, index: Int, in r: inout WorkflowRecipe) throws {
        guard let node = r.node(id) else { throw RecipeEditError.unknownID(id) }
        if let toParent {
            guard let target = r.node(toParent) else { throw RecipeEditError.unknownID(toParent) }
            if node.find(toParent) != nil { throw RecipeEditError.moveIntoOwnDescendant(id) }
            if !target.isContainer { throw RecipeEditError.invalidTarget(toParent) }
        }
        guard let origin = locate(id, in: r.steps, parent: nil) else { throw RecipeEditError.unknownID(id) }
        var copy = r
        _ = remove(id, from: &copy.steps)
        var at = index
        if origin.parent == toParent, origin.index < at { at -= 1 }
        try withChildren(of: toParent, in: &copy.steps) { list in
            list.insert(node, at: min(max(at, 0), list.count))
        }
        r = copy
    }

    /// Removes the subtree. References to it elsewhere stay; the validator reports them.
    public static func delete(_ id: String, in r: inout WorkflowRecipe) {
        _ = remove(id, from: &r.steps)
    }

    /// Inserts a copy right after the original and returns the copy's id; nil when `id` is unknown.
    /// Every id in the copy is fresh, and references inside the copy to nodes of the copy point at the copies.
    @discardableResult
    public static func duplicate(_ id: String, in r: inout WorkflowRecipe) -> String? {
        guard let original = r.node(id), let loc = locate(id, in: r.steps, parent: nil) else { return nil }
        var taken = Set(r.allNodes.map(\.id))
        var map: [String: String] = [:]
        for old in original.allNodes().map(\.id) {
            var candidate = "\(old)-copy", n = 2
            while taken.contains(candidate) { candidate = "\(old)-copy-\(n)"; n += 1 }
            taken.insert(candidate)
            map[old] = candidate
        }
        let copy = original.applying(map)
        do {
            try withChildren(of: loc.parent, in: &r.steps) { $0.insert(copy, at: loc.index + 1) }
        } catch {
            return nil
        }
        return copy.id
    }

    /// Replaces the contiguous sibling run `ids` with a new loop or parallel holding them. Returns the container id.
    public static func wrap(_ ids: [String], in kind: NewNodeKind, in r: inout WorkflowRecipe) throws -> String {
        guard kind == .loop || kind == .parallel else { throw RecipeEditError.invalidTarget(String(describing: kind)) }
        guard let first = ids.first else { throw RecipeEditError.nonContiguousWrap }
        guard let loc = locate(first, in: r.steps, parent: nil) else { throw RecipeEditError.unknownID(first) }
        for id in ids where r.node(id) == nil { throw RecipeEditError.unknownID(id) }
        let container = newNode(kind, in: r)
        var copy = r
        try withChildren(of: loc.parent, in: &copy.steps) { list in
            let range = loc.index..<(loc.index + ids.count)
            guard range.upperBound <= list.count, list[range].map(\.id) == ids else {
                throw RecipeEditError.nonContiguousWrap
            }
            let wrapped = Array(list[range])
            list.replaceSubrange(range, with: [container.withChildren(wrapped)])
        }
        r = copy
        return container.id
    }

    /// Puts a container's children in its place; a parallel contributes its branches in order.
    /// Unwrapping a loop that is itself a parallel branch turns each of its children into a separate (concurrent) branch.
    public static func unwrap(_ id: String, in r: inout WorkflowRecipe) throws {
        guard let node = r.node(id) else { throw RecipeEditError.unknownID(id) }
        guard node.isContainer, let loc = locate(id, in: r.steps, parent: nil) else { throw RecipeEditError.notAContainer(id) }
        var copy = r
        try withChildren(of: loc.parent, in: &copy.steps) { $0.replaceSubrange(loc.index...loc.index, with: node.children) }
        r = copy
    }

    /// Renames a node and every reference to it: `{{id.output}}`, `{{id.verdict}}`, `{{steps.id.output}}`,
    /// stop conditions and approval `reviseStep`.
    public static func rename(_ id: String, to new: String, in r: inout WorkflowRecipe) throws {
        guard r.node(id) != nil else { throw RecipeEditError.unknownID(id) }
        guard new != id else { return }
        if let problem = RecipeValidator.idProblem(new) { throw RecipeEditError.invalidID(new, message: problem) }
        if r.node(new) != nil { throw RecipeEditError.duplicateID(new) }
        r.steps = r.steps.map { $0.applying([id: new]) }
    }

    /// Swaps in `n` for the node with the same id; does nothing when there is none.
    public static func replace(_ n: WorkflowNode, in r: inout WorkflowRecipe) {
        func swap(_ nodes: inout [WorkflowNode]) -> Bool {
            for i in nodes.indices {
                if nodes[i].id == n.id { nodes[i] = n; return true }
                var kids = nodes[i].children
                if swap(&kids) { nodes[i] = nodes[i].withChildren(kids); return true }
            }
            return false
        }
        _ = swap(&r.steps)
    }

    // MARK: - Tree plumbing

    /// The node's parent (nil = root) and its index among the parent's children.
    static func locate(_ id: String, in nodes: [WorkflowNode], parent: String? = nil) -> (parent: String?, index: Int)? {
        for (i, n) in nodes.enumerated() {
            if n.id == id { return (parent, i) }
            if let found = locate(id, in: n.children, parent: n.id) { return found }
        }
        return nil
    }

    /// Runs `body` on the children list of `parent` (nil = root). Throws `unknownID` / `invalidTarget` when
    /// there is no such container.
    private static func withChildren(of parent: String?, in nodes: inout [WorkflowNode],
                                     _ body: (inout [WorkflowNode]) throws -> Void) throws {
        guard let parent else { try body(&nodes); return }
        func visit(_ list: inout [WorkflowNode]) throws -> Bool {
            for i in list.indices {
                if list[i].id == parent {
                    guard list[i].isContainer else { throw RecipeEditError.invalidTarget(parent) }
                    var kids = list[i].children
                    try body(&kids)
                    list[i] = list[i].withChildren(kids)
                    return true
                }
                var kids = list[i].children
                if try visit(&kids) { list[i] = list[i].withChildren(kids); return true }
            }
            return false
        }
        if try !visit(&nodes) { throw RecipeEditError.unknownID(parent) }
    }

    private static func remove(_ id: String, from nodes: inout [WorkflowNode]) -> Bool {
        if let i = nodes.firstIndex(where: { $0.id == id }) { nodes.remove(at: i); return true }
        for i in nodes.indices {
            var kids = nodes[i].children
            if remove(id, from: &kids) { nodes[i] = nodes[i].withChildren(kids); return true }
        }
        return false
    }
}

extension WorkflowNode {
    /// Sequence, parallel and repeat nodes hold other nodes.
    var isContainer: Bool {
        switch self {
        case .sequence, .parallel, .loop: return true
        case .step, .approval, .command, .review: return false
        }
    }
}

private extension WorkflowNode {
    func withChildren(_ kids: [WorkflowNode]) -> WorkflowNode {
        switch self {
        case .sequence(var n): n.steps = kids; return .sequence(n)
        case .parallel(var n): n.branches = kids; return .parallel(n)
        case .loop(var n): n.steps = kids; return .loop(n)
        case .step, .approval, .command, .review: return self
        }
    }

    /// Renames ids and every reference to them (templates, stop conditions, `reviseStep`) per `map`, recursively.
    func applying(_ map: [String: String]) -> WorkflowNode {
        func name(_ id: String) -> String { map[id] ?? id }
        func text(_ s: String) -> String { TemplateRenderer.renamingNodes(in: s, map) }
        let kids = children.map { $0.applying(map) }
        switch self {
        case .step(var n):
            n.id = name(n.id); n.prompt = text(n.prompt)
            n.artifacts = n.artifacts.mapValues(text)
            return .step(n)
        case .command(var n):
            n.id = name(n.id); n.run = text(n.run)
            return .command(n)
        case .review(var n):
            n.id = name(n.id)
            return .review(n)
        case .approval(var n):
            n.id = name(n.id); n.reviseStep = name(n.reviseStep)
            return .approval(n)
        case .sequence(var n):
            n.id = name(n.id); n.steps = kids
            return .sequence(n)
        case .parallel(var n):
            n.id = name(n.id); n.branches = kids
            return .parallel(n)
        case .loop(var n):
            n.id = name(n.id); n.steps = kids
            switch n.stopCondition {
            case .verdict(let v, let of)?: n.stopCondition = .verdict(v, of: of.map(name))
            case .containsText(let t, let of)?: n.stopCondition = .containsText(t, of: of.map(name))
            default: break
            }
            return .loop(n)
        }
    }
}
