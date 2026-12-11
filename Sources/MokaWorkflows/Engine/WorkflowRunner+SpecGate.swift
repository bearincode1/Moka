import Foundation
import MokaReview

extension WorkflowRunner {
    /// Answers the spec gate of the run anchored by session `anchor` from its draft pull/merge request, after a poll
    /// saw `status`: an approval approves the gate; a request for changes sends the reviewers' words (the new change
    /// requests and the comments since the round opened, a line comment on an artifact quoting its line) to the revise
    /// step. Nothing is answered while the verdict is pending or when no gate of that run waits on a request. A closed
    /// or merged draft hands the gate back to Moka: the run says so, and its later revisions are not published.
    public func checkSpecGate(anchor: UUID, status: PullRequestStatus, backend: ReviewBackend) async {
        if status.state != .open { return specDraftEnded(anchor: anchor, state: status.state) }
        guard let gate = waitingSpecGate(anchor: anchor),
              let number = PullRequestRef.number(fromURL: gate.url),
              let reviews = try? await backend.reviews(number: number) else { return }
        switch SpecReview.verdict(decision: status.reviewDecision, reviews: reviews, seen: gate.seen) {
        case .pending:
            return
        case .approved:
            guard waitingSpecGate(anchor: anchor) == gate else { return }   // answered while the reviews were read
            approve(gate.runID, key: gate.key)
        case .changesRequested:
            let comments = (try? await backend.details(number: number))?.comments ?? []
            guard waitingSpecGate(anchor: anchor) == gate, let run = run(gate.runID) else { return }
            let text = SpecReview.feedback(comments: comments, reviews: reviews, seen: gate.seen, since: gate.since,
                                           artifacts: specArtifacts(run, gate.artifacts))
            let sent = requestChanges(gate.runID, key: gate.key,
                                      feedback: text.isEmpty ? Self.wordlessChanges(reviews, seen: gate.seen) : text)
            // The reviews this answer came from stay seen in the next round, even if reading them then fails.
            if sent {
                update(gate.runID) { r in r.executions[gate.key]?.specSeenReviews = gate.seen.union(reviews.map(\.id)).sorted() }
            }
        }
    }

    /// Publishes the waiting gate's latest revision in the run's draft PR after publishing it failed (a busy git lock, a
    /// push refused, no login): the gate then waits on the draft too. False, with the reason kept on the gate, when it
    /// fails again; false and nothing done when the gate does not wait, is in a draft already or the run is local.
    @discardableResult
    public func retrySpecPublish(_ id: UUID, key: String) async -> Bool {
        guard let run = run(id), run.specReviewInPR == true, let e = run.executions[key], e.state == .needsUser,
              e.needs == .approval, e.specPR == nil, case .approval(let node)? = run.recipe.node(e.nodeID),
              let first = node.artifacts.first, let revision = run.revisions[first],
              let url = Self.artifactURL(run, first), let text = try? String(contentsOf: url, encoding: .utf8)
        else { return false }
        let started = now()
        do {
            guard let publisher = specPublisher else { throw SpecPublishUnavailable() }
            let published = try await publisher.publishSpec(
                run: run, title: SpecReview.requestTitle(run), body: SpecReview.requestBody(firstArtifact: text),
                message: SpecReview.commitMessage(run, revision: revision), seenBefore: e.specAnsweredAt)
            guard let current = self.run(id)?.executions[key], current.state == .needsUser, current.needs == .approval,
                  current.specPR == nil else { return false }   // answered in Moka meanwhile
            let number = PullRequestRef.number(fromURL: published.url).map { " #\($0)" } ?? ""
            update(id, event: ("Opened draft PR\(number) for \(e.nodeID)", "ok")) { r in
                r.executions[key]?.specPR = published.url
                r.executions[key]?.specSeenReviews = published.seen.sorted()
                r.executions[key]?.specRoundStart = e.specAnsweredAt ?? started
                r.executions[key]?.specPublishError = nil
            }
            return true
        } catch {
            update(id, event: ("Could not open the draft PR: \(error.localizedDescription)", "warn")) { r in
                r.executions[key]?.specPublishError = error.localizedDescription
            }
            return false
        }
    }

    /// The draft of the run anchored by `anchor` was closed or merged: a gate in review there (waiting or revising)
    /// is answered in Moka from now on, and the run publishes no more revisions.
    private func specDraftEnded(anchor: UUID, state: PullRequestStatus.State) {
        guard let run = runs.first(where: { $0.anchorSession == anchor }), run.specReviewInPR == true,
              let e = run.executions.values.sorted(by: { $0.key < $1.key }).first(where: { $0.specPR != nil && $0.state != .done }),
              let url = e.specPR else { return }
        let number = PullRequestRef.number(fromURL: url).map { " #\($0)" } ?? ""
        update(run.id, event: ("Draft PR\(number) was \(state.rawValue). Answer \(e.nodeID) here.", "warn")) { r in
            r.specReviewInPR = false
            for key in r.executions.keys where r.executions[key]?.specPR != nil {
                r.executions[key]?.specPR = nil
                r.executions[key]?.specSeenReviews = nil
                r.executions[key]?.specRoundStart = nil
                r.executions[key]?.specAnsweredAt = nil
            }
        }
    }

    /// Each artifact's path in the repository (as the request's line comments name it) and its current text.
    private func specArtifacts(_ run: WorkflowRun, _ names: [String]) -> [(name: String, path: String, text: String)] {
        let root = URL(fileURLWithPath: run.worktree ?? "").standardizedFileURL.path + "/"
        return names.compactMap { name in
            guard let url = Self.artifactURL(run, name) else { return nil }
            let full = url.standardizedFileURL.path
            let path = full.hasPrefix(root) ? String(full.dropFirst(root.count)) : full
            return (name, path, (try? String(contentsOf: url, encoding: .utf8)) ?? "")
        }
    }

    /// The feedback when reviewers asked for changes without a word: the step still gets a revision request.
    static func wordlessChanges(_ reviews: [PullRequestReview], seen: Set<String>) -> String {
        var authors: [String] = []
        for r in reviews where !seen.contains(r.id) && r.state == .changesRequested && !authors.contains(r.author) {
            authors.append(r.author)
        }
        let who = authors.isEmpty ? "A reviewer" : authors.joined(separator: ", ")
        return "\(who) requested changes on the draft PR without a comment. Review the spec and improve it."
    }
}
