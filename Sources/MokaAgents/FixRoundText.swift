import Foundation

/// The words of a review round: its summary, the message the agent gets, the replies it drafts and the commit.
public enum FixRoundText {
    /// "3 comments, 1 failing check, a conflict".
    public static func summary(_ items: [FixItem]) -> String {
        let comments = items.filter { $0.kind == .comment }.count
        let checks = items.filter { $0.kind == .check }.count
        var parts: [String] = []
        if comments > 0 { parts.append("\(comments) comment" + (comments == 1 ? "" : "s")) }
        if checks > 0 { parts.append("\(checks) failing check" + (checks == 1 ? "" : "s")) }
        if items.contains(where: { $0.kind == .conflict }) { parts.append("a conflict") }
        return parts.joined(separator: ", ")
    }

    static func message(number: Int, items: [FixItem], base: String, conflictFiles: [String]) -> String {
        var sections = [
            "Review round \(number): \(summary(items))",
            "Your pull request got review feedback. Fix what you agree with. Where you disagree or need a decision, do not change the code: write a reply instead, as a fenced block that starts with ```reply <comment id>. Do not commit, push, rebase or edit git history; Moka commits and pushes when the user approves.",
        ]
        let comments = items.filter { $0.kind == .comment }
        if !comments.isEmpty {
            sections.append((["## Comments"] + comments.map(commentLine)).joined(separator: "\n"))
        }
        let checks = items.filter { $0.kind == .check }
        if !checks.isEmpty {
            sections.append((["## Failing checks"] + checks.map { k in
                "### \(k.text)" + (k.log.map { "\n" + $0 } ?? "")
            }).joined(separator: "\n"))
        }
        if items.contains(where: { $0.kind == .conflict }) {
            let body = conflictFiles.isEmpty
                ? "Moka merged origin/\(base) into this branch; it merged cleanly."
                : "Moka merged origin/\(base) into this branch. These files have conflict markers to resolve: \(conflictFiles.joined(separator: ", "))"
            sections.append("## Conflict with \(base)\n" + body)
        }
        return sections.joined(separator: "\n\n")
    }

    private static func commentLine(_ c: FixItem) -> String {
        var place = ""
        if let path = c.path { place = " on \(path)" + (c.line.map { ":\($0)" } ?? "") }
        return "- [\(c.id)] \(c.author ?? "someone")\(place): \(c.text)"
    }

    /// The ```reply <id> blocks of the agent's answer, for comments of the round.
    static func replies(in reply: String, items: [FixItem]) -> [FixReply] {
        let comments = Dictionary(items.filter { $0.kind == .comment }.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [FixReply] = []
        var current: (id: String, lines: [String])?
        for line in reply.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if var c = current {
                if t == "```" {
                    let body = c.lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    if let item = comments[c.id], !body.isEmpty { out.append(FixReply(comment: item, body: body)) }
                    current = nil
                } else {
                    c.lines.append(line); current = c
                }
            } else if t.hasPrefix("```reply ") {
                current = (String(t.dropFirst("```reply ".count)).trimmingCharacters(in: .whitespaces), [])
            }
        }
        return out
    }

    /// A workflow run's reviewer found blocking problems in the round's changes: the one more turn it gets.
    public static func findings(number: Int, findings: String) -> String {
        "Review round \(number): the run's reviewer found problems in this round's changes.\n\n\(findings)\n\n"
            + "Fix what you agree with. Do not commit, push, rebase or edit git history."
    }

    static func commitMessage(_ items: [FixItem]) -> String { "Address review: \(summary(items))" }
}
