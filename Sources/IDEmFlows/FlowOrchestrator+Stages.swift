import Foundation
import IDEmAgents
import IDEmCodeReview

/// Stage runners: session turns, the planner/coder hand-offs and the review loop.
extension FlowOrchestrator {
    // MARK: Sessions

    /// Makes the planner worktree if needed and starts the planner session. The plan stage must already be running.
    func launchPlanner(_ id: UUID, launch: UUID) async {
        guard let flow = flow(id), let stage = flow.stage(.plan) else { return }
        do {
            let path: String
            if let p = flow.plannerWorktree {
                path = p
            } else {
                let p = try await workspace.makePlannerWorktree(base: flow.baseCommit)
                // Deleted, stopped or resumed (a newer launch makes or already made its own), or the window closed.
                guard self.flow(id) != nil, isCurrent(id, launch), self.flow(id)?.plannerWorktree == nil else {
                    await workspace.removePlannerWorktree(p)
                    return
                }
                update(id) { $0.plannerWorktree = p }
                path = p
            }
            guard isCurrent(id, launch), isRunning(id, .plan) else { return }
            let sid = try await sessions.startSession(
                title: "\(flow.title) · Plan", prompt: FlowPrompts.plan(task: flow.task, allowQuestions: flow.questions.isEmpty),
                choice: stage.choice, worktree: .readOnlyAt(path: path), readOnly: true, taskOrigin: flow.taskOrigin)
            attach(id, .plan, sid, launch: launch)
        } catch {
            guard isCurrent(id, launch), isRunning(id, .plan) else { return }
            fail(id, .plan, error.localizedDescription)
        }
    }

    func startCode(_ id: UUID) {
        guard let choice = flow(id)?.stage(.code)?.choice else { return }
        begin(id, .code, event: "Code started · \(Self.label(choice))")
        let launch = newLaunch(id)
        Task { await launchCoder(id, launch: launch) }
    }

    /// Starts the coder in its own worktree from the base commit, with the latest saved spec.
    private func launchCoder(_ id: UUID, launch: UUID) async {
        guard isCurrent(id, launch), let flow = flow(id), let stage = flow.stage(.code), isRunning(id, .code) else { return }
        guard let spec = spec(id) else { return fail(id, .code, "The approved spec is missing") }
        let prompt = FlowPrompts.code(task: flow.task, spec: spec)
        lastCoderPrompt[id] = prompt
        do {
            let sid = try await sessions.startSession(
                title: "\(flow.title) · Code", prompt: prompt, choice: stage.choice,
                worktree: .isolatedFrom(commit: flow.baseCommit), readOnly: false, taskOrigin: flow.taskOrigin)
            attach(id, .code, sid, launch: launch)
        } catch {
            guard isCurrent(id, launch), isRunning(id, .code) else { return }
            fail(id, .code, error.localizedDescription)
        }
    }

    /// Records a freshly started session on its stage and starts awaiting its turn. A session whose launch is no
    /// longer current (stopped, resumed, failed or deleted while it started) is cancelled and not recorded.
    private func attach(_ id: UUID, _ kind: FlowStageKind, _ sid: UUID, launch: UUID) {
        guard isCurrent(id, launch), flow(id) != nil, isRunning(id, kind) else { sessions.cancel(sid); return }
        update(id) { f in f.update(kind) { $0.sessionID = sid } }
        // A fresh session has no earlier turn, so any status it reports belongs to this one.
        awaiting[id] = Awaited(session: sid, stage: kind, begun: true, turn: beginTurn(id, kind, session: sid))
        sessionChanged(sid) // the turn may have moved on while the session started
    }

    /// Sends `prompt` and awaits the turn, unless the launch is stale (stopped/resumed meanwhile).
    func sendTurn(_ id: UUID, session: UUID, stage: FlowStageKind, prompt: String, launch: UUID) async {
        guard !isSuspended, isCurrent(id, launch), isRunning(id, stage) else { return }
        let turn = beginTurn(id, stage, session: session)
        awaiting[id] = Awaited(session: session, stage: stage, begun: false, turn: turn)
        await sessions.send(session, prompt: prompt)
        // A send overtaken by a stop or resume must not mark the newer launch's turn as begun.
        guard isCurrent(id, launch), awaiting[id]?.turn == turn else { return discardTurn(id, stage, turn) }
        notify(id) // a Xal fix round answers from a new session: the Code tab follows it
        // `send` may set .starting without a change callback; that still counts as the turn having begun.
        guard awaiting[id]?.begun == false else { return }
        if sessions.status(session)?.isActive == true {
            awaiting[id]?.begun = true
        } else if isRunning(id, stage) {
            // An accepted prompt leaves the session starting or working; anything else means the send was refused
            // (e.g. a Xal follow-up session that could not start), and no turn end would ever arrive.
            fail(id, stage, withError("The \(stage.agentName) did not accept the prompt", session))
        }
    }

