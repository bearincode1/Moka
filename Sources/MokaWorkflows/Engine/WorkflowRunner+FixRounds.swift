import Foundation
import MokaAgents
import MokaCodeReview

/// A run in review answers its anchor session's review fix rounds (`FixRounds`, MokaAgents): the round goes to the
/// session of the step that wrote the code in its loop, the loop's review step reviews what the round changed, and the
/// loop's checks run again before anything is pushed. Each round ends with an entry in the run's Activity log.
extension WorkflowRunner: FixRoundRunHooks {
    struct RoundError: LocalizedError {
        let errorDescription: String?
    }

    private func inReviewRun(_ anchor: UUID) -> WorkflowRun? {
        runs.first { run in
            guard run.anchorSession == anchor, case .inReview = run.status else { return false }
            return true
        }
    }

    public func isRunInReview(anchor: UUID) -> Bool { inReviewRun(anchor) != nil }

    public func roundSession(anchor: UUID) -> UUID? {
        guard let run = inReviewRun(anchor) else { return nil }
        if let s = run.fixSession, sessions.status(s) != nil { return s }
        if let s = writerExecution(run)?.sessionID, sessions.status(s) != nil { return s }
        return nil
    }

    public func prepareRound(anchor: UUID, number: Int) async throws -> UUID {
        guard let run = inReviewRun(anchor), let worktree = run.worktree else {
            throw RoundError(errorDescription: "The run of this request is no longer in review.")
        }
        await restoreWritable(run.id, worktree: worktree)
        if let s = roundSession(anchor: anchor) { return s }
        guard let (writer, _) = codeLoop(run) else {
            throw RoundError(errorDescription: "This run has no step that writes code to send review round \(number) to.")
        }
        guard let agent = run.agents["step:\(writer.id)"] ?? run.agents[writer.role] else {
            throw RoundError(errorDescription: "No agent resolved for role \(writer.role).")
        }
        let id = try await sessions.startSession(title: "\(run.title) · \(writer.id) · review fixes",
                                                 prompt: seedPrompt(run, writer: writer), agent: agent, worktree: worktree,
                                                 readOnly: false, taskOrigin: run.taskOrigin, contextPaths: [])
        update(run.id, event: ("Review round \(number) goes to a new \(writer.role) session", "info")) { r in
            r.fixSession = id
            r.fixSessions = (r.fixSessions ?? []) + [id]
        }
        return id
    }

    public func reviewRound(anchor: UUID, number: Int, base: String) async -> RoundReview {
        guard let run = inReviewRun(anchor), let worktree = run.worktree, let loop = codeLoop(run)?.loop,
              case .review(let node)? = Self.nodes(in: loop).first(where: { if case .review = $0 { true } else { false } })
        else { return RoundReview() }
        /// The round waits for the user: nobody reviewed all of what it would push.
        func unreviewed(_ reason: String, findings: String? = nil) -> RoundReview {
            update(run.id, event: ("Review round \(number): \(reason)", "warn")) { _ in }
            return RoundReview(findings: findings, stop: reason)
        }
        func unread(_ files: [ReviewCoverage.Skipped]) -> String {
            "\(node.id) did not review all of round \(number): \(ReviewCoverage.list(files))."
        }
        guard let agent = run.agents[node.role] else {
            return unreviewed("No agent resolved for role \(node.role), so round \(number) was not reviewed.")
        }
        let review: StoredReview
        do {
            review = try await reviewer.review(key: "workflow|\(run.id.uuidString)|fix-\(number)|\(node.id)",
                                               title: "\(run.title) · review round \(number)", base: base,
                                               worktree: worktree, agent: agent,
                                               excludedPaths: [Self.runDir(run.slug) + "/"],
                                               brief: reviewBrief(node, run: run, worktree: worktree),
                                               level: node.level ?? reviewLevel(), onUsage: { _ in }, onProgress: { _ in })
        } catch ReviewEngineError.noReviewableFiles {
            return RoundReview()
        } catch ReviewEngineError.nothingReviewed(let files) {
            return unreviewed(unread(files))
        } catch {
            return unreviewed("\(node.id) could not review round \(number): \(error.localizedDescription)")
        }
        let blocking = review.findings.filter { Self.isBlocking($0, node) }
        let findings = blocking.isEmpty ? nil : Self.reviewOutput(blocking)
        if !blocking.isEmpty {
            update(run.id, event: ("Review round \(number): \(node.id) found \(blocking.count) blocking", "warn")) { _ in }
        }
        if !review.coverage.failedBatches.isEmpty {
            return unreviewed("\(node.id) did not finish reviewing round \(number). \(review.coverage.failedBatches.joined(separator: " "))",
                              findings: findings)
        }
        if !review.coverage.unread.isEmpty { return unreviewed(unread(review.coverage.unread), findings: findings) }
        if blocking.isEmpty { update(run.id, event: ("Review round \(number): \(node.id) approved", "ok")) { _ in } }
        return RoundReview(findings: findings)
    }

