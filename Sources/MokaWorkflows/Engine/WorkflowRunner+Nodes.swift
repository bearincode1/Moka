import Foundation
import MokaAgents
import MokaCodeReview
import MokaCore

/// Container, gate, command and review nodes: everything beyond `sequence` and `step`.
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
        // What the worktree was like when the last pass ended, for a loop whose agents change files.
        var before: String?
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
                // A pass that changed nothing leaves the next one the same work and the same outcome.
                let after = pass < cap || before != nil ? await state(of: node, run: current) : nil
                try Task.checkCancellation()
                let changedNothing = pass < cap && after != nil && after == before
                before = after
                if pass < cap, !changedNothing {
                    updateExecution(id, key: key, nodeID: node.id, event: ("● \(node.id) pass \(pass + 1)", "info")) { e in
                        e.verdict = outcome.verdict
                        e.pass = pass + 1
                    }
                    continue
                }
                let reached = changedNothing ? "\(node.id) changed nothing in pass \(pass)"
                    : "\(node.id) reached its cap of \(cap) passes"
                switch node.onMaxIterations {
                case .pause:
                    update(id, event: (reached, "warn")) { r in
                        r.executions[key]?.verdict = outcome.verdict
                        r.executions[key]?.state = .needsUser
                        r.executions[key]?.needs = .loopCap
                        r.executions[key]?.changedNothing = changedNothing ? true : nil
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

    /// What a loop's passes work on: the worktree's files and the run's own folder, which the repository may ignore. Nil
    /// when no agent in the loop changes files (a command tried again may well come out differently) or it is not known.
    private func state(of node: RepeatNode, run: WorkflowRun) async -> String? {
        guard let worktree = run.worktree,
              writes(.loop(node), run) || node.steps.contains(where: { n in
                  n.allNodes().contains { if case .step(let s) = $0 { return !s.artifacts.isEmpty } else { return false } }
              }),
              let tree = await git.fingerprint(worktree: worktree) else { return nil }
        let dir = URL(fileURLWithPath: worktree).appendingPathComponent(Self.runDir(run.slug))
        let files = (FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .sorted { $0.path < $1.path }
        return ([tree] + files.compactMap { url in
            (try? Data(contentsOf: url)).map { url.lastPathComponent + Self.sha256($0) }
        }).joined(separator: "\n")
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
        case .done(let winner):
            // The verdict of the branches in this pass (under `any`, the winner's); a loop may stop on it.
            let branches = winner.map { [node.branches[$0]] } ?? node.branches
            let verdict = run(id).flatMap { r in
                Self.parallelVerdict(branches.map { r.executions["\(key)/\($0.id)"]?.verdict })
            }
            update(id) { r in
                r.executions[key]?.state = .done
                r.executions[key]?.verdict = verdict
                r.executions[key]?.endedAt = now()
                r.latest[node.id] = key
            }
        case .failed(let message):
            updateExecution(id, key: key, nodeID: node.id, event: ("└ \(node.id) failed · \(message)", "error")) { e in
                e.state = .failed
                e.error = message
                e.endedAt = now()
            }
            throw RunnerError.nodeFailed(nodeID: node.id, message: message)
        case .awaitingUser(let reason):
            // A gate in a branch left write protection to the branches still working; none is now.
            let gateWaits = run(id)?.executions.values.contains {
                $0.key.hasPrefix("\(key)/") && $0.state == .needsUser && $0.needs == .approval
            } == true
            if gateWaits, !ParallelBranch.active {
                do { try await ensureWritable(id, true) } catch is CancellationError { throw CancellationError() } catch {
                    log.error("Could not make the worktree writable: \(error.localizedDescription)")
                }
            }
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
                    if node.joinPolicy == .any { decided = .done(winner: i) }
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
            return .done(winner: nil)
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

    /// A completed parallel's verdict from its branches' verdicts: changes requested if any branch requested them,
    /// else failed if any failed, else approved if any approved, else passed if any passed; nil when none gave one.
    static func parallelVerdict(_ verdicts: [Verdict?]) -> Verdict? {
        for v in [Verdict.changesRequested, .failed, .approved, .passed] where verdicts.contains(v) { return v }
        return nil
    }

    private static func message(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    // MARK: - Approval

    /// Asks the user to approve the gate's artifacts: stores revision `r<N>` of each (N = its revision count + 1),
    /// makes the worktree writable (the user may edit them; in a parallel branch the parallel does once its other
    /// branches settle) and leaves the run waiting. Changes the user requested are made first (`revise`).
    ///
    /// Replay: `asked` records that the revisions are stored, so a gate asked again after an interruption or a stop
    /// stores none. `approve` and `requestChanges` answer the gate and start a new walker.
    func executeApproval(_ node: ApprovalNode, key: String, run id: UUID) async throws {
        let ref = ExecutionRef(run: id, key: key)
        if let feedback = run(id)?.executions[key]?.pendingFeedback {
            try await revise(node, key: key, feedback: feedback, run: id)
        }
        if !ParallelBranch.active {
            do { try await ensureWritable(id, true) } catch {
                if error is CancellationError { throw error }
                throw failNode(ref, nodeID: node.id, error.localizedDescription)
            }
        }
        try Task.checkCancellation()
        guard let run = run(id) else { throw CancellationError() }
        let asked = run.executions[key]?.asked == true
        var stored: [(name: String, revision: Int)] = []
        var firstText: String?
        if !asked {
            for name in node.artifacts {
                guard let url = Self.artifactURL(run, name), let text = try? String(contentsOf: url, encoding: .utf8) else {
                    throw failNode(ref, nodeID: node.id, "\(name) is missing")
                }
                let n = (run.revisions[name] ?? 0) + 1
                do { try store.writeRevision(text, run: id, artifact: name, revision: n) } catch {
                    throw failNode(ref, nodeID: node.id, "Could not save \(name) r\(n): \(error.localizedDescription)")
                }
                stored.append((name, n))
                if firstText == nil { firstText = text }
            }
        }
        // A new revision of a run reviewed in a draft PR is published there; a gate asked before (a replay) is not.
        // Reviews and comments made after the last round was answered (while the step revised) were not acted on: they
        // count in this round. What earlier rounds saw stays seen, even if this read fails.
        var published: (url: String, seen: [String])?
        var publishFailed: String?
        let previous = run.executions[key]
        let answeredAt = previous?.specPR != nil ? previous?.specAnsweredAt : nil
        if run.specReviewInPR == true, let text = firstText, let revision = stored.first?.revision {
            do {
                guard let publisher = specPublisher else { throw SpecPublishUnavailable() }
                published = try await publisher.publishSpec(
                    run: run, title: SpecReview.requestTitle(run), body: SpecReview.requestBody(firstArtifact: text),
                    message: SpecReview.commitMessage(run, revision: revision), seenBefore: answeredAt)
            } catch {
                if error is CancellationError { throw error }
                publishFailed = error.localizedDescription
                update(id, event: ("Could not open the draft PR: \(error.localizedDescription)", "warn")) { _ in }
            }
            try Task.checkCancellation()
        }
        let roundStart = now()
        let detail = stored.isEmpty ? "" : " · " + stored.map { "\($0.name) r\($0.revision)" }.joined(separator: ", ")
        update(id, event: ("\(node.id) is waiting for approval\(detail)", "warn")) { r in
            for s in stored { r.revisions[s.name] = s.revision }
            var e = r.executions[key] ?? NodeExecution(key: key, nodeID: node.id)
            if let published {
                let kept = e.specPR == published.url ? e.specSeenReviews ?? [] : []
                e.specPR = published.url
                e.specSeenReviews = Set(kept + published.seen).sorted()
                e.specRoundStart = answeredAt ?? roundStart
                e.specPublishError = nil
            } else if let publishFailed {
                // This revision is not in the PR: the gate waits locally until Retry publishes it.
                e.specPR = nil; e.specSeenReviews = nil; e.specRoundStart = nil
                e.specPublishError = publishFailed
            }
            if stored.isEmpty == false { e.specAnsweredAt = nil }
            e.state = .needsUser
            e.needs = .approval
            e.asked = true
            e.error = nil
            e.endedAt = nil
            if e.startedAt == nil { e.startedAt = now() }
            r.executions[key] = e
            Self.setNeedsUser(&r, .approval)
        }
        throw WalkStop.awaitingUser(.approval)
    }

    /// Has the revise step make the changes the user requested: sends `StepText.revise` to the step's latest session,
    /// or, when that session is gone or failed, starts a new one with the step's prompt as sent plus that text. The
    /// worktree is protected by the step's role meanwhile. When the turn ends, a read-only step's reply replaces its
    /// artifact and its output; a write step's artifacts must exist. The gate records the session while the turn runs
    /// (a stop cancels it), and a new session becomes the step's.
    ///
    /// The text is sent only to a settled session: one still busy with an earlier turn (the user's, or one a stop
    /// cancelled that the agent has not ended yet) is waited on first, through the same turn waiter, and that turn's
    /// reply is discarded. If it waits for the user meanwhile, the gate reads waiting for the session (the run Needs
    /// you · session waiting) until it works again; if it fails or is gone, a new session is started instead.
    ///
    /// Replay: a turn interrupted (suspend, quit) with its session recorded is waited on while the session works or
    /// waits, and its reply is taken when it finished with one (`canAdopt`: not cut short by a quit), as `adoptSession`
    /// does for a step; the session is recorded only once the send returned, so no reply baseline is needed. Any other
    /// recorded turn (cut short by a quit, stopped, failed, retried) is dropped and the text is sent again, as is a turn
    /// interrupted before its session was recorded.
    private func revise(_ node: ApprovalNode, key: String, feedback: String, run id: UUID) async throws {
        let ref = ExecutionRef(run: id, key: key)
        let token = UUID()
        launches[ref] = token
        let fail = { (message: String) in self.failNode(ref, nodeID: node.id, message) }

        guard let run = run(id) else { throw CancellationError() }
        guard case .step(let step)? = run.recipe.node(node.reviseStep), let stepKey = run.latest[step.id],
              let stepExecution = run.executions[stepKey] else { throw fail("\(node.reviseStep) has not run") }
        guard let role = self.role(step.role, of: run) else { throw fail("Unknown role \(step.role)") }
        guard let agent = run.agents[LaunchPlanner.stepKey(step.id)] ?? run.agents[step.role] else {
            throw fail("No agent resolved for role \(step.role)")
        }
        guard let worktree = run.worktree else { throw fail("The run has no worktree") }
        let edited = node.artifacts.filter { name in
            guard let n = run.revisions[name], let asked = store.revision(run: id, artifact: name, revision: n),
                  let url = Self.artifactURL(run, name), let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
            return text != asked
        }.compactMap { run.artifacts[$0] }
        let text = StepText.revise(artifacts: node.artifacts, feedback: feedback, edited: edited)

        do { try await ensureWritable(id, role.access == .write) } catch {
            guard launches[ref] == token, !(error is CancellationError) else { throw CancellationError() }
            throw fail(error.localizedDescription)
        }
        guard launches[ref] == token, !Task.isCancelled else { throw CancellationError() }

        let gate = self.run(id)?.executions[key]
        let adopted = gate?.state == .interrupted ? gate?.sessionID.flatMap { canAdopt($0) ? $0 : nil } : nil
        updateExecution(id, key: key, nodeID: node.id, event: ("● \(step.id) revising for \(node.id)", "info")) { e in
            e.state = .running
            e.needs = nil
            e.error = nil
            e.endedAt = nil
            e.sessionID = adopted // a turn not adopted is sent again
        }
        let claim = { (sid: UUID, isNew: Bool) -> Bool in
            self.claimSession(sid, ref: ref, token: token) { sid in
                self.recordRevise(sid, isNew: isNew, gate: key, step: step.id, stepKey: stepKey, run: id)
            }
        }
        let sid: UUID
        let begun: Bool
        if let adopted {
            (sid, begun) = (adopted, true) // sent before an interruption: its turn is under way or over
        } else if let existing = try await settledSession(stepExecution.sessionID, ref: ref, token: token, nodeID: step.id) {
            await sessions.send(existing, prompt: text)
            guard claim(existing, false) else { throw CancellationError() }
            (sid, begun) = (existing, false)
        } else {
            let prompt = (store.prompt(run: id, key: stepKey) ?? "") + "\n\n" + text
            let paths = await contextPaths(self.run(id) ?? run, step: step)
            do {
                sid = try await sessions.startSession(
                    title: "\(run.title) · \(step.title ?? step.id)", prompt: prompt, agent: agent, worktree: worktree,
                    readOnly: role.access == .readOnly, taskOrigin: run.taskOrigin, contextPaths: paths)
            } catch {
                guard launches[ref] == token else { throw CancellationError() }
                throw fail(error.localizedDescription)
            }
            guard claim(sid, true) else { throw CancellationError() }
            begun = true
        }

        let reply: String
        do {
            reply = try await awaitResult(sid, ref: ref, token: token, nodeID: step.id, begun: begun)
        } catch let e as SessionFailure {
            throw fail(e.message)
        }
        guard launches[ref] == token, !Task.isCancelled else { throw CancellationError() }

        // A blocked revise turn changes nothing: the gate fails with the step's reason.
        if case .blocked(let reason) = StepText.status(in: reply) {
            launches[ref] = nil
            throw fail(reason.isEmpty ? "\(step.id) is blocked" : "\(step.id) is blocked: \(reason)")
        }
        // A read-only step's reply is its revised artifact and output; a write step revised its files.
        let readOnly = role.access == .readOnly
        let artifacts = step.artifacts.keys.sorted().compactMap { name in run.artifacts[name].map { (name: name, path: $0) } }
        let hasOutput = try await captureTurn(reply, step: step, readOnly: readOnly, saveOutput: readOnly && step.captureOutput,
                                              artifacts: artifacts, key: stepKey, run: run, worktree: worktree, fail: fail)
        guard launches[ref] == token, !Task.isCancelled else { throw CancellationError() }
        launches[ref] = nil
        update(id, event: ("└ \(step.id) revised", "ok")) { r in
            if hasOutput { r.executions[stepKey]?.hasOutput = true }
            r.executions[key]?.pendingFeedback = nil
            r.executions[key]?.sessionID = nil
        }
    }

    /// A step's session once it is settled, before a revise turn or a step's answers are sent to it: idle with no user
    /// turn queued. A turn in flight is waited on until it ends, a queued one until it starts and ends or is dropped
    /// (their replies are not taken), and the state is read again after every wake, as the session may start a queued
    /// turn as soon as one ends. Nil when there is none, or it is gone or failed, also while waiting. Cancelling the
    /// walker, or a stop or retry superseding `token`, ends the wait with `CancellationError`. The caller sends with no
    /// suspension after this returns.
    func settledSession(_ sid: UUID?, ref: ExecutionRef, token: UUID, nodeID: String) async throws -> UUID? {
        guard let sid else { return nil }
        while true {
            guard let status = sessions.status(sid) else { return nil }
            let begun: Bool
            var settling = false
            switch status {
            case .failed:
                return nil
            case .starting, .working, .needsApproval, .asking, .needsInput:
                begun = true // ends when this turn does
            case .idle, .doneUnreviewed, .done:
                guard sessions.queuedTurns(sid) > 0 else { return sid }
                begun = false // ends once the queued turn has started and ended,
                settling = true // or once the user dropped it and nothing is queued
            }
            do {
                _ = try await awaitTurn(sid, ref: ref, token: token, nodeID: nodeID, begun: begun, settling: settling)
            } catch is SessionFailure {
                return nil
            }
            guard launches[ref] == token, !Task.isCancelled else { throw CancellationError() }
        }
    }

    /// Records the session of a revise turn on the gate; a new session also becomes the revise step's.
    private func recordRevise(_ sid: UUID, isNew: Bool, gate key: String, step stepID: String, stepKey: String, run id: UUID) {
        update(id) { r in
            r.executions[key]?.sessionID = sid
            guard isNew else { return }
            r.executions[stepKey]?.sessionID = sid
            r.stepSessions[stepID] = sid
        }
    }
}

// MARK: - Command and review

extension WorkflowRunner {
    /// Runs the rendered command in the run's worktree (writable) and records its output (its last 200 lines, after
    /// `(timed out after N s)` when it timed out; also as `{{id.output}}`), exit code and verdict: `passed` on exit 0,
    /// else `failed`. The node is done either way. The rendered command is saved as the execution's prompt.
    ///
    /// A stop or a cancelled parallel branch cancels the command; whatever it returns after that changes nothing.
    /// Replay: a command interrupted (or cancelled) before it ended runs again from scratch.
    func executeCommand(_ node: CommandNode, key: String, previousID: String?, run id: UUID, loop: (Int, Int)?) async throws {
        let ref = ExecutionRef(run: id, key: key)
        let token = UUID()
        launches[ref] = token
        let fail = { (message: String) in self.failNode(ref, nodeID: node.id, message) }

        guard let run = run(id) else { throw CancellationError() }
        guard let worktree = run.worktree else { throw fail("The run has no worktree") }
        let command: String
        do { command = try TemplateRenderer.render(node.run, context(run, previousID: previousID, loop: loop)) } catch {
            throw fail(Self.describe(error))
        }
        try await runShell(command, nodeID: node.id, timeoutSec: node.timeoutSec, asStep: false, key: key,
                           worktree: worktree, run: id, ref: ref, token: token, fail: fail)
    }

    /// Runs a rendered command for a command node or a step (`asStep`) in the writable worktree and records it. A command
    /// node's output is the end of what the command printed (after `(timed out after N s)` when it timed out); a step's is
    /// the digest (`CommandDigest`). All it printed is stored apart when the output does not hold it.
    func runShell(_ command: String, nodeID: String, timeoutSec: Int, asStep: Bool, key: String, worktree: String,
                  run id: UUID, ref: ExecutionRef, token: UUID, fail: (String) -> RunnerError) async throws {
        do { try await ensureWritable(id, true) } catch {
            guard launches[ref] == token, !(error is CancellationError) else { throw CancellationError() }
            throw fail(error.localizedDescription)
        }
        guard launches[ref] == token, !Task.isCancelled else { throw CancellationError() }

        do { try store.writePrompt(command, run: id, key: key) } catch {
            log.error("Could not save command: \(error.localizedDescription)")
        }
        update(id, event: ("● \(nodeID) started · \(command)", "info")) { r in
            Self.begin(&r, key: key, nodeID: nodeID, at: now())
            r.executions[key]?.ranCommand = asStep
        }
        let result = await commands.run(command, cwd: worktree, timeoutSec: timeoutSec)
        guard launches[ref] == token, !Task.isCancelled else { throw CancellationError() }

        // Off the main actor: a build's log is megabytes.
        let output = await Task.detached {
            if asStep {
                return CommandDigest.make(command: command, exitCode: result.exitCode, timedOut: result.timedOut,
                                          timeoutSec: timeoutSec, output: result.output)
            }
            let tail = CommandDigest.tail(result.output)
            return result.timedOut ? "(timed out after \(timeoutSec) s)\n" + tail : tail
        }.value
        guard launches[ref] == token, !Task.isCancelled else { throw CancellationError() }
        // Nil removes what an earlier try of the node left.
        do { try store.writeFullOutput(asStep || !output.hasSuffix(result.output) ? result.output : nil, run: id, key: key) } catch {
            log.error("Could not save the full output: \(error.localizedDescription)")
        }
        let hasOutput = save(output, run: id, key: key)
        let verdict: Verdict = result.exitCode == 0 ? .passed : .failed
        let outcome = result.timedOut ? "timed out" : "exit \(result.exitCode)"
        launches[ref] = nil
        update(id, event: ("└ \(nodeID) \(verdict.rawValue) · \(outcome)", verdict == .passed ? "ok" : "warn")) { r in
            r.executions[key]?.exitCode = result.exitCode
            r.executions[key]?.timedOut = result.timedOut
            r.executions[key]?.ranCommand = asStep
            Self.finish(&r, key: key, nodeID: nodeID, verdict: verdict, hasOutput: hasOutput, at: now())
        }
    }

    /// Runs the review engine on the run's worktree (unwritable) against its base commit, with the role's agent and the
    /// run's folder left out, under review key `workflow|<run id>|<execution key>`. Records the findings as the output
    /// (`reviewOutput`) and the verdict: `approved` when none is blocking (`isBlocking`), else `changesRequested`.
    ///
    /// Only a review that read every change can approve. When a part of it failed, the node fails (Retry reviews again);
    /// when it left files out, the run waits for the user, who accepts it as it is (`skip`) or reviews again. Blocking
    /// findings request changes either way.
    ///
    /// In a loop with passes left, a check that failed asks for changes without a review: the code will change first. The
    /// last pass reviews whatever the checks say, so the user who decides at the cap has the whole picture.
    ///
    /// Nothing to review (no reviewable changes against the base: none yet, or only in the run's folder or in files the
    /// engine skips): the run waits for the user, who skips the review (`skip`) or asks the coder and reviews again
    /// (`reviewAgain`). The marker survives interruption and stop, so a re-walk waits again without reviewing. A stop or
    /// a cancelled parallel branch ignores the review's late result. Replay: a review interrupted (or cancelled) before
    /// it ended runs again from scratch.
    func executeReview(_ node: ReviewNode, key: String, run id: UUID, loop: (Int, Int)? = nil) async throws {
        let ref = ExecutionRef(run: id, key: key)
        let token = UUID()
        launches[ref] = token
        let fail = { (message: String) in self.failNode(ref, nodeID: node.id, message) }

        guard let run = run(id) else { throw CancellationError() }
        if let choice = run.executions[key]?.needs, Self.reviewChoices.contains(choice) {
            launches[ref] = nil
            try awaitReviewChoice(choice, key: key, run: id, detail: run.executions[key]?.error,
                                  event: choice == .nothingToReview ? "\(node.id) has nothing to review" : "\(node.id) did not review every change")
        }
        // A check that failed or gave no result blocks, whatever the reviewer makes of it: tests that did not pass are
        // a blocking finding, so a loop does not approve until they do.
        let failedChecks = Self.failedChecks(node, run: run)
        if let loop, loop.0 < loop.1, failedChecks.contains(where: { $0.hasSuffix(" failed") }) {
            launches[ref] = nil
            let output = failedChecks.map { "Check \($0)." }.joined(separator: "\n\n") + "\n\nThe changes were not reviewed in this pass."
            let hasOutput = save(output, run: id, key: key)
            let event = failedChecks.joined(separator: ", ") + " → changes requested, not reviewed yet"
            return update(id, event: ("└ \(node.id): \(event)", "warn")) { r in
                Self.begin(&r, key: key, nodeID: node.id, at: now())
                Self.finish(&r, key: key, nodeID: node.id, verdict: .changesRequested, hasOutput: hasOutput, at: now())
            }
        }
        guard let agent = run.agents[node.role] else { throw fail("No agent resolved for role \(node.role)") }
        guard let worktree = run.worktree else { throw fail("The run has no worktree") }
        do { try await ensureWritable(id, false) } catch {
            guard launches[ref] == token, !(error is CancellationError) else { throw CancellationError() }
            throw fail(error.localizedDescription)
        }
        guard launches[ref] == token, !Task.isCancelled else { throw CancellationError() }

        let reviewKey = "workflow|\(id.uuidString)|\(key)"
        // The step's last review, in an earlier pass of the loop: this one checks what became of its findings.
        let previousReview = run.latest[node.id].flatMap { run.executions[$0]?.reviewKey }
            ?? run.executions.values.filter { $0.nodeID == node.id && $0.key != key && $0.reviewKey != nil }
                .max { ($0.endedAt ?? .distantPast, $0.key) < ($1.endedAt ?? .distantPast, $1.key) }?.reviewKey
        update(id, event: ("● \(node.id) reviewing", "info")) { r in
            Self.begin(&r, key: key, nodeID: node.id, at: now())
            r.executions[key]?.reviewKey = reviewKey
        }
        // A review run again ("Review again") adds to what the earlier reviews of this execution reported.
        let earlier = self.run(id)?.executions[key]?.tokens
        let onUsage: @MainActor (TokenUsage) -> Void = { [weak self] tokens in
            guard let self, self.launches[ref] == token else { return }
            self.updateExecution(id, key: key, nodeID: node.id) { $0.tokens = earlier.map { $0 + tokens } ?? tokens }
        }
        var brief = reviewBrief(node, run: self.run(id) ?? run, worktree: worktree)
        brief.previousReview = previousReview
        let review: StoredReview
        do {
            review = try await reviewer.review(key: reviewKey, title: "\(run.title) · \(node.title ?? node.id)",
                                               base: run.baseCommit, worktree: worktree, agent: agent,
                                               excludedPaths: [Self.runDir(run.slug) + "/"],
                                               brief: brief,
                                               level: node.level ?? reviewLevel(), onUsage: onUsage,
                                               onProgress: { _ in })
        } catch {
            guard launches[ref] == token, !Task.isCancelled else { throw CancellationError() }
            if case ReviewEngineError.noReviewableFiles = error {
                launches[ref] = nil
                try awaitReviewChoice(.nothingToReview, key: key, run: id, event: "▲ \(node.id): nothing to review")
            }
            if case ReviewEngineError.nothingReviewed(let files) = error {
                launches[ref] = nil
                try awaitReviewChoice(.reviewIncomplete, key: key, run: id, detail: Self.unreadText(files),
                                      event: "▲ \(node.id): \(Self.unreadText(files))")
            }
            throw fail(error.localizedDescription)
        }
        guard launches[ref] == token, !Task.isCancelled else { throw CancellationError() }

        let open = review.findings.filter { $0.status != .rejected }
        let output = (failedChecks.map { "Check \($0)." } + [Self.reviewOutput(open, blocks: { Self.isBlocking($0, node) })])
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
        let blocking = review.findings.filter { Self.isBlocking($0, node) }.count
        let approved = blocking == 0 && failedChecks.isEmpty
        if approved, !review.coverage.failedBatches.isEmpty {
            throw fail("The review did not finish. \(review.coverage.failedBatches.joined(separator: " "))")
        }
        let hasOutput = save(output, run: id, key: key)
        if approved, !review.coverage.unread.isEmpty {
            let detail = Self.unreadText(review.coverage.unread)
            launches[ref] = nil
            updateExecution(id, key: key, nodeID: node.id) { $0.hasOutput = hasOutput }
            try awaitReviewChoice(.reviewIncomplete, key: key, run: id, detail: detail, event: "▲ \(node.id): \(detail)")
        }
        var parts = failedChecks
        if blocking > 0 { parts.append("\(blocking) blocking") }
        let event = (parts.isEmpty ? "no blocking findings → approved" : parts.joined(separator: ", ") + " → changes requested")
            + (review.isDiffOnly ? " (diff only)" : "") + (review.coverage.isComplete ? "" : " (incomplete)")
        launches[ref] = nil
        update(id, event: ("└ \(node.id): \(event)", approved ? "ok" : "warn")) { r in
            Self.finish(&r, key: key, nodeID: node.id, verdict: approved ? .approved : .changesRequested, hasOutput: hasOutput, at: now())
        }
    }

    /// "2 changed files were not reviewed: big.swift (diff too large), logo.png (binary file)."
    static func unreadText(_ files: [ReviewCoverage.Skipped]) -> String {
        "\(files.count) changed file\(files.count == 1 ? " was" : "s were") not reviewed: \(ReviewCoverage.list(files))."
    }

    /// The review's checks that ran and did not pass, as "<id> failed" or "<id> gave no result" (an agent step that
    /// ended without a verdict). A check that has not run yet is the recipe's order, not a failure.
    static func failedChecks(_ node: ReviewNode, run: WorkflowRun) -> [String] {
        node.checks.compactMap { nodeID in
            guard let key = run.latest[nodeID], let execution = run.executions[key] else { return nil }
            if let verdict = execution.verdict {
                return verdict == .approved || verdict == .passed ? nil : "\(nodeID) failed"
            }
            if let code = execution.exitCode { return code == 0 ? nil : "\(nodeID) failed" }
            return "\(nodeID) gave no result"
        }
    }

    /// What a review node's reviewer should know: the run's title and inputs as the goal, its task, the specs approved
    /// so far, and the latest result of each node the review names in `checks`.
    func reviewBrief(_ node: ReviewNode, run: WorkflowRun, worktree: String) -> ReviewBrief {
        var brief = ReviewBrief()
        let inputs = run.inputs.keys.sorted().compactMap { name -> String? in
            let value = run.inputs[name]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty ? nil : "\(name): \(value)"
        }
        brief.goal = inputs.isEmpty ? run.title : run.title + "\n\n" + inputs.joined(separator: "\n")
        if let origin = run.taskOrigin {
            brief.ticket = "\(origin.key): \(origin.title)"
            brief.ticketKey = origin.source == .jira ? origin.key : nil
        }
        // The latest approved revision of each artifact, as it is in the worktree now.
        var approved: [String: Int] = [:]
        for record in run.approvals { approved[record.artifact] = max(approved[record.artifact] ?? 0, record.revision) }
        for name in approved.keys.sorted() {
            guard let path = run.artifacts[name] else { continue }
            let full = path.hasPrefix("/") ? path : (worktree as NSString).appendingPathComponent(path)
            guard let text = try? String(contentsOfFile: full, encoding: .utf8) else { continue }
            brief.specs.append(ReviewBrief.Document(name: "\(name) (\(path))", text: text))
        }
        brief.checks = node.checks.map { nodeID in
            guard let key = run.latest[nodeID], let execution = run.executions[key] else {
                return ReviewBrief.Check(name: nodeID, state: "not run yet")
            }
            let state = execution.verdict?.rawValue
                ?? execution.exitCode.map { $0 == 0 ? "passed" : "failed (exit \($0))" } ?? "done"
            return ReviewBrief.Check(name: nodeID, state: state, detail: store.output(run: run.id, key: key))
        }
        return brief
    }

    /// Leaves the review waiting for the user's choice (in a parallel branch the parallel waits once its other
    /// branches settle). `detail`: why it waits, shown with the choice.
    private func awaitReviewChoice(_ choice: NeedsUserReason, key: String, run id: UUID, detail: String? = nil,
                                   event: String) throws -> Never {
        update(id, event: (event, "warn")) { r in
            r.executions[key]?.state = .needsUser
            r.executions[key]?.needs = choice
            r.executions[key]?.error = detail
            r.executions[key]?.endedAt = nil
            Self.setNeedsUser(&r, choice)
        }
        throw WalkStop.awaitingUser(choice)
    }

    /// The findings that hold the change back first, then the others under a line that says they are the coder's call.
    static func reviewOutput(_ findings: [ReviewFinding], blocks: (ReviewFinding) -> Bool) -> String {
        let must = findings.filter(blocks), other = findings.filter { !blocks($0) }
        guard !other.isEmpty else { return reviewOutput(must) }
        let optional = "Optional (fix one only when it is right, small and safe; the change is not held back by them):\n\n" + reviewOutput(other)
        return must.isEmpty ? optional : "Must fix:\n\n" + reviewOutput(must) + "\n\n" + optional
    }

    /// One block per finding: `<file>:<line> [<severity>] <title>`, then the comment and the suggested change,
    /// indented; blocks separated by a blank line.
    static func reviewOutput(_ findings: [ReviewFinding]) -> String {
        findings.map { f in
            "\(f.file):\(f.line) \(f.oldLine == nil ? "" : "(about the code removed there) ")[\(f.severity.rawValue)] \(f.title)\n  \(f.comment)\n  Suggested change: \(f.nextAction)"
        }.joined(separator: "\n\n")
    }

    /// A finding the user has not rejected, of a severity the node counts as blocking.
    static func isBlocking(_ f: ReviewFinding, _ node: ReviewNode) -> Bool {
        f.status != .rejected && node.blocking.contains { $0.lowercased() == f.severity.rawValue }
    }

    /// Saves an execution's output; returns whether it was saved.
    private func save(_ output: String, run id: UUID, key: String) -> Bool {
        do {
            try store.writeOutput(output, run: id, key: key)
            return true
        } catch {
            log.error("Could not save output: \(error.localizedDescription)")
            return false
        }
    }

    /// Starts an execution afresh: running, with nothing left from an earlier one.
    private static func begin(_ r: inout WorkflowRun, key: String, nodeID: String, at t: Date) {
        var e = r.executions[key] ?? NodeExecution(key: key, nodeID: nodeID)
        e.state = .running
        e.needs = nil
        e.startedAt = t
        e.endedAt = nil
        e.verdict = nil
        e.hasOutput = false
        e.error = nil
        e.exitCode = nil
        e.timedOut = false
        e.ranCommand = false
        e.sessionID = nil
        e.reviewKey = nil
        r.executions[key] = e
    }

    /// Marks the execution done with its verdict and makes it the latest execution of its node.
    private static func finish(_ r: inout WorkflowRun, key: String, nodeID: String, verdict: Verdict, hasOutput: Bool,
                               at t: Date) {
        r.executions[key]?.state = .done
        r.executions[key]?.needs = nil
        r.executions[key]?.verdict = verdict
        r.executions[key]?.hasOutput = hasOutput
        r.executions[key]?.endedAt = t
        r.latest[nodeID] = key
    }
}

/// How a parallel's branches joined.
private enum JoinOutcome {
    /// Under `any`, the branch that completed it.
    case done(winner: Int?)
    case failed(String)
    case awaitingUser(NeedsUserReason)
}

/// Whether the current task runs a parallel branch.
private enum ParallelBranch {
    @TaskLocal static var active = false
}

/// A gate of a run reviewed in a draft PR, with no publisher to open it.
struct SpecPublishUnavailable: LocalizedError {
    var errorDescription: String? { "pull requests are not available here" }
}
