import Foundation
import IDEmCodeReview

public enum PlannerReply: Equatable {
    case questions([FlowQuestion])
    case spec(String)
}

public enum FlowPrompts {
    static let maxQuestions = 5

    /// Blockers + Should fix: critical/high/medium severity that the user has not rejected.
    public static func isBlocking(_ f: ReviewFinding) -> Bool {
        switch f.severity {
        case .critical, .high, .medium: return f.status != .rejected
        default: return false
        }
    }

    /// Planners tend to try writing SPEC.md (refused: they are read-only) and then reply "the spec is above".
    static let noFiles = "Reply with the spec in your message. Do not create or write files."

    public static func plan(task: String, allowQuestions: Bool) -> String {
        var p = """
        Plan this task. Investigate the codebase freely (read and search), but do not modify anything and do not use the network.

        Task:
        \(task)

        """
        if allowQuestions {
            p += """

            Before writing the spec you may instead reply with at most 5 questions, only about things the code cannot answer and that would change the plan. Give each your best guess. Format exactly:
            ## Questions
            1. <question> — Guess: <guess>

            """
        }
        p += """

        \(noFiles)
        Otherwise reply with the spec only, as Markdown, about one screen long, with exactly these sections:
        ## Goal (2-3 sentences)
        ## Approach (one short paragraph)
        ## Changes (one line per file or area)
        ## Tests (a few lines)
        ## Open questions (only if there are any)
        No filler, no restating the task, no long lists. Include only what the coder needs.
        """
        return p
    }

    public static func answers(_ questions: [FlowQuestion]) -> String {
        var p = "Answers to your questions:\n"
        for (i, q) in questions.enumerated() {
            let a = (q.answer?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? "use your best guess: \(q.guess)"
            p += "\(i + 1). \(q.text) — \(a)\n"
        }
        p += "\nNow reply with the spec only. \(noFiles)"
        return p
    }

    public static func revise(feedback: String) -> String {
        "Revise the spec with this feedback, keeping it short and in the same sections. Reply with the full updated spec only. \(noFiles)\n\nFeedback:\n\(feedback)"
    }

    public static func code(task: String, spec: String) -> String {
        """
        Implement this task exactly as the approved spec says.

        Task:
        \(task)

        Approved spec:
        \(spec)

        Run the project's tests if there are any. Reply with a short summary of what changed and anything left undone.
        """
    }

    public static func fixFindings(_ findings: [ReviewFinding],
                                   fullContext: (task: String, spec: String, diffStat: String)?,
                                   includeAdvisory: Bool = false) -> String {
        var p = ""
        if let c = fullContext {
            p += "Task:\n\(c.task)\n\nApproved spec:\n\(c.spec)\n\nChanges so far:\n\(c.diffStat)\n\n"
        }
        p += "Address these review findings:\n"
        for f in findings where includeAdvisory ? f.status != .rejected : isBlocking(f) {
            p += "\n- \(f.file):\(f.line) \(f.title)\n  \(f.comment)\n  Suggested change: \(f.nextAction)\n"
        }
        p += "\nRun the project's tests if there are any. Reply with a short summary of what changed."
        return p
    }

    public static func parsePlanner(_ reply: String) -> PlannerReply {
        let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = trimmed.components(separatedBy: .newlines)
        guard let h = lines.firstIndex(where: { heading($0) == "questions" }) else { return .spec(trimmed) }

        var qs: [FlowQuestion] = []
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
            if !text.isEmpty { qs.append(FlowQuestion(text: text, guess: guess)) }
            if qs.count == maxQuestions { break }
        }
        return qs.isEmpty ? .spec(trimmed) : .questions(qs)
    }

    /// A Markdown heading's text, lowercased and without decoration: `## **Questions:**` → "questions". Also a line
    /// that is bold only (`**Questions**`), which models use as a heading. nil for any other line.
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

    /// The spec's section headings that mark a reply as a spec.
    static let specHeadings = ["goal", "approach", "changes"]

    /// Whether `text` has at least one of the spec's Goal / Approach / Changes headings.
    public static func looksLikeSpec(_ text: String) -> Bool {
        text.components(separatedBy: .newlines).contains { line in
            guard let h = heading(line) else { return false }
            return specHeadings.contains { h.hasPrefix($0) }
        }
    }

    /// The planner's answer from all agent messages of its turn: the last message when it is questions or a spec;
    /// otherwise the longest earlier message that is a spec (the planner wrote the spec, then e.g. "I couldn't write
    /// the file; the spec is above"); otherwise the last message as it is.
    public static func plannerReply(_ messages: [String]) -> String {
        guard let last = messages.last else { return "" }
        if case .questions = parsePlanner(last) { return last }
        if looksLikeSpec(last) { return last }
        return messages.dropLast().filter(looksLikeSpec).max { $0.count < $1.count } ?? last
    }
}
