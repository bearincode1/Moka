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
                        Self.setNeedsUser(&r, .loopCap)
                    }
                    throw WalkStop.awaitingUser(.loopCap) // the user's choice starts a new walker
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
        } catch let error where Self.endsWalk(error) {
            throw error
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
            Self.setNeedsUser(&r, .loopCap)
        }
        throw WalkStop.awaitingUser(.loopCap)
    }

    /// Sets the run waiting for the user, except in a parallel branch: there the parallel does once its other branches
    /// settle, so the run reads running while they work.
    static func setNeedsUser(_ r: inout WorkflowRun, _ reason: NeedsUserReason) {
        if !ParallelBranch.active { r.status = .needsUser(reason) }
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

    // MARK: - Parallel

    /// Runs the branches concurrently, each keyed under the parallel's key with no previous node, and joins them by the
    /// node's policy. `all`: the first branch failure fails the node; `any`: the first branch success completes it;
    /// either cancels the branches still working. `allSettled`: waits for every branch and fails if any failed. A
    /// branch left waiting for the user cancels nothing: once the others settle the run waits for the user, unless the
    /// node failed (that branch is then cancelled). A failure's message lists each failed branch's error in branch
    /// order, separated by "; ".
    ///
    /// Replay: a re-walk runs the branches again; finished ones pass over (their nodes are done).
    func executeParallel(_ node: ParallelNode, key: String, run id: UUID, loop: (Int, Int)?) async throws {
        updateExecution(id, key: key, nodeID: node.id) { e in
            e.state = .running
            if e.startedAt == nil { e.startedAt = now() }
            e.endedAt = nil
            e.error = nil
        }
        let outcome = try await join(node, key: key, run: id, loop: loop)
        try Task.checkCancellation() // stopped while the cancelled branches unwound: `stop` owns the run's state
        switch outcome {
        case .done:
            updateExecution(id, key: key, nodeID: node.id) { $0.state = .done; $0.endedAt = now() }
        case .failed(let message):
            updateExecution(id, key: key, nodeID: node.id, event: ("└ \(node.id) failed · \(message)", "error")) { e in
                e.state = .failed
                e.error = message
                e.endedAt = now()
            }
            throw RunnerError.nodeFailed(nodeID: node.id, message: message)
        case .awaitingUser(let reason):
            update(id) { Self.setNeedsUser(&$0, reason) }
            throw WalkStop.awaitingUser(reason)
        }
    }

    /// Runs every branch in a task group and applies the join policy as branches end. Only the walker's cancellation
    /// (or a branch superseded the same way) is thrown; branch errors are collected.
    private func join(_ node: ParallelNode, key: String, run id: UUID, loop: (Int, Int)?) async throws -> JoinOutcome {
        let branchKeys = node.branches.map { "\(key)/\($0.id)" }
        return try await withThrowingTaskGroup(of: (Int, Error?).self) { group in
            for (i, branch) in node.branches.enumerated() {
                group.addTask { @MainActor in
                    do {
                        try await ParallelBranch.$active.withValue(true) {
                            try await self.execute(branch, prefix: key, previousID: nil, run: id, loop: loop)
                        }
                        return (i, nil)
                    } catch {
                        return (i, error)
                    }
                }
            }
            var open = Set(node.branches.indices) // branches that have not ended
            var waiting: [Int: NeedsUserReason] = [:]
            var failures: [Int: Error] = [:]
            var decided: JoinOutcome?
            let failure = { () -> JoinOutcome in
                .failed(failures.sorted { $0.key < $1.key }.map { Self.message($0.value) }.joined(separator: "; "))
            }
            while let (i, error) = try await group.next() {
                try Task.checkCancellation()
                open.remove(i)
                guard decided == nil else { continue } // a cancelled branch unwinding
                switch error {
                case nil:
                    if node.joinPolicy == .any { decided = .done }
                case WalkStop.awaitingUser(let reason)?:
                    waiting[i] = reason
                case is CancellationError:
                    throw CancellationError() // superseded
                case let error?:
                    failures[i] = error
                    if node.joinPolicy == .all { decided = failure() }
                }
                if decided != nil {
                    group.cancelAll()
                    cancelBranches(open.union(waiting.keys).sorted().map { branchKeys[$0] }, of: node, run: id)
                }
            }
            if let decided { return decided }
            // Every branch ended without an early decision: none succeeded under `any`, none failed under `all`.
            if !failures.isEmpty, node.joinPolicy == .allSettled || waiting.isEmpty {
                cancelBranches(waiting.keys.sorted().map { branchKeys[$0] }, of: node, run: id)
                return failure()
            }
            if let first = waiting.keys.min(), let reason = waiting[first] { return .awaitingUser(reason) }
            return .done
        }
    }

    /// Settles branches the join no longer needs, whose tasks it cancelled, as `stop` does for a run: their sessions
    /// are cancelled, their launches and turns let go of (so a session that starts late is cancelled and a late turn
    /// changes nothing) and their busy executions saved cancelled; a run that waited only on them reads running. An
    /// unwinding branch changes nothing after this.
    private func cancelBranches(_ keys: [String], of node: ParallelNode, run id: UUID) {
        let within = { (k: String) in keys.contains { k == $0 || k.hasPrefix("\($0)/") || k.hasPrefix("\($0)[") } }
        guard let run = run(id) else { return }
        let busy = run.executions.values.filter { Self.busy.contains($0.state) && within($0.key) }
        for e in busy {
            launches[ExecutionRef(run: id, key: e.key)] = nil
            if let sid = e.sessionID { sessions.cancel(sid) }
        }
        for (sid, w) in waiters where w.ref.run == id && within(w.ref.key) { endTurn(sid, .failure(CancellationError())) }
        guard !busy.isEmpty else { return }
        let ids = keys.compactMap { $0.split(separator: "/").last }.joined(separator: ", ")
        let t = now()
        update(id, event: ("└ \(node.id) cancelled \(ids)", "warn")) { r in
            Self.settleBusyExecutions(&r, as: .cancelled, at: t, where: within)
            Self.endSessionWait(&r)
        }
    }

    private static func message(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

/// How a parallel's branches joined.
private enum JoinOutcome {
    case done
    case failed(String)
    case awaitingUser(NeedsUserReason)
}

/// Whether the current task runs a parallel branch.
private enum ParallelBranch {
    @TaskLocal static var active = false
}
