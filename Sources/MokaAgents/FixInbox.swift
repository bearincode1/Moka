import Foundation
import MokaReview

/// Turns what a poll read from a request (comments, checks, conflict) into new review items, and decides when the
/// waiting items may go to the agent. Pure.
enum FixInbox {
    /// Loose comments wait this long after the last new one, so a reviewer writing several is answered once.
    static let quietPeriod: TimeInterval = 300

    struct Update: Equatable {
        var added: [FixItem]
        /// Ids to add to `seenItems` (the added ones, or everything present on the first sighting).
        var seen: [String]
        var quietSince: Date?
    }

    /// The first sighting (`seenItems == nil`) records what is there as seen and adds nothing. Comments by the request's
    /// author (the user, whose replies Moka posts) or by bots, resolved ones, approvals and empty ones are skipped.
    /// Failing checks count only on the head Moka pushed (`tip`).
    static func update(pr: SessionPullRequest, status: PullRequestStatus, comments: [ReviewComment], checks: [ReviewCheck],
                       requestAuthor: String, base: String, tip: String?, now: Date) -> Update {
        var current: [FixItem] = []
        for c in comments {
            let body = c.body.trimmingCharacters(in: .whitespacesAndNewlines)
            if body.isEmpty || body.hasPrefix("[Approved]") || c.isResolved == true { continue }
            if c.author == requestAuthor || c.author.hasSuffix("[bot]") { continue }
            current.append(FixItem(id: c.id, kind: .comment, author: c.author, path: c.path, line: c.line, text: body,
                                   threadID: c.threadID, reviewID: c.reviewID))
        }
        if let tip, status.headSHA == tip {
            for k in checks where k.state == "fail" || k.state == "failed" {
                current.append(FixItem(id: "check:\(k.name)@\(status.headSHA)", kind: .check, text: k.name, log: k.logTail))
            }
        }
        if status.hasConflicts {
            current.append(FixItem(id: "conflict@\(status.headSHA)", kind: .conflict, text: "Conflicts with \(base)"))
        }
        guard let seen = pr.seenItems else {
            return Update(added: [], seen: current.map(\.id), quietSince: pr.quietSince)
        }
        let known = Set(seen)
        let added = current.filter { !known.contains($0.id) }
        return Update(added: added, seen: added.map(\.id),
                      quietSince: added.contains { $0.kind == .comment } ? now : pr.quietSince)
    }

    /// Whether the waiting items may go to the agent now: comments from a submitted review at once, loose ones after
    /// the quiet period; failing checks once no check is still running; a conflict at once.
    static func mayStart(inbox: [FixItem], quietSince: Date?, status: PullRequestStatus, now: Date) -> Bool {
        guard !inbox.isEmpty else { return false }
        if inbox.contains(where: { $0.kind == .check }), status.checksStatus == "pending" { return false }
        let comments = inbox.filter { $0.kind == .comment }
        if comments.isEmpty || comments.contains(where: { $0.reviewID != nil }) { return true }
        guard let quietSince else { return true }
        return now.timeIntervalSince(quietSince) >= quietPeriod
    }

    /// What makes two failures of a check "the same": its name and the last 20 non-empty lines of its log, digits
    /// removed (times, durations and counts change from run to run).
    static func signature(_ item: FixItem) -> String {
        let lines = (item.log ?? "").split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let tail = lines.suffix(20).joined(separator: "\n").filter { !$0.isNumber }
        return item.text + "\u{0}" + tail
    }
}