    public func verifyRound(anchor: UUID, number: Int) async -> String? {
        guard let run = inReviewRun(anchor), let worktree = run.worktree else { return "The run is no longer in review." }
        guard let loop = codeLoop(run)?.loop else { return nil }
        for node in Self.nodes(in: loop) {
            switch node {
            case .command(let c):
                let command: String
                do { command = try TemplateRenderer.render(c.run, context(run, previousID: nil, loop: nil)) } catch {
                    return logged(run.id, "\(c.id) could not run after review round \(number): \(Self.describe(error))")
                }
                let result = await commands.run(command, cwd: worktree, timeoutSec: c.timeoutSec)
                if result.exitCode != 0 || result.timedOut {
                    return logged(run.id, "\(c.id) failed after review round \(number) (exit \(result.exitCode)).")
                }
                update(run.id, event: ("Review round \(number): \(c.id) passed", "ok")) { _ in }
            case .step(let step):
                guard isCheck(step, run), run.latest[step.id] != nil else { continue }
                // A check that runs a command (the project's test command) runs it again, as the run did.
                if let template = step.command {
                    let command: String
                    do { command = try TemplateRenderer.render(template, context(run, previousID: nil, loop: nil)) } catch {
                        return logged(run.id, "\(step.id) could not run after review round \(number): \(Self.describe(error))")
                    }
                    if !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        let result = await commands.run(command, cwd: worktree,
                                                        timeoutSec: step.commandTimeoutSec ?? StepNode.defaultCommandTimeout)
                        if result.exitCode != 0 || result.timedOut {
                            return logged(run.id, "\(step.id) failed after review round \(number) (exit \(result.exitCode)).")
                        }
                        update(run.id, event: ("Review round \(number): \(step.id) passed", "ok")) { _ in }
                        continue
                    }
                }
                guard let key = run.latest[step.id],
                      let prompt = store.prompt(run: run.id, key: key),
                      let agent = run.agents["step:\(step.id)"] ?? run.agents[step.role] else {
                    return logged(run.id, "\(step.id) could not run after review round \(number).")
                }
                let id: UUID
                do {
                    id = try await sessions.startSession(title: "\(run.title) · \(step.id) · review round \(number)",
                                                         prompt: prompt, agent: agent, worktree: worktree,
                                                         readOnly: role(step.role, of: run)?.access != .write,
                                                         taskOrigin: run.taskOrigin, contextPaths: [])
                } catch {
                    return logged(run.id, "\(step.id) could not run after review round \(number): \(error.localizedDescription)")
                }
                update(run.id) { r in r.fixSessions = (r.fixSessions ?? []) + [id] }
                let deadline = Date().addingTimeInterval(3600)
                while sessions.status(id)?.isActive == true, Date() < deadline {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                if sessions.status(id)?.isActive == true { sessions.cancel(id) } // out of time
                guard StepText.verdict(in: sessions.agentReplies(id).joined(separator: "\n")) == .passed else {
                    return logged(run.id, "\(step.id) failed after review round \(number).")
                }
                update(run.id, event: ("Review round \(number): \(step.id) passed", "ok")) { _ in }
            default:
                continue
            }
        }
        return nil
    }

