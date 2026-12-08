import Foundation

/// How review feedback on a session's pull/merge request is fixed: only on the user's click (manual), prepared by the
/// agent and pushed by the user (prepare, the default), or prepared and pushed by Moka (auto).
public enum FixMode: String, Codable, CaseIterable, Sendable { case manual, prepare, auto }

/// One thing a review round fixes: a review comment, a failing check on the pushed head, or a conflict with the base.
public struct FixItem: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case comment, check, conflict }
    /// The comment id; `check:<name>@<head>`; `conflict@<head>`.
    public var id: String
    public var kind: Kind
    public var author: String?
    public var path: String?
    public var line: Int?
    /// The comment's text; the check's name; "Conflicts with <base>".
    public var text: String
    /// The end of a failed check's log.
    public var log: String?
    public var threadID: String?
    public var reviewID: String?

    public init(id: String, kind: Kind, author: String? = nil, path: String? = nil, line: Int? = nil, text: String,
                log: String? = nil, threadID: String? = nil, reviewID: String? = nil) {
        self.id = id; self.kind = kind; self.author = author; self.path = path; self.line = line; self.text = text
        self.log = log; self.threadID = threadID; self.reviewID = reviewID
    }
}

/// A review round: the items sent to the agent in one message and where the round got to.
public struct FixRound: Codable, Hashable, Sendable {
    public enum Phase: String, Codable, Sendable { case running, ready, pushed, nothingToPush, stopped }
    public var number: Int
    public var items: [FixItem]
    public var phase: Phase
    /// Started by Moka (Prepare, Full auto), not by the user's Send to Agent.
    public var automatic: Bool
    public var startedAt: Date
    public var pushedSHA: String?

    public init(number: Int, items: [FixItem], phase: Phase, automatic: Bool, startedAt: Date, pushedSHA: String? = nil) {
        self.number = number; self.items = items; self.phase = phase; self.automatic = automatic
        self.startedAt = startedAt; self.pushedSHA = pushedSHA
    }
}

/// A reply the agent drafted to a review comment; posted only when the user sends it.
public struct FixReply: Codable, Hashable, Sendable {
    public var comment: FixItem
    public var body: String
    public init(comment: FixItem, body: String) { self.comment = comment; self.body = body }
}
