import Foundation

/// What a step's final message says about it (`StepText.status`).
public enum StepStatus: Equatable, Sendable {
    case done
    /// The step could not be done; the reason, "" when it gave none.
    case blocked(String)
}

public enum StepText {
    static let maxQuestions = 5

    /// The last `verdict: <value>` line of a reply, case-insensitive; `changes_requested` and `changesRequested` both match.
    public static func verdict(in reply: String) -> Verdict? {
        var found: Verdict?
        for line in reply.components(separatedBy: .newlines) {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard let r = t.range(of: #"^verdict\s*:\s*"#, options: [.regularExpression, .caseInsensitive]) else { continue }
            let word = t[r.upperBound...].trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "_", with: "").lowercased()
            if let v = [Verdict.approved, .changesRequested, .passed, .failed].first(where: { $0.rawValue.lowercased() == word }) {
                found = v
            }
        }
        return found
    }

    /// A step's result from the agent messages of its turn, oldest first: the latest one that carries a result (a
    /// `STATUS:` first line, a `VERDICT:` line or a questions list), else the last. An agent may add a short aside after
    /// its report ("Acknowledged."); that aside must not replace the report and its verdict.
    public static func finalReport(_ replies: [String]) -> String {
        replies.last { carriesResult($0) } ?? replies.last ?? ""
    }