    func sessionChanged(_ sid: UUID) {
        guard !isSuspended, let (id, a) = awaiting.first(where: { $0.value.session == sid }).map({ ($0.key, $0.value) }),
              let flow = flow(id) else { return }
        guard let status = sessions.status(sid) else {
            // Deleted in Agents: no turn end will ever arrive.
            return fail(id, a.stage, "The \(a.stage.agentName) session was deleted")
        }
        switch status {
        case .starting, .working:
            awaiting[id]?.begun = true
            if flow.status == .needsUser(.agentWaiting) {
                update(id, event: ("The \(a.stage.agentName) is working again", "info")) {
                    $0.status = Self.runningStatus(a.stage)
                }
            }
        case .needsApproval, .needsInput:
            awaiting[id]?.begun = true
            if flow.status != .needsUser(.agentWaiting) {
                update(id, event: ("The \(a.stage.agentName) is waiting for you", "warn")) {
                    $0.status = .needsUser(.agentWaiting)
                }
            }
        case .failed:
            guard a.begun else { return } // the previous turn's failure, still showing while the prompt is queued
            fail(id, a.stage, withError("The \(a.stage.agentName) session failed", sid))
        case .idle, .doneUnreviewed, .done:
            guard a.begun else { return } // the previous turn's end, still showing while the prompt is queued
            recordTurnUsage(id, a)
            awaiting[id] = nil
            switch a.stage {
            case .plan: planTurnEnded(id, reply: FlowPrompts.plannerReply(sessions.agentReplies(sid)))
            case .code: codeTurnEnded(id)
            case .review: break
            }
        }
    }

    /// `message`, followed by the session's own error when it reported one.
    private func withError(_ message: String, _ sid: UUID) -> String {
        guard let error = sessions.lastError(sid)?.trimmingCharacters(in: .whitespacesAndNewlines), !error.isEmpty else {
            return message
        }
        return "\(message): \(error)"
    }

    // MARK: Turn ends

    private func planTurnEnded(_ id: UUID, reply: String) {
        guard let flow = flow(id) else { return }
        if case .questions(let qs) = FlowPrompts.parsePlanner(reply), flow.questions.isEmpty {
            update(id, event: ("Planner asked \(qs.count) question\(qs.count == 1 ? "" : "s")", "info")) { f in
                f.questions = qs
                f.status = .needsUser(.questions)
                f.update(.plan) { $0.state = .needsUser }
            }
            return
        }
        let version = flow.specVersions + 1
        do {
            try store.writeSpec(reply.trimmingCharacters(in: .whitespacesAndNewlines), flow: id, version: version)
        } catch {
            return fail(id, .plan, "Could not save the spec: \(error.localizedDescription)")
        }
        update(id, event: ("Spec v\(version) ready", "ok")) { f in
            f.specVersions = version
            f.status = .needsUser(.specApproval)
            f.update(.plan) { $0.state = .needsUser }
        }
    }

    private func codeTurnEnded(_ id: UUID) {
        guard let flow = flow(id) else { return }
        update(id, event: ("Coder finished its turn", "ok")) { f in
            f.update(.code) { $0.state = .done; $0.endedAt = Date() }
        }
        if flow.pauseBetweenStages && (flow.stage(.review)?.rounds.isEmpty ?? true) {
            update(id, event: ("Paused before Review", "info")) { $0.status = .paused }
        } else {
            startReview(id)
        }
    }

    // MARK: Review loop

