import Foundation
import MokaReview

/// What the reviewers of a spec's draft PR decided for the round the gate is waiting on.
public enum SpecVerdict: Equatable, Sendable { case pending, approved, changesRequested }

/// The rules and texts of an approval gate reviewed in a draft pull/merge request.
public enum SpecReview {
    static let bodyLine = "Spec under review. The code will follow on this pull request once the spec is approved."
    /// GitHub refuses descriptions over 65,536 characters.
    static let bodyLimit = 60_000

    /// The round's verdict. An overall forge decision wins: `approved` approves once a review not seen when the round
    /// opened approves (the forge keeps an approval across pushes, and across the run's gates), `review_required` waits
    /// (branch protection wants more), `changes_requested` asks for changes only when a new review asks for them (a
    /// request left from the last round is not new). Without one, each reviewer's latest approval or request for
    /// changes among the new reviews counts: any request for changes → changes requested, else any approval → approved.
    public static func verdict(decision: String?, reviews: [PullRequestReview], seen: Set<String>) -> SpecVerdict {
        let fresh = reviews.enumerated()
            .filter { !seen.contains($0.element.id) && [.approved, .changesRequested].contains($0.element.state) }
            .sorted { ($0.element.submittedAt ?? .distantPast, $0.offset) < ($1.element.submittedAt ?? .distantPast, $1.offset) }
            .map(\.element)
        var latest: [String: PullRequestReview.State] = [:]
        for r in fresh { latest[r.author] = r.state }
        let asksForChanges = latest.values.contains(.changesRequested)
        let approves = latest.values.contains(.approved)
        switch decision {
        case "approved": return asksForChanges ? .changesRequested : approves ? .approved : .pending
        case "review_required": return .pending
        case "changes_requested": return asksForChanges ? .changesRequested : .pending
        default:
            if asksForChanges { return .changesRequested }
            return approves ? .approved : .pending
        }
    }

    /// The gate's feedback from the PR: comments made since `since` on a line of one of the gate's artifacts become
    /// passage comments quoting that line; other comments and the bodies of the round's new reviews (whatever they
    /// decided) become the general text, oldest first. A comment that is a review's own body (same id) is not repeated.
    public static func feedback(comments: [ReviewComment], reviews: [PullRequestReview], seen: Set<String>, since: Date,
                                artifacts: [(name: String, path: String, text: String)]) -> String {
        let reviewIDs = Set(reviews.map(\.id))
        var passages: [GateComment] = []
        var general: [(at: Date, text: String)] = []
        for r in reviews where !seen.contains(r.id) {
            let body = r.body.trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty { general.append((r.submittedAt ?? since, "\(r.author): \(body)")) }
        }
        for c in comments where !reviewIDs.contains(c.id) {
            guard let at = c.createdAt, at >= since else { continue }
            let body = c.body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            if let path = c.path, let line = c.line, let a = artifacts.first(where: { $0.path == path }),
               let quote = Self.line(line, of: a.text) {
                passages.append(GateComment(artifact: a.name, quote: quote, text: "\(c.author): \(body)"))
            } else {
                let place = c.path.map { " (\($0)\(c.line.map { ":\($0)" } ?? ""))" } ?? ""
                general.append((at, "\(c.author)\(place): \(body)"))
            }
        }
        let text = general.sorted { $0.at < $1.at }.map(\.text).joined(separator: "\n\n")
        return StepText.gateFeedback(comments: passages, general: text, order: artifacts.map(\.name))
    }

    /// The gate's commit: `Spec: <change id>` (the `changeId` input, else the run's slug), with the revision after the first.
    public static func commitMessage(_ run: WorkflowRun, revision: Int) -> String {
        let given = run.inputs["changeId"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let id = given.isEmpty ? run.slug : given
        return revision > 1 ? "Spec: \(id) (revision \(revision))" : "Spec: \(id)"
    }

    public static func requestTitle(_ run: WorkflowRun) -> String { "Spec: \(run.title)" }

    public static func requestBody(firstArtifact: String) -> String {
        let text = firstArtifact.count > bodyLimit ? String(firstArtifact.prefix(bodyLimit)) + "\n\n… (cut)" : firstArtifact
        return bodyLine + "\n\n" + text
    }

    /// The trimmed text of one-based `line`; nil when it is out of range or blank.
    static func line(_ n: Int, of text: String) -> String? {
        let lines = text.components(separatedBy: "\n")
        guard n >= 1, n <= lines.count else { return nil }
        let l = lines[n - 1].trimmingCharacters(in: .whitespaces)
        return l.isEmpty ? nil : l
    }
}
