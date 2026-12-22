import Foundation

/// Carries what the user decided about a request's findings over to its next review. The agent words a finding anew
/// each time and lines move between commits, so findings are recognised by the line they are about and by what they say.
enum ReviewCarryOver {
    /// What a new review found out about an open finding of the last one.
    enum Recheck: Sendable {
        case fixed
        /// Still there, with the severity and the evidence of the check.
        case present(ReviewFinding)
    }

    /// `next` with the decisions of `previous`: accepted, edited, dismissed and posted findings keep their state, the
    /// user's own comments stay, and so does what was accepted but not posted yet, as long as its line is still there.
    /// `unread`: files the new review could not read; the earlier findings about them still stand.
    /// `rechecked`: for a review that was told about the open findings of the last one and did not report them again, what
    /// it found out about each (by id); the ones without an answer stay open. Nil for a review that started from nothing.
    /// `place`: puts an earlier finding on the new diff, nil when the code it is about is not there.
    static func merge(_ previous: StoredReview, into next: StoredReview, unread: Set<String> = [],
                      rechecked: [String: Recheck]? = nil, place: (ReviewFinding) -> ReviewFinding?) -> StoredReview {
        var next = next
        let sameHead = previous.headSHA == next.headSHA
        let manual = previous.findings.filter(\.isManual)
        let last = previous.findings.filter { !$0.isManual }
        let earlier = last + (previous.settled ?? [])
        let pairs = matches(earlier, next.findings)
        if rechecked != nil { for i in next.findings.indices { next.findings[i].history = .new } }
        for (old, new) in pairs {
            let decided = earlier[old]
            if rechecked != nil { next.findings[new].history = .stillPresent }
            guard decided.status != .pending else { continue }
            next.findings[new].status = decided.status
            next.findings[new].postError = decided.postError
            // The user's own words, or the ones that were posted, not the agent's new ones.
            if [.edited, .posted, .failed].contains(decided.status) { next.findings[new].comment = decided.comment }
        }

        var settled: [ReviewFinding] = [], fixed: [ReviewFinding] = []
        let matched = Set(pairs.map(\.0))
        /// Where the finding stands now. Without its code in the diff it can still be read, but not be posted.
        func current(_ finding: ReviewFinding) -> ReviewFinding {
            if let placed = place(finding) { return placed }
            var kept = finding
            kept.anchored = false
            return kept
        }
        for (i, finding) in earlier.enumerated() where !matched.contains(i) {
            let wasOpen = i < last.count && finding.status != .rejected
            if wasOpen, let answer = rechecked?[finding.id] {
                switch answer {
                case .fixed: fixed.append(finding)
                case .present(let checked):
                    var kept = current(finding)
                    kept.severity = checked.severity; kept.check = checked.check; kept.evidence = checked.evidence
                    kept.history = .stillPresent
                    next.findings.append(kept)
                }
            } else if unread.contains(finding.file), i < last.count {
                next.findings.append(finding)
            } else if wasOpen, rechecked != nil, finding.status != .posted || place(finding) != nil {
                next.findings.append(current(finding))
            } else if [.accepted, .edited, .failed].contains(finding.status), let placed = place(finding) ?? (sameHead ? finding : nil) {
                next.findings.append(placed)
            } else if finding.status != .pending {
                settled.append(finding)
            }
        }
        next.settled = settled.isEmpty ? nil : Array(settled.prefix(maxSettled))
        next.fixed = fixed.isEmpty ? nil : fixed
        next.findings += manual.map { comment in
            if let placed = place(comment) { return placed }
            // Its line is not in the new diff: kept for the user, but not postable on whatever stands there now.
            var kept = comment
            kept.anchored = comment.anchored && sameHead
            return kept
        }
        return next
    }

    /// Enough to recognise what comes back without letting a long-lived request's file grow for ever.
    private static let maxSettled = 100

    /// Which earlier finding each new one repeats, best matches first, each used once.
    static func matches(_ old: [ReviewFinding], _ new: [ReviewFinding]) -> [(Int, Int)] {
        var scored: [(score: Double, old: Int, new: Int)] = []
        for (i, a) in old.enumerated() {
            for (j, b) in new.enumerated() {
                if let score = likeness(a, b) { scored.append((score, i, j)) }
            }
        }
        scored.sort { ($0.score, -$0.old, -$0.new) > ($1.score, -$1.old, -$1.new) }
        var usedOld = Set<Int>(), usedNew = Set<Int>()
        return scored.compactMap { pair in
            guard !usedOld.contains(pair.old), !usedNew.contains(pair.new) else { return nil }
            usedOld.insert(pair.old); usedNew.insert(pair.new)
            return (pair.old, pair.new)
        }
    }

    /// How sure we are that both are the same finding; nil when they are not. A dismissal must not hide a different
    /// problem, so the same line alone is not enough: the titles have to agree too.
    static func likeness(_ a: ReviewFinding, _ b: ReviewFinding) -> Double? {
        guard a.file == b.file else { return nil }
        if a.id == b.id { return 4 }
        let title = similarity(a.title, b.title)
        let sameKind = a.category == b.category
        if let line = a.sourceLine, line == b.sourceLine, title >= (sameKind ? 0.3 : 0.5) { return 2 + title }
        guard sameKind, title >= 0.6 else { return nil }
        return 1 + title - Double(min(abs(a.line - b.line), 100)) / 200
    }

    /// The share of meaningful words two short texts have in common, 0 to 1.
    static func similarity(_ a: String, _ b: String) -> Double {
        let x = words(a), y = words(b)
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        return Double(x.intersection(y).count) / Double(x.union(y).count)
    }

    private static let fillers: Set<String> = ["a", "an", "the", "is", "are", "be", "of", "for", "in", "on", "to", "and", "or", "with", "this", "that", "it"]

    private static func words(_ text: String) -> Set<String> {
        Set(text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "_" }.map(String.init)).subtracting(fillers)
    }
}

extension ReviewFinding {
    /// A comment the user wrote, not one of the agent's findings.
    public var isManual: Bool { id.hasPrefix("manual-") }

    /// The code the finding is about, without its indentation; nil when unknown or too short to tell lines apart.
    var sourceLine: String? {
        let text = (lineText ?? excerpt?.components(separatedBy: "\n").last ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.filter { $0.isLetter || $0.isNumber }.count >= 2 ? text : nil
    }
}
