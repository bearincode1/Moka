import Foundation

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

    /// Role instructions, the rendered prompt, then what to do with the step's artifacts.
    public static func compose(role: WorkflowRole, prompt: String, artifacts: [(name: String, path: String)],
                               allowQuestions: Bool) -> String {
        var p = "\(role.instructions)\n\n\(prompt)"
        switch role.access {
        case .write:
            for a in artifacts { p += "\nWrite \(a.name) to \(a.path)." }
        case .readOnly:
            if artifacts.count == 1, let a = artifacts.first {
                p += "\nYour final reply is saved as \(a.name) (\(a.path)); reply with its full content."
            }
        }
        if allowQuestions {
            p += "\n\nBefore writing it you may instead reply with at most 5 questions, only about things the code cannot answer and that would change the result. Give each your best guess. Format exactly:\n## Questions\n1. <question> — Guess: <guess>"
        }
        return p
    }

    /// What an approval gate sends the revise step: its artifact names joined with ", ", then the user's feedback.
    public static func revise(artifacts: [String], feedback: String) -> String {
        "Revise \(artifacts.joined(separator: ", ")) based on this feedback:\n\n\(feedback)"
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
