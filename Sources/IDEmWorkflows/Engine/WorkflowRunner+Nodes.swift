import Foundation

/// Container and gate nodes beyond `sequence` and `step`.
extension WorkflowRunner {
    // MARK: - Repeat

    /// Runs the body pass after pass (prefix `<key>[n]`) until the stop condition matches, then applies
    /// `onMaxIterations` at the cap.
    ///
    /// Replay: the execution's `pass` is the pass in progress, or the last one evaluated. It moves to the next pass in
    /// the same save that records an evaluation that goes on (or in `runAnotherPass`), so a re-walk continues the
    /// stored pass (its finished body nodes pass over) and never evaluates a pass twice. A repeat waiting at its cap
    /// keeps `needs == .loopCap` through interruption and stop, so a re-walk returns to the cap without another pass.
    func executeRepeat(_ node: RepeatNode, key: String, run id: UUID) async throws {
        if run(id)?.executions[key]?.needs == .loopCap { return try waitAtCap(node, key: key, run: id) }
        do {
            let first = run(id)?.executions[key]?.pass == nil
            updateExecution(id, key: key, nodeID: node.id, event: first ? ("● \(node.id) pass 1", "info") : nil) { e in
                e.state = .running
                if e.pass == nil { e.pass = 1 }
                if e.startedAt == nil { e.startedAt = now() }
                e.endedAt = nil
                e.error = nil
            }
            while true {
                guard let e = run(id)?.executions[key], let pass = e.pass else { throw CancellationError() }
                let cap = node.maxIterations + e.extraPasses
                try await walk(node.steps, prefix: "\(key)[\(pass)]", run: id, loop: (pass, cap))
                try Task.checkCancellation()
                guard let current = run(id) else { throw CancellationError() }
                let outcome = evaluate(node, key: key, pass: pass, in: current)
                if outcome.stops || (node.stopCondition == nil && pass >= cap) {
                    let event = "└ \(node.id) done after \(pass) \(pass == 1 ? "pass" : "passes")"
                    return update(id, event: (event, "ok")) { r in
                        Self.markRepeatDone(&r, key: key, nodeID: node.id, verdict: outcome.verdict, at: now())
                    }
                }
                if pass < cap {
                    updateExecution(id, key: key, nodeID: node.id, event: ("● \(node.id) pass \(pass + 1)", "info")) { e in
                        e.verdict = outcome.verdict
                        e.pass = pass + 1
                    }
                    continue
                }
                let reached = "\(node.id) reached its cap of \(cap) passes"
                switch node.onMaxIterations {
                case .pause:
                    update(id, event: (reached, "warn")) { r in
                        r.executions[key]?.verdict = outcome.verdict
                        r.executions[key]?.state = .needsUser
                        r.executions[key]?.needs = .loopCap
                        r.status = .needsUser(.loopCap)
                    }
                    // Ends this walker as cancellation does: the run's state is saved, and every container passes
                    // cancellation through without marking itself failed. The user's choice starts a new walker.
                    throw CancellationError()
                case .continueRun:
                    return update(id, event: ("└ \(reached) · continuing", "warn")) { r in
                        Self.markRepeatDone(&r, key: key, nodeID: node.id, verdict: outcome.verdict, at: now())
                    }
                case .abort:
                    updateExecution(id, key: key, nodeID: node.id, event: ("└ \(reached)", "error")) { e in
                        e.verdict = outcome.verdict
                        e.state = .failed
                        e.error = reached
                        e.endedAt = now()
                    }
                    throw RunnerError.capReached(reached)
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if run(id)?.executions[key]?.state != .failed { // not already failed at its cap
                updateExecution(id, key: key, nodeID: node.id) { $0.state = .failed; $0.endedAt = now() }
            }
            throw error
        }
    }

    /// A repeat that was waiting at its cap when the run was interrupted or stopped: waits there again.
    private func waitAtCap(_ node: RepeatNode, key: String, run id: UUID) throws {
        update(id, event: ("\(node.id) is at its cap", "warn")) { r in
            r.executions[key]?.state = .needsUser
            r.executions[key]?.endedAt = nil
            r.status = .needsUser(.loopCap)
        }
        throw CancellationError() // see the cap in `executeRepeat`
    }

    /// Marks the repeat done with its outcome verdict and makes it the latest execution of its node.
    static func markRepeatDone(_ r: inout WorkflowRun, key: String, nodeID: String, verdict: Verdict?, at t: Date) {
        r.executions[key]?.state = .done
        r.executions[key]?.needs = nil
        r.executions[key]?.verdict = verdict
        r.executions[key]?.endedAt = t
        r.latest[nodeID] = key
    }

    /// Whether the pass met the stop condition, and the verdict of the condition's `of` node (default: the last body
    /// node) in that pass.
    private func evaluate(_ node: RepeatNode, key: String, pass: Int, in run: WorkflowRun) -> (stops: Bool, verdict: Verdict?) {
        let ofID: String?
        switch node.stopCondition {
        case .verdict(_, let of)?, .containsText(_, let of)?: ofID = of ?? node.steps.last?.id
        case .fileCheck?, nil: ofID = node.steps.last?.id
        }
        // The `of` node's latest execution, when it ran in this pass.
        let ofKey = ofID.flatMap { run.latest[$0] }.flatMap { $0.hasPrefix("\(key)[\(pass)]/") ? $0 : nil }
        let verdict = ofKey.flatMap { run.executions[$0]?.verdict }
        let stops: Bool
        switch node.stopCondition {
        case .verdict(let wanted, _)?:
            stops = verdict == wanted
        case .containsText(let text, _)?:
            stops = ofKey.flatMap { store.output(run: run.id, key: $0) }?.contains(text) ?? false
        case .fileCheck(let path, let jsonPath, let value)?:
            let url = run.worktree.map { URL(fileURLWithPath: $0).appendingPathComponent(path) }
            stops = url.flatMap { try? Data(contentsOf: $0) }.map { Self.jsonMatches($0, jsonPath: jsonPath, value: value) } ?? false
        case nil:
            stops = false
        }
        return (stops, verdict)
    }

    /// Whether the JSON document's value at `jsonPath` equals `value` (deeply), or one of its elements when `value` is
    /// an array. The path is dotted keys with an optional `$.` prefix; a segment that is a number indexes an array
    /// (`$.items.0.done`). Invalid JSON or a missing value does not match.
    static func jsonMatches(_ data: Data, jsonPath: String, value: JSONValue) -> Bool {
        guard var current = try? JSONDecoder().decode(JSONValue.self, from: data) else { return false }
        var path = Substring(jsonPath)
        if path == "$" { path = "" } else if path.hasPrefix("$.") { path = path.dropFirst(2) }
        let segments = path.isEmpty ? [] : path.split(separator: ".", omittingEmptySubsequences: false)
        for segment in segments {
            switch current {
            case .object(let fields):
                guard let next = fields[String(segment)] else { return false }
                current = next
            case .array(let items):
                guard let i = Int(segment), items.indices.contains(i) else { return false }
                current = items[i]
            default:
                return false
            }
        }
        if case .array(let options) = value { return options.contains(current) }
        return current == value
    }
}