    public func roundEnded(anchor: UUID, round: FixRound, reason: String?) {
        guard let run = runs.first(where: { $0.anchorSession == anchor }) else { return }
        let outcome: String
        switch round.phase {
        case .pushed: outcome = "pushed \(String((round.pushedSHA ?? "").prefix(7)))"
        case .ready: outcome = "fixes ready"
        case .nothingToPush: outcome = "no code changes"
        case .stopped: outcome = "stopped: \(reason ?? "")"
        case .running: return
        }
        let level = round.phase == .stopped ? "warn" : (round.phase == .pushed ? "ok" : "info")
        update(run.id, event: ("Review round \(round.number): \(FixRoundText.summary(round.items)) → \(outcome)", level)) { _ in }
    }

    // MARK: The code loop

    /// The step that wrote the code and the loop it sits in: the latest execution, in run order, of a writing step
    /// inside a `repeat` (else of any writing step); when none ran, the first writing step in a loop (else anywhere).
    func codeLoop(_ run: WorkflowRun) -> (writer: StepNode, loop: RepeatNode?)? {
        let writers = run.recipe.allNodes.compactMap { node -> StepNode? in
            guard case .step(let s) = node, isWriter(s, run) else { return nil }
            return s
        }
        guard !writers.isEmpty else { return nil }
        let pick: StepNode
        if let e = writerExecution(run), let s = writers.first(where: { $0.id == e.nodeID }) {
            pick = s
        } else {
            pick = writers.first(where: { loop(of: $0.id, in: run) != nil }) ?? writers[0]
        }
        return (pick, loop(of: pick.id, in: run))
    }

    /// The latest execution with a session of a writing step, preferring those inside a loop.
    private func writerExecution(_ run: WorkflowRun) -> NodeExecution? {
        let order = Dictionary(run.recipe.allNodes.enumerated().map { ($1.id, $0) }) { first, _ in first }
        let writes = run.executions.values.filter { e in
            guard e.sessionID != nil, case .step(let step)? = run.recipe.node(e.nodeID) else { return false }
            return isWriter(step, run)
        }
        let inLoop = writes.filter { loop(of: $0.nodeID, in: run) != nil }
        let pool = inLoop.isEmpty ? writes : inLoop
        return pool.max { Self.runOrder($0.key, order).lexicographicallyPrecedes(Self.runOrder($1.key, order)) }
    }

    /// A step that checks the code rather than writes it: the validator role, or one whose latest output gave a
    /// verdict. (Validators have write access too: they run the tests.)
    private func isCheck(_ step: StepNode, _ run: WorkflowRun) -> Bool {
        if step.role == "validator" { return true }
        guard let key = run.latest[step.id], let output = store.output(run: run.id, key: key) else { return false }
        return [Verdict.passed, .failed].contains(StepText.verdict(in: output))
    }

    private func isWriter(_ step: StepNode, _ run: WorkflowRun) -> Bool {
        role(step.role, of: run)?.access == .write && !isCheck(step, run)
    }

    /// The innermost `repeat` that holds node `id`.
    private func loop(of id: String, in run: WorkflowRun) -> RepeatNode? {
        var best: RepeatNode?
        for node in run.recipe.allNodes {
            guard case .loop(let r) = node else { continue }
            let inside = Self.nodes(in: r)
            guard inside.contains(where: { $0.id == id }) else { continue }
            if best == nil || inside.count < Self.nodes(in: best!).count { best = r }
        }
        return best
    }

    /// Every node inside a loop, in recipe order.
    static func nodes(in loop: RepeatNode) -> [WorkflowNode] { loop.steps.flatMap { $0.allNodes() } }

    private func seedPrompt(_ run: WorkflowRun, writer: StepNode) -> String {
        var intro = "You are taking over the code of the run \"\(run.title)\" to fix review feedback on its pull request. The work is in this worktree."
        let files = Self.declaredArtifacts(run).compactMap { a in a.path.map { "- \(a.name): \($0)" } }
        if !files.isEmpty { intro += "\nThese files describe what was built:\n" + files.joined(separator: "\n") }
        let output = run.latest[writer.id].flatMap { store.output(run: run.id, key: $0) }?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return [intro, "The last step that wrote the code (\(writer.id)) reported:",
                output.isEmpty ? "(nothing)" : String(output.suffix(4000)),
                "Reply \"Ready.\" and wait: the review round follows."].joined(separator: "\n\n")
    }

    private func logged(_ id: UUID, _ reason: String) -> String {
        update(id, event: (reason, "warn")) { _ in }
        return reason
    }
}
