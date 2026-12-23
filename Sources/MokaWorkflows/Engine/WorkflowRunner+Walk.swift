import Foundation
import MokaAgents

/// A step waiting for its session's turn to end. `begun` is true for a session just started (it has no earlier turn, so
/// any status it reports belongs to this one); for a prompt sent to an existing session it turns true once the session
/// is seen active, so an idle status left over from the previous turn never ends this one. `settling` is for a wait on
/// a queued turn that may never start: it also ends once the session is at rest with no turn queued.
struct TurnWaiter {
    let ref: ExecutionRef
    let nodeID: String
    let token: UUID
    var begun: Bool
    var settling = false
    /// The usage limit's reset the run's log already mentions.
    var limitNoted: Date?
    let continuation: CheckedContinuation<String, Error>
}

/// A session turn that ended without a reply: the agent failed or the session is gone.
struct SessionFailure: Error {
    let message: String
}

/// The tree walker. The walk is replayable: a node whose execution is already done or skipped is passed over without
/// side effects, so a run continues by walking again from the root.
extension WorkflowRunner {
    /// Walks the run's root sequence; the run completes when it does. `generation` identifies this walker in `walkers`.
    /// A run that completes or fails gets write access back before the walker ends (`restoreWritableAtEnd`): every
    /// branch has settled, and Finish may follow.
    func drive(_ id: UUID, generation: UUID) async {
        defer {
            // A cancelled walker may unwind after a new one replaced it; only the current one clears its entry.
            if walkers[id]?.generation == generation {
                walkers[id] = nil
                pauseRequests.remove(id)
                releaseSessions(id)
                notify(id) // what the user can answer depends on it
            }
        }
        guard let recipe = run(id)?.recipe else { return }
        do {
            try await walk(recipe.steps, prefix: nil, run: id, loop: nil)
            try Task.checkCancellation()
            let open = run(id).map(unresolved) ?? []
            let event = open.isEmpty ? ("✓ Run completed · Finish… to open the PR or merge", "ok")
                : ("▲ Run completed, but \(open.joined(separator: ", ")) did not pass · look at it before you finish", "warn")
            update(id, event: event) { r in
                r.unresolved = open.isEmpty ? nil : open
                r.status = .completed
            }
            await restoreWritableAtEnd(id)
        } catch is CancellationError {
            // Superseded: whoever cancelled owns the run's state.
        } catch is WalkStop {
            // A node left the run waiting for the user and saved it so; the user's answer starts a new walker.
        } catch {
            guard !Task.isCancelled else { return }
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            update(id, event: ("✗ Run failed · \(message)", "error")) { $0.status = .failed(message) }
            await restoreWritableAtEnd(id)
        }
    }

    /// The checks that ended without passing with nothing after them that could have put it right: a run ends on them
    /// when its recipe does not say what to do then. Not what the user accepted (`continuedByUser`).
    func unresolved(_ run: WorkflowRun) -> [String] {
        var open: [String] = []
        func visit(_ nodes: [WorkflowNode], prefix: String?) {
            for node in nodes {
                let key = prefix.map { "\($0)/\(node.id)" } ?? node.id
                if case .sequence(let s) = node { visit(s.steps, prefix: key); continue }
                if writes(node, run) { open = [] } // it may have fixed what failed before it
                guard let e = run.executions[key], !e.continuedByUser, e.verdict == .failed || e.verdict == .changesRequested
                else { continue }
                open.append(node.id)
            }
        }
        visit(run.recipe.steps, prefix: nil)
        return open
    }

    /// Whether an agent step with write access is or is in `node`.
    func writes(_ node: WorkflowNode, _ run: WorkflowRun) -> Bool {
        node.allNodes().contains { n in
            guard case .step(let step) = n else { return false }
            return role(step.role, of: run)?.access == .write && run.latest[step.id].flatMap { run.executions[$0]?.ranCommand } != true
        }
    }

    /// The run stands still (done, failed, stopped or waiting for the user): its agents' processes need not wait with it.
    private func releaseSessions(_ id: UUID) {
        guard let run = run(id) else { return }
        let ids = Set(run.executions.values.compactMap(\.sessionID)).union(run.stepSessions.values)
        sessions.release(ids.sorted { $0.uuidString < $1.uuidString })
    }