    func startReview(_ id: UUID) {
        guard let flow = flow(id), let review = flow.stage(.review) else { return }
        let round = review.rounds.count + 1
        begin(id, .review, event: "Review round \(round) started · \(Self.label(review.choice))")
        guard let coder = flow.stage(.code)?.sessionID, let worktree = sessions.worktreePath(coder) else {
            return fail(id, .review, "The coder's worktree is missing")
        }
        let key = "flow|\(id.uuidString)|\(round)"
        let attempt = beginReviewAttempt(id, key: key)
        reviewTasks.removeValue(forKey: id)?.cancel()
        reviewProgress[id] = nil
        reviewTasks[id] = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.reviewer.review(key: key, title: flow.title, base: flow.baseCommit,
                                                            worktree: worktree, choice: review.choice) { [weak self] text in
                    guard let self, !self.isSuspended, self.isRunning(id, .review), self.reviewTasks[id] != nil else { return }
                    self.reviewProgress[id] = text
                    self.notify(id)
                } onUsage: { [weak self] tokens in
                    // Kept even when the review is stopped or fails meanwhile: that work was done.
                    guard let self, !self.isSuspended, self.flow(id) != nil else { return }
                    self.recordReviewUsage(id, attempt: attempt, tokens: tokens)
                }
                guard !Task.isCancelled else { return }
                self.reviewFinished(id, round: round, key: key, findings: result.findings)
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                self.reviewFailed(id, round: round, error)
            }
        }
    }

    private func reviewFinished(_ id: UUID, round: Int, key: String, findings: [ReviewFinding]) {
        guard !isSuspended else { return }
        reviewTasks[id] = nil
        reviewProgress[id] = nil
        guard let flow = flow(id), isRunning(id, .review) else { return }
        let blocking = findings.filter(FlowPrompts.isBlocking)
        let advisory = findings.count - blocking.count
        var r = FlowReviewRound(key: key, blocking: blocking.count, advisory: advisory, sentBack: false)
        if blocking.isEmpty {
            let extra = advisory > 0 ? " · \(advisory) advisory" : ""
            update(id, event: ("Review round \(round) · no blocking findings\(extra)", "ok")) { f in
                f.update(.review) { $0.rounds.append(r); $0.state = .done; $0.endedAt = Date() }
                f.status = .passed
            }
        } else if round < flow.maxRounds {
            r.sentBack = true
            update(id, event: ("Review round \(round) · \(blocking.count) blocking → sent to coder", "warn")) { f in
                f.update(.review) { $0.rounds.append(r); $0.state = .pending }
            }
            sendFix(id, blocking)
        } else {
            lastFindings[id] = blocking
            update(id, event: ("Review round \(round) · \(blocking.count) blocking · round limit reached", "warn")) { f in
                f.update(.review) { $0.rounds.append(r); $0.state = .needsUser; $0.endedAt = Date() }
                f.status = .needsUser(.roundLimit)
            }
        }
    }

    private func reviewFailed(_ id: UUID, round: Int, _ error: Error) {
        guard !isSuspended else { return }
        reviewTasks[id] = nil
        reviewProgress[id] = nil
        guard isRunning(id, .review) else { return }
        if case ReviewEngineError.noReviewableFiles = error {
            update(id, event: ("Review round \(round) · nothing to review", "warn")) { f in
                f.update(.review) { $0.state = .needsUser }
                f.status = .needsUser(.nothingToReview)
            }
        } else {
            fail(id, .review, error.localizedDescription)
        }
    }

    /// Sends the blocking findings back to the coder. With none known (e.g. after a relaunch) it asks the coder to
    /// re-check its work against the spec instead — never a fix prompt with zero findings.
    func sendFix(_ id: UUID, _ findings: [ReviewFinding], explicit: Bool = false) {
        guard !isSuspended, let flow = flow(id), let code = flow.stage(.code) else { return }
        guard let sid = code.sessionID else { return fail(id, .code, "The coder session is missing") }
        begin(id, .code, event: "Coder fixing review findings", sendingBackReview: explicit)
        let launch = newLaunch(id)
        Task { [weak self] in
            guard let self, self.isCurrent(id, launch) else { return }
            let prompt: String
            if findings.isEmpty {
                prompt = self.resumePrompt(flow)
            } else if self.sessions.isXal(code.choice.profileID) {
                let diff = await self.workspace.diffStat(base: flow.baseCommit,
                                                         worktree: self.sessions.worktreePath(sid) ?? "")
                prompt = FlowPrompts.fixFindings(findings, fullContext: (flow.task, self.spec(id) ?? "", diff), includeAdvisory: explicit)
            } else {
                prompt = FlowPrompts.fixFindings(findings, fullContext: nil, includeAdvisory: explicit)
            }
            guard self.isCurrent(id, launch) else { return } // stopped or resumed while the diff ran
            self.lastCoderPrompt[id] = prompt
            await self.sendTurn(id, session: sid, stage: .code, prompt: prompt, launch: launch)
        }
    }

    /// The coder prompt to resend when the last one is not known (it is kept in memory only).
    func resumePrompt(_ flow: Flow) -> String {
        let spec = self.spec(flow.id) ?? ""
        if flow.stage(.review)?.rounds.isEmpty ?? true { return FlowPrompts.code(task: flow.task, spec: spec) }
        return """
        The last review still found blocking problems. Re-check your changes against the task and the approved spec, \
        fix what is wrong or missing, and run the project's tests if there are any. Reply with a short summary of what changed.

        Task:
        \(flow.task)

        Approved spec:
        \(spec)
        """
    }
}