    static func carriesResult(_ reply: String) -> Bool {
        if verdict(in: reply) != nil || questions(in: reply) != nil { return true }
        guard let first = reply.components(separatedBy: .newlines)
            .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return false }
        let line = first.replacingOccurrences(of: #"^[\s`*_#>-]+"#, with: "", options: .regularExpression)
        return line.range(of: #"^status\s*:"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The questions of a questions reply, or nil when the reply has no Questions heading or no numbered question.
    public static func questions(in reply: String) -> [WorkflowQuestion]? {
        let lines = reply.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines)
        guard let h = lines.firstIndex(where: { heading($0) == "questions" }) else { return nil }

        var qs: [WorkflowQuestion] = []
        for line in lines[(h + 1)...] {
            if heading(line) != nil { break } // the next section
            let t = line.trimmingCharacters(in: .whitespaces)
            guard let r = t.range(of: #"^\d+[.)]\s*"#, options: .regularExpression) else { continue }
            let body = String(t[r.upperBound...]).replacingOccurrences(of: "**", with: "")
            var text = body, guess = ""
            if let g = body.range(of: #"\s*(—|–|-|\()?\s*guess\s*:\s*"#, options: [.regularExpression, .caseInsensitive]) {
                text = String(body[..<g.lowerBound])
                guess = String(body[g.upperBound...]).trimmingCharacters(in: .whitespaces)
                if guess.hasSuffix(")"), body[g.lowerBound...].contains("(") { guess.removeLast() }
            }
            text = text.trimmingCharacters(in: .whitespaces)
            if !text.isEmpty { qs.append(WorkflowQuestion(text: text, guess: guess)) }
            if qs.count == maxQuestions { break }
        }
        return qs.isEmpty ? nil : qs
    }

    /// A Markdown heading's text, lowercased and without decoration: `## **Questions:**` becomes "questions". Also a
    /// line that is bold only (`**Questions**`), which models use as a heading. nil for any other line.
    static func heading(_ line: String) -> String? {
        var t = line.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("#") {
            t = String(t.drop { $0 == "#" })
        } else if t.hasPrefix("**"), t.hasSuffix("**") || t.hasSuffix("**:"), t.count > 4 {
            // bold-only line
        } else {
            return nil
        }
        t = t.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
        t = t.trimmingCharacters(in: .whitespaces)
        while t.hasSuffix(":") { t.removeLast() }
        return t.trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// What every recipe step is told about its result: work silently, keep only the final message, and say so when
    /// the step cannot be done. Only recipes call `compose`, so ordinary agent sessions never see it.
    public static let contract = "You are one step of an automated recipe. Nobody reads your messages while you work: do "
        + "not narrate, announce plans or report progress. Only your final message is kept; it is this step's result. Do "
        + "not restate the task, praise the work or offer next steps. If you cannot do the step, make your final message "
        + "only `STATUS: blocked — <reason>`."

    /// A write role's report lines.
    static let writeEnding = "Start your final message with these lines, then add only what the step asks you to reply with:\n"
        + "STATUS: done\nCHANGED: <files you changed, or none>\n"
        + "PROBLEMS: <what failed, is still broken or was left undone, or none>"

    static let readOnlyEnding = "Start your final message with `STATUS: done`, then give only what the step asks you to reply with."

    /// Role instructions, the rendered prompt, what to do with the step's artifacts, then the result contract and the
    /// ending for the kind of step, then the clarifying-questions paragraph.
    public static func compose(role: WorkflowRole, prompt: String, artifacts: [(name: String, path: String)],
                               allowQuestions: Bool) -> String {
        var p = "\(role.instructions)\n\n\(prompt)"
        let ending: String
        switch role.access {
        case .write:
            for a in artifacts { p += "\nWrite \(a.name) to \(a.path)." }
            ending = writeEnding
        case .readOnly:
            if artifacts.count == 1, let a = artifacts.first {
                ending = "Your final message is saved as \(a.name) (\(a.path)): reply with the document only."
            } else {
                ending = readOnlyEnding
            }
        }
        p += "\n\n\(contract)\n\(ending)"
        if allowQuestions {
            p += "\n\nBefore writing it you may instead reply with at most 5 questions, only about things the code cannot answer and that would change the result. Give each your best guess. Format exactly:\n## Questions\n1. <question> — Guess: <guess>"
        }
        return p
    }

    /// What a step's final message says about it, from its first non-empty line (case-insensitive, Markdown emphasis
    /// ignored): `STATUS: blocked` with an optional reason after a dash or colon, or done (also when there is no
    /// `STATUS` line: a step never fails for the format).
    public static func status(in reply: String) -> StepStatus {
        guard let first = reply.components(separatedBy: .newlines)
            .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return .done }
        // Markdown decoration around the line (backticks as the contract shows it, emphasis, a quote, heading or bullet)
        // does not hide it.
        let line = first.replacingOccurrences(of: #"^[\s`*_#>-]+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"[\s`*_]+$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
            .trimmingCharacters(in: .whitespaces)
        guard let r = line.range(of: #"^status\s*:\s*blocked\b"#, options: [.regularExpression, .caseInsensitive]) else {
            return .done
        }
        var reason = String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
        if let sep = reason.range(of: #"^(—|–|-|:)\s*"#, options: .regularExpression) { reason.removeSubrange(sep) }
        return .blocked(reason.trimmingCharacters(in: .whitespaces))
    }

    /// What an approval gate sends the revise step: its artifact names joined with ", ", then the user's feedback.
    public static func revise(artifacts: [String], feedback: String) -> String {
        "Revise \(artifacts.joined(separator: ", ")) based on this feedback:\n\n\(feedback)"
    }

    /// The feedback an approval gate sends: the passage comments grouped per artifact (in `order`, then any other
    /// artifact in the order its first comment appears), numbered from 1 in each group, then `General:` and the
    /// general text when there is one. Quotes over 300 characters keep their first 149 and last 150.
    public static func gateFeedback(comments: [GateComment], general: String, order: [String] = []) -> String {
        var names: [String] = order.filter { n in comments.contains { $0.artifact == n } }
        for c in comments where !names.contains(c.artifact) { names.append(c.artifact) }
        var groups: [String] = names.map { name in
            let file = (name as NSString).pathExtension.isEmpty ? name + ".md" : name
            let items = comments.filter { $0.artifact == name }.enumerated().map { i, c in
                "\(i + 1). On \"\(shortQuote(c.quote))\":\n" + c.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    .components(separatedBy: "\n").map { "   " + $0 }.joined(separator: "\n")
            }
            return "Comments on \(file):\n" + items.joined(separator: "\n")
        }
        let general = general.trimmingCharacters(in: .whitespacesAndNewlines)
        if !general.isEmpty { groups.append(comments.isEmpty ? general : "General:\n" + general) }
        return groups.joined(separator: "\n\n")
    }

    static func shortQuote(_ q: String) -> String {
        guard q.count > 300 else { return q }
        return String(q.prefix(149)) + "…" + String(q.suffix(150))
    }

    /// What a step that asked questions is sent: each question, numbered from 1, with the user's answer or, when there
    /// is none, its guess.
    public static func answers(_ questions: [WorkflowQuestion]) -> String {
        let lines = questions.enumerated().map { i, q in "\(i + 1). \(q.text) — \(q.answer ?? q.guess)" }
        return "Answers:\n\(lines.joined(separator: "\n"))\n\nNow do the task."
    }

    /// Lowercase, `[a-z0-9-]`, at most 40 characters; "run" when nothing is left.
    public static func slug(_ title: String) -> String {
        let dash = CharacterSet(charactersIn: "-")
        var s = title.lowercased().replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: dash)
        if s.count > 40 { s = String(s.prefix(40)).trimmingCharacters(in: dash) }
        return s.isEmpty ? "run" : s
    }
}