    /// A node boundary: while a pause is requested, the run is saved paused (by the first branch to hold) and the
    /// branch waits here until `resume`. Cancelling the branch's task releases it, and it unwinds without saving.
    func checkpoint(_ id: UUID) async throws {
        try Task.checkCancellation()
        guard pauseRequests.contains(id) else { return }
        if case .paused = run(id)?.status {} else {
            update(id, event: ("❚❚ Paused", "info")) { $0.status = .paused(nil) }
        }
        let waiter = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                if Task.isCancelled { return c.resume() }
                pauseGates[id, default: [:]][waiter] = c
            }
        } onCancel: {
            Task { @MainActor in self.releaseGate(id, waiter: waiter) }
        }
        try Task.checkCancellation()
    }

    private func releaseGate(_ id: UUID, waiter: UUID) {
        pauseGates[id]?.removeValue(forKey: waiter)?.resume()
        if pauseGates[id]?.isEmpty == true { pauseGates[id] = nil }
    }

    /// Executes `nodes` in order. `prefix` is the enclosing execution key; `loop` the enclosing repeat's
    /// (iteration, max).
    func walk(_ nodes: [WorkflowNode], prefix: String?, run id: UUID, loop: (Int, Int)?) async throws {
        for (i, node) in nodes.enumerated() {
            try await execute(node, prefix: prefix, previousID: i > 0 ? nodes[i - 1].id : nil, run: id, loop: loop)
        }
    }

    /// Errors that end the walk without failing the containers they pass through: the walker was cancelled, or a node
    /// left the run waiting for the user.
    static func endsWalk(_ error: Error) -> Bool { error is CancellationError || error is WalkStop }

    func execute(_ node: WorkflowNode, prefix: String?, previousID: String?, run id: UUID, loop: (Int, Int)?) async throws {
        let key = prefix.map { "\($0)/\(node.id)" } ?? node.id
        if let state = run(id)?.executions[key]?.state, state == .done || state == .skipped { return }
        try await checkpoint(id)
        switch node {
        case .step(let step):
            try await runStep(step, key: key, previousID: previousID, run: id, loop: loop)
        case .sequence(let seq):
            updateExecution(id, key: key, nodeID: seq.id) { e in
                e.state = .running
                if e.startedAt == nil { e.startedAt = now() }
                e.endedAt = nil
            }
            do {
                try await walk(seq.steps, prefix: key, run: id, loop: loop)
            } catch let error where Self.endsWalk(error) {
                throw error
            } catch {
                updateExecution(id, key: key, nodeID: seq.id) { $0.state = .failed; $0.endedAt = now() }
                throw error
            }
            updateExecution(id, key: key, nodeID: seq.id) { $0.state = .done; $0.endedAt = now() }
        case .loop(let node):
            try await executeRepeat(node, key: key, run: id)
        case .parallel(let node):
            try await executeParallel(node, key: key, run: id, loop: loop)
        case .approval(let node):
            try await executeApproval(node, key: key, run: id)
        case .command(let node):
            try await executeCommand(node, key: key, previousID: previousID, run: id, loop: loop)
        case .review(let node):
            try await executeReview(node, key: key, run: id, loop: loop)
        }
    }

    // MARK: - Steps

    /// Renders and composes the prompt, starts the step's session, awaits its turn, then records output, artifacts
    /// and verdict.
    ///
    /// `continueSession`: the first execution's session is recorded in `stepSessions`; later executions of the step
    /// (repeat passes, retries, a resume after a stop) send the composed prompt to it once settled, while it exists and
    /// has not failed, and otherwise start a new one that later executions continue instead. The whole composed prompt
    /// goes every time.
    ///
    /// Clarifying questions: a step with `allowQuestions` whose execution has none yet may reply with questions
    /// (`StepText.questions`). They are stored instead of the output and the run waits for the user, whose answers
    /// (`answerQuestions`) go to the same session (`sendAnswers`). That turn may ask another round while the user lets it
    /// (`followUps`) and rounds are left (`StepText.maxQuestionRounds`): the answered round moves to `questionRounds`.
    /// Otherwise its reply is captured as usual, a questions reply included. A retry resets the execution, so it may ask
    /// again.
    ///
    /// Replay: questions not answered yet are waited on again without running the step.
    func runStep(_ step: StepNode, key: String, previousID: String?, run id: UUID, loop: (Int, Int)?) async throws {
        let ref = ExecutionRef(run: id, key: key)
        let token = UUID()
        launches[ref] = token
        let fail = { (message: String) in self.failNode(ref, nodeID: step.id, message) }

        guard let run = self.run(id) else { throw CancellationError() }
        if let e = run.executions[key], e.questions != nil, !e.answered {
            launches[ref] = nil
            update(id, event: ("\(step.id) is waiting for answers", "warn")) { r in
                r.executions[key]?.state = .needsUser
                r.executions[key]?.needs = .questions
                r.executions[key]?.endedAt = nil
                Self.setNeedsUser(&r, .questions)
            }
            throw WalkStop.awaitingUser(.questions)
        }
        let ctx = context(run, previousID: previousID, loop: loop)
        // A step with a command that renders to text runs it instead of an agent.
        if let template = step.command {
            let command: String
            do { command = try TemplateRenderer.render(template, ctx) } catch { throw fail(Self.describe(error)) }
            if !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard let worktree = run.worktree else { throw fail("The run has no worktree") }
                return try await runShell(command, nodeID: step.id, timeoutSec: step.commandTimeoutSec ?? StepNode.defaultCommandTimeout,
                                          asStep: true, key: key, worktree: worktree, run: id, ref: ref, token: token, fail: fail)
            }
        }
        guard let role = self.role(step.role, of: run) else { throw fail("Unknown role \(step.role)") }
        guard let agent = run.agents[LaunchPlanner.stepKey(step.id)] ?? run.agents[step.role] else {
            throw fail("No agent resolved for role \(step.role)")
        }
        guard let worktree = run.worktree else { throw fail("The run has no worktree") }

        let rendered: String
        var artifacts: [(name: String, path: String)] = []
        do {
            rendered = try TemplateRenderer.render(step.prompt, ctx)
            for (name, template) in step.artifacts.sorted(by: { $0.key < $1.key }) {
                let path = try TemplateRenderer.render(template, ctx)
                // An input may carry `..` or an absolute path: nothing is written outside the run's place.
                let runDir = role.access == .readOnly ? Self.runDir(run.slug) : nil
                guard let contained = Self.containedPath(path, within: runDir) else {
                    throw fail("Artifact \"\(name)\" (\(path)) is outside \(runDir == nil ? "the worktree" : "the run's folder")")
                }
                artifacts.append((name, contained))
            }
        } catch let error as RunnerError {
            throw error
        } catch {
            throw fail(Self.describe(error))
        }
        // Required questions are asked on a loop's first pass only: later passes (a failed check, a review) only may ask.
        let prompt = StepText.compose(role: role, prompt: rendered, artifacts: artifacts, allowQuestions: step.allowQuestions,
                                      requireQuestions: step.requireQuestions && (loop?.0 ?? 1) == 1)
        let title = "\(run.title) · \(step.title ?? step.id)"

        do { try await ensureWritable(id, role.access == .write) } catch {
            guard launches[ref] == token, !(error is CancellationError) else { throw CancellationError() }
            throw fail(error.localizedDescription)
        }
        // Read before the launch so nothing suspends between marking the step launched and starting its session.
        let paths = await contextPaths(run, step: step, artifacts: artifacts.map(\.path))
        guard launches[ref] == token, !Task.isCancelled else { throw CancellationError() }

        let sid: UUID
        var begun = true
        if let resumed = try await goOnAfterFailure(ref, token: token, nodeID: step.id) {
            (sid, begun) = (resumed, false)
        } else if let e = self.run(id)?.executions[key], e.questions != nil {
            (sid, begun) = try await sendAnswers(e, step: step, prompt: prompt, title: title, agent: agent,
                                                 worktree: worktree, readOnly: role.access == .readOnly, run: run,
                                                 ref: ref, token: token, fail: fail)
        } else if let adopted = adoptSession(ref, nodeID: step.id, title: title) {
            sid = adopted
            if step.continueSession, self.run(id)?.stepSessions[step.id] != adopted {
                update(id) { $0.stepSessions[step.id] = adopted } // found by title: never recorded
            }
        } else {
            let label = [agent.profileID, agent.model].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
            // Saves the prompt and marks the execution launched, in `session` when it continues one.
            let launch = { (session: UUID?) in
                let baseline = session.map { self.sessions.agentReplies($0).last ?? "" }
                do { try self.store.writePrompt(prompt, run: id, key: key) } catch {
                    self.log.error("Could not save prompt: \(error.localizedDescription)")
                }
                let event = session == nil ? "● \(step.id) started · \(label)" : "● \(step.id) continued its session · \(label)"
                self.update(id, event: (event, "info")) { r in
                    for a in artifacts { r.artifacts[a.name] = a.path }
                    var e = r.executions[key] ?? NodeExecution(key: key, nodeID: step.id)
                    e.state = .running
                    e.needs = nil
                    e.sessionID = session
                    e.launchedAt = self.now()
                    e.startedAt = session.map { _ in self.now() }
                    e.endedAt = nil
                    e.verdict = nil
                    e.hasOutput = false
                    e.error = nil
                    e.exitCode = nil
                    e.timedOut = false
                    e.ranCommand = false
                    e.replyBaseline = baseline
                    e.continuedByUser = false // a new turn: its output is the run's again
                    r.executions[key] = e
                }
            }

            if let existing = try await continuedSession(step, key: key, ref: ref, token: token) {
                // Recorded, with the session's last reply as the baseline, in the main-actor turn the send begins in,
                // so an interruption from here on reattaches to this session (`adoptSession`). A quit before the prompt
                // reached the session leaves it idle with the baseline reply, and one during the turn leaves it marked
                // interrupted: either way reconcile sends again rather than take a stale or partial reply. Accepted
                // cost: a new reply identical to the previous one is sent again too.
                launch(existing)
                await sessions.send(existing, prompt: prompt)
                guard claimSession(existing, ref: ref, token: token, record: { _ in }) else { throw CancellationError() }
                (sid, begun) = (existing, false)
            } else {
                launch(nil)
                do {
                    sid = try await sessions.startSession(
                        title: title, prompt: prompt, agent: agent, worktree: worktree,
                        readOnly: role.access == .readOnly, taskOrigin: run.taskOrigin, contextPaths: paths)
                } catch {
                    guard launches[ref] == token else { throw CancellationError() }
                    throw fail(error.localizedDescription)
                }
                let claimed = claimSession(sid, ref: ref, token: token) { sid in
                    self.recordSession(sid, step: step, key: key, run: id)
                }
                guard claimed else { throw CancellationError() }
            }
        }

        let reply: String
        do {
            reply = try await awaitResult(sid, ref: ref, token: token, nodeID: step.id, begun: begun)
        } catch let e as SessionFailure {
            throw fail(e.message)
        }
        // The turn may have ended just as the walker was stopped or superseded.
        guard launches[ref] == token, !Task.isCancelled else { throw CancellationError() }

        // A first round, or a follow-up the answers allowed (`questionRoundsLeft`).
        let asked = self.run(id)?.executions[key]
        let mayAsk = asked?.questions == nil || (asked.map { $0.answered && Self.questionRoundsLeft($0) > 0 } ?? false)
        if step.allowQuestions, mayAsk, let questions = StepText.questions(in: reply) {
            launches[ref] = nil
            let count = questions.count == 1 ? "1 question" : "\(questions.count) questions"
            let round = (asked?.questions == nil ? 0 : (asked?.questionRounds.count ?? 0) + 1) + 1
            update(id, event: ("▲ \(step.id) has \(count)\(round > 1 ? " · round \(round)" : "")", "warn")) { r in
                if let previous = r.executions[key]?.questions {
                    let note = r.executions[key]?.questionsNote
                    r.executions[key]?.questionRounds.append(QuestionRound(note: note, questions: previous))
                }
                r.executions[key]?.questionsNote = StepText.questionsNote(in: reply)
                r.executions[key]?.answered = false
                r.executions[key]?.answersSent = false
                r.executions[key]?.followUps = true
                r.executions[key]?.questions = questions
                r.executions[key]?.state = .needsUser
                r.executions[key]?.needs = .questions
                Self.setNeedsUser(&r, .questions)
            }
            throw WalkStop.awaitingUser(.questions) // the user's answers start a new walker
        }

        if case .blocked(let reason) = StepText.status(in: reply) {
            throw failBlocked(reply, reason: reason, step: step, saveOutput: step.captureOutput, key: key, run: id, fail: fail)
        }
        // A verdict the recipe decides on is asked for rather than read as "not passed".
        var verdict = StepText.verdict(in: reply)
        var output = reply
        if verdict == nil, let choices = run.recipe.verdictChoices(of: step.id),
           let answer = try await askVerdict(choices, sid: sid, ref: ref, token: token, nodeID: step.id) {
            verdict = StepText.verdict(in: answer)
            output += "\n\n" + answer
        }
        let hasOutput = try await captureTurn(reply, output: output, step: step, readOnly: role.access == .readOnly,
                                              saveOutput: step.captureOutput, artifacts: artifacts, key: key, run: run,
                                              worktree: worktree, fail: fail)

        launches[ref] = nil
        update(id, event: ("└ \(step.id) done · \(verdict?.rawValue ?? "no verdict")", "ok")) { r in
            r.executions[key]?.state = .done
            r.executions[key]?.endedAt = now()
            r.executions[key]?.verdict = verdict
            r.executions[key]?.hasOutput = hasOutput
            r.latest[step.id] = key
        }
        // Its next pass is a new session: this one's agent has nothing left to do.
        if !step.continueSession { sessions.release([sid]) }
    }

    /// Sends the user's answers to the step's questions (`StepText.answers`). A turn sent before an interruption whose
    /// session works, waits or finished it with a new reply (`canAdopt` against the reply before the send) is taken
    /// over, as `adoptSession` does. Otherwise the answers go to the step's session once it is settled
    /// (`settledSession`), marked sent with that baseline in the same main-actor turn as the send, so a turn that was
    /// stopped, cancelled or cut short by a quit is sent again; when that session is gone or failed, a new one starts
    /// with the step's prompt as sent, a blank line and the answers. Returns the session and whether its turn has begun.
    private func sendAnswers(_ e: NodeExecution, step: StepNode, prompt: String, title: String, agent: ResolvedAgent,
                             worktree: String, readOnly: Bool, run: WorkflowRun, ref: ExecutionRef, token: UUID,
                             fail: (String) -> RunnerError) async throws -> (UUID, Bool) {
        let (id, key) = (ref.run, ref.key)
        let text = StepText.answers(e.questions ?? [], roundsLeft: Self.questionRoundsLeft(e))
        let working = { (event: String) in
            self.updateExecution(id, key: key, nodeID: step.id, event: (event, "info")) { e in
                e.state = .running
                e.needs = nil
                e.endedAt = nil
                e.error = nil
            }
        }
        if e.answersSent, e.state == .interrupted, let sid = e.sessionID, canAdopt(sid, baseline: e.replyBaseline) {
            working("● \(step.id) reattached to its session")
            return (sid, true) // sent before the interruption: its turn is under way or over
        }
        working("● \(step.id) got its answers")
        if let existing = try await settledSession(e.sessionID, ref: ref, token: token, nodeID: step.id) {
            let baseline = sessions.agentReplies(existing).last ?? ""
            updateExecution(id, key: key, nodeID: step.id) { e in
                e.answersSent = true
                e.replyBaseline = baseline
            }
            await sessions.send(existing, prompt: text)
            guard claimSession(existing, ref: ref, token: token, record: { _ in }) else { throw CancellationError() }
            return (existing, false)
        }
        updateExecution(id, key: key, nodeID: step.id) { e in
            e.answersSent = true
            e.sessionID = nil
            e.replyBaseline = nil
        }
        let sid: UUID
        let paths = await contextPaths(run, step: step)
        do {
            sid = try await sessions.startSession(
                title: title, prompt: (store.prompt(run: id, key: key) ?? prompt) + "\n\n" + text, agent: agent,
                worktree: worktree, readOnly: readOnly, taskOrigin: run.taskOrigin, contextPaths: paths)
        } catch {
            guard launches[ref] == token else { throw CancellationError() }
            throw fail(error.localizedDescription)
        }
        let claimed = claimSession(sid, ref: ref, token: token) { sid in
            self.recordSession(sid, step: step, key: key, run: id)
        }
        guard claimed else { throw CancellationError() }
        return (sid, true)
    }

    /// For a `continueSession` step: the session an earlier execution of the step left (`stepSessions`), once settled
    /// (`settledSession`: a turn of the user's in flight or queued is waited on first, never queued behind). Nil when
    /// the step does not continue, has no session yet, or its session is gone or failed. The execution reads running
    /// meanwhile, with no session recorded, so an interruption while settling sends the prompt again.
    private func continuedSession(_ step: StepNode, key: String, ref: ExecutionRef, token: UUID) async throws -> UUID? {
        guard step.continueSession, let previous = run(ref.run)?.stepSessions[step.id] else { return nil }
        updateExecution(ref.run, key: key, nodeID: step.id) { e in
            e.state = .running
            e.needs = nil
            e.sessionID = nil
            e.launchedAt = nil
            e.endedAt = nil
            e.error = nil
        }
        return try await settledSession(previous, ref: ref, token: token, nodeID: step.id)
    }

    /// Records a session just started for execution `key`; a `continueSession` step's later executions continue it.
    private func recordSession(_ sid: UUID, step: StepNode, key: String, run id: UUID) {
        update(id) { r in
            var e = r.executions[key] ?? NodeExecution(key: key, nodeID: step.id)
            e.sessionID = sid
            e.startedAt = now()
            r.executions[key] = e
            if step.continueSession { r.stepSessions[step.id] = sid }
        }
    }

    /// After a session was started (or sent a prompt) for `ref`: whether the launch still owns the execution, in which
    /// case `record` saves the session. Superseded by a suspend (the run paused, the execution interrupted), the session
    /// lives on and is recorded for resume to reconcile; otherwise (stopped, retried or finished meanwhile) its turn is
    /// cancelled.
    func claimSession(_ sid: UUID, ref: ExecutionRef, token: UUID, record: (UUID) -> Void) -> Bool {
        if launches[ref] == token {
            record(sid)
            return true
        }
        if let current = run(ref.run), case .paused = current.status, current.executions[ref.key]?.state == .interrupted {
            record(sid)
        } else {
            sessions.cancel(sid)
        }
        return false
    }

    /// A step whose final message says it is blocked: its reply is kept as the output of execution `key` (when
    /// `saveOutput`), no document is written, and the error to throw fails the node with "<step> is blocked: <reason>".
    func failBlocked(_ reply: String, reason: String, step: StepNode, saveOutput: Bool, key: String, run id: UUID,
                     fail: (String) -> RunnerError) -> RunnerError {
        if saveOutput {
            do {
                try store.writeOutput(reply, run: id, key: key)
                update(id) { $0.executions[key]?.hasOutput = true }
            } catch {
                log.error("Could not save output: \(error.localizedDescription)")
            }
        }
        return fail(reason.isEmpty ? "\(step.id) is blocked" : "\(step.id) is blocked: \(reason)")
    }

    /// Takes a step's finished turn: saves the reply (`output`, when it differs) as the output of execution `key` when `saveOutput`, writes it as
    /// a read-only step's single artifact, then checks that every artifact exists. Returns whether the output was
    /// saved; a failure is thrown through `fail`.
    func captureTurn(_ reply: String, output: String? = nil, step: StepNode, readOnly: Bool, saveOutput: Bool,
                     artifacts: [(name: String, path: String)], key: String, run: WorkflowRun, worktree: String,
                     fail: (String) -> RunnerError) async throws -> Bool {
        var hasOutput = false
        if saveOutput {
            do {
                try store.writeOutput(output ?? reply, run: run.id, key: key)
                hasOutput = true
            } catch {
                log.error("Could not save output: \(error.localizedDescription)")
            }
        }
        let root = URL(fileURLWithPath: worktree)
        if readOnly, artifacts.count == 1, let a = artifacts.first,
           let failure = await writeArtifact(reply, name: a.name, to: root.appendingPathComponent(a.path),
                                             runDir: root.appendingPathComponent(Self.runDir(run.slug)), run: run.id) {
            throw fail(failure)
        }
        if let missing = artifacts.first(where: { !FileManager.default.fileExists(atPath: root.appendingPathComponent($0.path).path) }) {
            throw fail("\(step.id) did not produce \(missing.name)")
        }
        return hasOutput
    }

    /// Writes a read-only step's artifact into its unwritable worktree: makes only the run's folder writable, writes
    /// and makes the folder unwritable again, all in one turn of the run's permission changes, so a parallel branch
    /// never writes while another has just closed the folder. Returns the failure's message, if any.
    private func writeArtifact(_ text: String, name: String, to url: URL, runDir: URL, run id: UUID) async -> String? {
        await withPermissions(id) {
            let fm = FileManager.default
            do { try fm.createDirectory(at: runDir, withIntermediateDirectories: true) } catch {
                return "Could not write \(name): \(error.localizedDescription)"
            }
            do { try await git.setWritable(runDir.path, true) } catch {
                worktreeWritable[id] = nil
                return error.localizedDescription
            }
            var failure: String?
            do {
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(text.utf8).write(to: url, options: .atomic)
            } catch {
                failure = "Could not write \(name): \(error.localizedDescription)"
            }
            do { try await git.setWritable(runDir.path, false) } catch {
                worktreeWritable[id] = nil
                return failure ?? error.localizedDescription
            }
            return failure
        }
    }

    /// The session of an interrupted step, which may have outlived the walker (a closed window, a quit): the recorded
    /// one or, when the step was interrupted before recording it, the one `findSession` finds by title and launch time
    /// that no run owns (as an execution's or a step's continued session; titles repeat across runs). It is adopted
    /// (and returned) while it works or waits, or when it finished its turn with a reply (`canAdopt`). Otherwise a
    /// session the step had started is closed (and no longer continued) and the step starts afresh; one it had sent
    /// its prompt to (`replyBaseline`, a continued session) is kept, and the prompt is sent to it again.
    private func adoptSession(_ ref: ExecutionRef, nodeID: String, title: String) -> UUID? {
        guard let e = run(ref.run)?.executions[ref.key], e.state == .interrupted else { return nil }
        let candidate = e.sessionID ?? e.launchedAt.flatMap { launchedAt in
            sessions.findSession(title: title, startedAfter: launchedAt).flatMap { sid in
                runs.contains { r in
                    r.executions.values.contains { $0.sessionID == sid } || r.stepSessions.values.contains(sid)
                } ? nil : sid
            }
        }
        guard let sid = candidate else { return nil }
        guard canAdopt(sid, baseline: e.replyBaseline) else {
            if e.replyBaseline == nil {
                sessions.close(sid)
                if run(ref.run)?.stepSessions[nodeID] == sid { update(ref.run) { $0.stepSessions[nodeID] = nil } }
            }
            return nil
        }
        updateExecution(ref.run, key: ref.key, nodeID: nodeID, event: ("● \(nodeID) reattached to its session", "info")) { e in
            e.state = .running
            e.needs = nil
            e.sessionID = sid
            e.startedAt = now()
            e.endedAt = nil
            e.error = nil
        }
        return sid
    }

    /// Whether a turn that outlived its walker can be waited on: the session works or waits, or it finished the turn
    /// with a reply. An idle session that a quit interrupted (`wasInterrupted`) did not finish it, whatever its replies
    /// say. For a turn sent to a session that already had one, `baseline` is its reply before the send: the same reply
    /// means the prompt never reached the session.
    func canAdopt(_ sid: UUID, baseline: String? = nil) -> Bool {
        switch sessions.status(sid) {
        case .starting?, .working?, .needsApproval?, .asking?, .needsInput?: return true
        case .idle?, .doneUnreviewed?, .done?:
            guard !sessions.wasInterrupted(sid), let last = sessions.agentReplies(sid).last else { return false }
            return last != baseline
        case .failed?, nil: return false
        }
    }

    /// Marks the execution failed and returns the error that fails the walk.
    func failNode(_ ref: ExecutionRef, nodeID: String, _ message: String) -> RunnerError {
        launches[ref] = nil
        updateExecution(ref.run, key: ref.key, nodeID: nodeID, event: ("└ \(nodeID) failed · \(message)", "error")) { e in
            e.state = .failed
            e.needs = nil
            e.error = message
            e.endedAt = now()
        }
        return .nodeFailed(nodeID: nodeID, message: message)
    }

    /// Template values: the latest output and verdict of every node, the artifacts so far and the run's values.
    func context(_ run: WorkflowRun, previousID: String?, loop: (Int, Int)?) -> TemplateContext {
        var outputs: [String: String] = [:]
        var verdicts: [String: Verdict] = [:]
        for (nodeID, key) in run.latest {
            outputs[nodeID] = store.output(run: run.id, key: key)
            verdicts[nodeID] = run.executions[key]?.verdict
        }
        let values = ["dir": Self.runDir(run.slug), "slug": run.slug, "branch": run.branch ?? "",
                      "baseCommit": run.baseCommit]
        let inputs = Self.inputValues(run.recipe.inputs, given: run.inputs, run: values)
        return TemplateContext(inputs: inputs, outputs: outputs, verdicts: verdicts, artifacts: run.artifacts,
                               run: values, loop: loop.map { (iteration: $0.0, max: $0.1) }, previousID: previousID,
                               project: run.project ?? [:])
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case TemplateError.unknown(let token): return "Unknown template value {{\(token)}}"
        default: return error.localizedDescription
        }
    }

    // MARK: - Turns

    /// Waits for the session's turn to end and returns its last agent reply. `begun`, `settling`: see `TurnWaiter`.
    /// Cancelling the walker ends the wait with `CancellationError`.
    func awaitTurn(_ sid: UUID, ref: ExecutionRef, token: UUID, nodeID: String, begun: Bool,
                   settling: Bool = false) async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                if Task.isCancelled { return c.resume(throwing: CancellationError()) }
                // One waiter per session: one left from an earlier launch is let go of, never leaked.
                waiters.removeValue(forKey: sid)?.continuation.resume(throwing: CancellationError())
                waiters[sid] = TurnWaiter(ref: ref, nodeID: nodeID, token: token, begun: begun, settling: settling,
                                           continuation: c)
                sessionChanged(sid) // the session may have moved on while it started
            }
        } onCancel: {
            Task { @MainActor in self.cancelTurn(sid, token: token) }
        }
    }

    private func cancelTurn(_ sid: UUID, token: UUID) {
        guard waiters[sid]?.token == token else { return }
        endTurn(sid, .failure(CancellationError()))
    }

    func endTurn(_ sid: UUID, _ result: Result<String, Error>) {
        waiters.removeValue(forKey: sid)?.continuation.resume(with: result)
    }

    /// A run waiting for sessions that no longer wait reads running again. (A repeat at its cap in a parallel branch
    /// does not hold it: the parallel says the run waits once its other branches settle.)
    static func endSessionWait(_ r: inout WorkflowRun) {
        if r.status == .needsUser(.sessionWaiting),
           !r.executions.values.contains(where: { $0.state == .needsUser && $0.needs == .sessionWaiting }) {
            r.status = .running
        }
    }

    func sessionChanged(_ sid: UUID) {
        guard let w = waiters[sid] else { return }
        guard launches[w.ref] == w.token else { return endTurn(sid, .failure(CancellationError())) }
        guard let status = sessions.status(sid) else {
            return endTurn(sid, .failure(SessionFailure(message: "session was deleted")))
        }
        let id = w.ref.run
        let state = run(id)?.executions[w.ref.key]?.state
        switch status {
        case .starting, .working:
            waiters[sid]?.begun = true
            if let until = sessions.waitsUntil(sid), until != w.limitNoted {
                waiters[sid]?.limitNoted = until
                let time = until.formatted(date: .omitted, time: .shortened)
                update(id, event: ("❚❚ \(w.nodeID) reached the agent's usage limit · goes on by itself at \(time)", "warn")) { _ in }
            }
            guard state == .needsUser else { return }
            update(id, event: ("\(w.nodeID) is working again", "info")) { r in
                r.executions[w.ref.key]?.state = .running
                r.executions[w.ref.key]?.needs = nil
                Self.endSessionWait(&r)
            }
        case .needsApproval, .asking, .needsInput:
            waiters[sid]?.begun = true
            guard state != .needsUser else { return }
            update(id, event: ("\(w.nodeID) is waiting for you", "warn")) { r in
                r.executions[w.ref.key]?.state = .needsUser
                r.executions[w.ref.key]?.needs = .sessionWaiting
                if case .paused = r.status {} else { r.status = .needsUser(.sessionWaiting) } // resume shows it
            }
        case .failed:
            let error = sessions.lastError(sid)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            endTurn(sid, .failure(SessionFailure(message: error.isEmpty ? "The session failed" : error)))
        case .idle, .doneUnreviewed, .done:
            guard w.begun || (w.settling && sessions.queuedTurns(sid) == 0) else { return }
            endTurn(sid, .success(StepText.finalReport(sessions.agentReplies(sid))))
        }
    }
}
