import Foundation
import MokaReview

extension WorkflowRunner {
    /// Answers the spec gate of the run anchored by session `anchor` from its draft pull/merge request, after a poll
    /// saw `status`: an approval approves the gate; a request for changes sends the reviewers' words (the new change
    /// requests and the comments since the round opened, a line comment on an artifact quoting its line) to the revise
    /// step. Nothing happens while the request is closed or merged (the gate is answered in Moka then), while the
    /// verdict is pending, or when no gate of that run waits on a request.
    public func checkSpecGate(anchor: UUID, status: PullRequestStatus, backend: ReviewBackend) async {
        guard status.state == .open, let gate = waitingSpecGate(anchor: anchor),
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
            requestChanges(gate.runID, key: gate.key,
                           feedback: text.isEmpty ? Self.wordlessChanges(reviews, seen: gate.seen) : text)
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
